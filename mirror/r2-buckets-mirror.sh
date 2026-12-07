#!/usr/bin/env bash
# Second copy (3-2-1) of the R2 data buckets (data lake, media, bot state) on the homelab host.
# Reads with a READ-ONLY token scoped to the listed buckets. Copy-only (never sync): an object
# deleted or wiped in R2 stays here. An object that changed in R2 is copied, and the previous
# local version is moved to versions/<run>/<bucket>/ (one folder per run, kept VERSION_KEEP_DAYS),
# so a bad rewrite
# upstream does not destroy the last good copy. Reports heartbeat r2-buckets-mirror.
# The bucket list lives on the host only (/etc/r2-buckets-mirror/buckets, one name per line).
# Source of truth: platform-db-backup mirror/ (install steps in docs/runbook.md "Data buckets").
# shellcheck disable=SC1091
set -uo pipefail
set -a
# shellcheck source=/dev/null
# Without its settings the run cannot read R2 or report: stop (systemd marks the unit failed,
# and the missing heartbeat alerts).
if ! . "${MIRROR_ENV_FILE:-/etc/r2-buckets-mirror/env}"; then
  echo "cannot load the mirror env file" >&2
  exit 1
fi
set +a
DEST="${DEST:-/mnt/backup-vzdump/r2-buckets-mirror}"
BUCKETS_FILE="${BUCKETS_FILE:-/etc/r2-buckets-mirror/buckets}"
VERSION_KEEP_DAYS="${VERSION_KEEP_DAYS:-90}"
run_id="$(date -u +%Y-%m-%dT%H%M%SZ)"
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
problems=()
# The objects are not encrypted: never copy into a directory others can read.
# The objects are not encrypted: never copy into a directory others can read or own.
# current/ and versions/ must be real directories inside it (a symlink would send the data elsewhere).
if ! { mkdir -p "$DEST/current" "$DEST/versions" && chmod 700 "$DEST" \
  && [ "$(stat -c %u "$DEST")" = "$(id -u)" ] \
  && [ ! -L "$DEST/current" ] && [ ! -L "$DEST/versions" ]; }; then
  problems+=("dest-perms")
fi

if [ ! -r "$BUCKETS_FILE" ]; then
  problems+=("list-unreadable")
  buckets=""
else
  lines="$(grep -v -e '^#' -e '^[[:space:]]*$' "$BUCKETS_FILE" || true)"
  buckets="$(grep -E '^[a-z0-9][a-z0-9-]{1,62}$' <<<"$lines" || true)"
  # A line that is not a valid bucket name is a mistake, not something to skip silently.
  if grep -qvE '^[a-z0-9][a-z0-9-]{1,62}$' <<<"$lines"; then problems+=("list-invalid"); fi
  [ -n "$buckets" ] || problems+=("list-empty")
fi

[[ " ${problems[*]+"${problems[*]}"} " == *" dest-perms "* ]] && buckets=""

# rclone moves the old local copy into versions/ before it downloads the replacement. If a run
# died in between (power loss, the unit timeout), current/ lacks that key while versions/ has
# it: put such keys back first, newest run first, so nothing lives only in a pruned folder.
# A failed repair keeps every version folder (no pruning this run).
repair_failed=false
if ! vruns="$(find "$DEST/versions" -mindepth 1 -maxdepth 1 -type d | sort -r)"; then repair_failed=true; fi
for b in $buckets; do
  while IFS= read -r vrun; do
    if [ -z "$vrun" ] || [ ! -d "$vrun/$b" ]; then continue; fi
    rclone copy "$vrun/$b" "$DEST/current/$b" --ignore-existing --log-level ERROR || repair_failed=true
  done <<<"$vruns"
done
[ "$repair_failed" = true ] && problems+=("repair")
for b in $buckets; do
  vdir="$DEST/versions/$run_id/$b"
  copy_start=$(date +%s)
  # Default size + modification time: every PUT to R2 sets a new time, so a rewrite of the same
  # size is still copied. (--checksum would fall back to size alone for the many lake objects
  # that carry no MD5.)
  # --use-server-modtime: take R2's LastModified from the listing (no HEAD per object).
  # --retries 1: a whole-copy retry would move the already-replaced files aside again into the
  # same versions folder, overwriting the pre-run copy kept there. Tomorrow's run is the retry.
  if ! rclone copy "r2:$b" "$DEST/current/$b" --backup-dir "$vdir" --use-server-modtime --retries 1 \
    --s3-no-check-bucket --transfers 8 --checkers 16 --log-level NOTICE; then
    problems+=("copy:$b")
    # rclone moves the old local copy aside before it downloads the new one: put back any
    # file whose replacement never arrived, so current/ still holds the last good copy.
    [ -d "$vdir" ] && rclone copy "$vdir" "$DEST/current/$b" --ignore-existing --log-level NOTICE
    continue
  fi
  # One-way: every R2 object must be here, by MD5 where R2 has one, else by size (most lake
  # objects are multipart uploads without an MD5; a content check of those would download the
  # whole lake every night). The log line counts how many were compared by size only.
  # Objects written to R2 after this bucket's copy began (the lake writes hourly) are left to the
  # next run: --min-age skips anything newer than the copy start.
  age=$(( $(date +%s) - copy_start + 1 ))
  if ! check_log="$(rclone check "r2:$b" "$DEST/current/$b" --one-way --checkers 32 --use-server-modtime \
    --min-age "${age}s" --s3-no-check-bucket --log-level NOTICE 2>&1)"; then
    problems+=("check:$b")
  fi
  grep -i 'could not be checked' <<<"$check_log" | sed "s/^/$b: /" || true
done

# Prune only old per-run version folders this job made (versions/<run_id>), never current/,
# and only after a run that could repair every listed bucket (no repair, list or dest problem).
prune=true
for p in "${problems[@]+"${problems[@]}"}"; do
  case "$p" in repair | list-* | dest-perms) prune=false ;; esac
done
[ "$prune" = true ] && find "$DEST/versions" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
  -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z' -mtime +"$VERSION_KEEP_DAYS" -exec rm -rf -- {} +

files=$(find "$DEST/current" -type f | wc -l)
size=$(du -sm "$DEST" 2>/dev/null | cut -f1)
files=${files:-0}; size=${size:-0}
nbuckets=$(grep -c . <<<"$buckets" || true)

failed_json=""
for p in "${problems[@]+"${problems[@]}"}"; do failed_json="$failed_json${failed_json:+,}\"${p//[^a-z0-9:-]/}\""; done
if [ "${#problems[@]}" -eq 0 ]; then ok=true; else ok=false; fi
log "ok=$ok buckets=$nbuckets files=$files size_mb=$size failed=[${problems[*]+"${problems[*]}"}]"
# The token goes in on stdin (-H @-), never on the command line where ps can read it.
printf 'Authorization: Bearer %s\n' "$HEARTBEAT_TOKEN" | curl -fsS --max-time 20 -X POST -H @- -H 'Content-Type: application/json' \
  --data "{\"ok\":$ok,\"failed\":[$failed_json],\"targets\":$nbuckets,\"files\":$files,\"size_mb\":$size}" \
  "$HEARTBEAT_URL" >/dev/null || log "heartbeat failed"
[ "$ok" = true ]
