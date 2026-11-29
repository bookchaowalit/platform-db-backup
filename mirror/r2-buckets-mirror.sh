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
. "${MIRROR_ENV_FILE:-/etc/r2-buckets-mirror/env}"
set +a
DEST="${DEST:-/var/lib/r2-buckets-mirror}"
BUCKETS_FILE="${BUCKETS_FILE:-/etc/r2-buckets-mirror/buckets}"
VERSION_KEEP_DAYS="${VERSION_KEEP_DAYS:-90}"
run_id="$(date -u +%Y-%m-%dT%H%M%SZ)"
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
problems=()
# The objects are not encrypted: never copy into a directory others can read.
if ! { mkdir -p "$DEST/current" "$DEST/versions" && chmod 700 "$DEST"; }; then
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
for b in $buckets; do
  vdir="$DEST/versions/$run_id/$b"
  # --checksum: an object rewritten with the same size and time is still copied (R2 MD5).
  if ! rclone copy "r2:$b" "$DEST/current/$b" --backup-dir "$vdir" --checksum \
    --s3-no-check-bucket --transfers 8 --checkers 16 --log-level NOTICE; then
    problems+=("copy:$b")
    # rclone moves the old local copy aside before it downloads the new one: put back any
    # file whose replacement never arrived, so current/ still holds the last good copy.
    [ -d "$vdir" ] && rclone copy "$vdir" "$DEST/current/$b" --ignore-existing --log-level NOTICE
    continue
  fi
  # One-way: every R2 object must be here with the same hash. Objects without an MD5
  # (multipart uploads) are compared by downloading them, never by size alone.
  if ! check_log="$(rclone check "r2:$b" "$DEST/current/$b" --one-way --s3-no-check-bucket --log-level NOTICE 2>&1)"; then
    problems+=("check:$b")
  elif grep -qi 'could not be checked' <<<"$check_log" \
    && ! rclone check "r2:$b" "$DEST/current/$b" --one-way --download --s3-no-check-bucket --log-level NOTICE; then
    problems+=("check:$b")
  fi
done

# Prune only old per-run version folders this job made (versions/<run_id>), never current/.
find "$DEST/versions" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
  -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z' -mtime +"$VERSION_KEEP_DAYS" -exec rm -rf -- {} +

files=$(find "$DEST/current" -type f | wc -l)
size=$(du -sm "$DEST" | cut -f1)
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
