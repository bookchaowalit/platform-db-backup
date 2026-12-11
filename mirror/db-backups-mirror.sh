#!/usr/bin/env bash
# Second copy of the database backups (3-2-1). Copies R2 bucket db-backups to this host with a
# READ-ONLY bucket-scoped token. Objects stay age-encrypted: this host never holds the decryption
# key. Copy-only (never sync): a wiped or corrupted bucket cannot empty the mirror; local files
# older than KEEP_DAYS are pruned here instead. Reports heartbeat db-backup-mirror.
# Source of truth: platform-db-backup mirror/ (install steps in docs/runbook.md "Second copy").
# Target lists are newline-separated names ([a-z0-9-]), split on purpose (SC2086); the env file
# exists only on the mirror host (SC1091).
# shellcheck disable=SC1091,SC2086
set -uo pipefail
set -a
# shellcheck source=/dev/null
. "${MIRROR_ENV_FILE:-/etc/db-backups-mirror/env}"
set +a
DEST="${DEST:-/mnt/backup-vzdump/db-backups-mirror}"
KEEP_DAYS="${KEEP_DAYS:-400}"
FRESH_HOURS="${FRESH_HOURS:-36}"
# Targets dumped on fewer days than every night (backup.sh BACKUP_DAYS_<NAME>) get their own limit:
# one "<target> <hours>" per line, e.g. "knowledge 192" for a Sunday-only target (8 days).
FRESH_FILE="${FRESH_FILE:-/etc/db-backups-mirror/fresh-hours}"
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
problems=()
mkdir -p "$DEST" && chmod 700 "$DEST"

# --immutable: backup objects are never rewritten (each run writes new names), so a changed
# source object is damage or tampering. rclone keeps the mirror copy and fails the copy instead.
if ! rclone copy r2:db-backups "$DEST" --immutable --s3-no-check-bucket --transfers 4 --log-level NOTICE; then
  problems+=("copy")
fi
# One-way check by MD5 (R2 single-part ETags). If rclone can only compare sizes it says
# "hashes could not be checked"; that is a failed check too, not a pass.
check_log="$(rclone check r2:db-backups "$DEST" --one-way --s3-no-check-bucket --log-level NOTICE 2>&1)"
check_rc=$?
if [ "$check_rc" -ne 0 ]; then
  problems+=("check")
elif grep -qi 'could not be checked' <<<"$check_log"; then
  problems+=("check-hash")
fi

# Expected targets do not come from the bucket alone, so a prefix deleted from R2 (or a target
# that stops being backed up) still shows up as stale: bucket daily/ dirs + every target this
# mirror has ever held + /etc/db-backups-mirror/expected, minus /etc/db-backups-mirror/retired.
stale=()
# A listing that fails part-way can still print some names: judge it by its exit status.
if bucket_raw="$(rclone lsf --dirs-only r2:db-backups/daily/ 2>/dev/null)" && [ -n "$bucket_raw" ]; then
  bucket="${bucket_raw//\//}"
else
  bucket=""
  problems+=("list")
fi
held=$(find "$DEST/daily" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)
EXPECTED_FILE="${EXPECTED_FILE:-/etc/db-backups-mirror/expected}"
RETIRED_FILE="${RETIRED_FILE:-/etc/db-backups-mirror/retired}"
# A list that exists but cannot be read is a failure, not an empty list.
for f in "$EXPECTED_FILE" "$RETIRED_FILE" "$FRESH_FILE"; do
  if [ -e "$f" ] && [ ! -r "$f" ]; then problems+=("list-unreadable"); fi
done
expected=$(grep -v '^#' "$EXPECTED_FILE" 2>/dev/null)
retired=$(grep -v '^#' "$RETIRED_FILE" 2>/dev/null)
targets=$(printf '%s\n' $bucket $held $expected | grep . | sort -u | grep -vxF -f <(printf '%s\n' $retired | grep . || echo '#none') || true)
# The newest manifest must be fresh AND have its dump (same name stem) beside it: that pair is
# exactly what restore-drill.sh picks.
for t in $targets; do
  # A malformed or missing entry falls back to FRESH_HOURS: stricter, never looser.
  hours=$(awk -v t="$t" '$1 == t && $2 ~ /^[0-9]+$/ && $2 > 0 { h = $2 } END { if (h) print h }' "$FRESH_FILE" 2>/dev/null)
  hours="${hours:-$FRESH_HOURS}"
  # Same pick as restore-drill.sh: the newest manifest by name, which must itself be fresh.
  newest=$(find "$DEST/daily/$t" -name '*.manifest.tsv.age' 2>/dev/null | sort | tail -n 1)
  if [ -z "$newest" ] || [ -z "$(find "$newest" -mmin -$((hours * 60)))" ] \
    || [ ! -s "${newest%.manifest.tsv.age}.age" ]; then
    stale+=("$t")
  fi
done
for t in "${stale[@]+"${stale[@]}"}"; do problems+=("stale:$t"); done

# Prune only what this job writes (*.age, *.sums, *.sums.sig under daily/weekly/monthly), and never after a failed
# copy or a failed bucket listing: a broken run must not shrink the mirror.
# Also never prune a file R2 still holds: it would only be copied back the next night.
if [[ " ${problems[*]+"${problems[*]}"} " != *" copy "* && " ${problems[*]+"${problems[*]}"} " != *" list "* ]] \
  && remote="$(rclone lsf -R --files-only r2:db-backups 2>/dev/null)" && [ -n "$remote" ]; then
  for tier in daily weekly monthly; do
    [ -d "$DEST/$tier" ] || continue
    while IFS= read -r old; do
      rel="${old#"$DEST"/}"
      grep -qxF -- "$rel" <<<"$remote" || rm -f -- "$old"
    done < <(find "$DEST/$tier" -type f \( -name '*.age' -o -name '*.sums' -o -name '*.sums.sig' \) -mtime +"$KEEP_DAYS")
  done
fi
files=$(find "$DEST" -type f | wc -l)
size=$(du -sm "$DEST" | cut -f1)
ntargets=$(printf '%s\n' $targets | grep -c . || true)

# The monitor names and de-duplicates failures by the `failed` array (same contract as backup.sh):
# a different list alerts again. Entries are step names and target names, [a-z0-9:-] only.
failed_json=""
for p in "${problems[@]+"${problems[@]}"}"; do failed_json="$failed_json${failed_json:+,}\"${p//[^a-z0-9:-]/}\""; done
if [ "${#problems[@]}" -eq 0 ]; then ok=true; else ok=false; fi
log "ok=$ok targets=$ntargets files=$files size_mb=$size failed=[${problems[*]+"${problems[*]}"}]"
curl -fsS --max-time 20 -X POST -H "Authorization: Bearer $HEARTBEAT_TOKEN" -H 'Content-Type: application/json' \
  --data "{\"ok\":$ok,\"failed\":[$failed_json],\"targets\":$ntargets,\"files\":$files,\"size_mb\":$size}" \
  "$HEARTBEAT_URL" >/dev/null || log "heartbeat failed"
[ "$ok" = true ]
