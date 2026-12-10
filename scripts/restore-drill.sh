#!/usr/bin/env bash
# Restore drill: for each target, take its newest daily backup that has a manifest (when that is a
# light dump, its newest full one in monthly/ instead), restore it
# into a fresh scratch database, count the rows of every table and compare with the manifest
# written at backup time (same snapshot as the dump). Scratch databases are created with a unique
# name per run and always dropped, also on failure or interruption. Reports to the monitor as the
# `restore-drill` heartbeat and exits non-zero if any target fails.
#
# Environment:
#   DRILL_TARGETS          space-separated backup target names, e.g. "empire ev3 tma"
#   DRILL_PG_ADMIN_URL     postgres://… of a scratch PostgreSQL server (user may CREATE DATABASE)
#   DRILL_MYSQL_ADMIN_URL  mysql://… of a scratch MySQL server (user may CREATE DATABASE)
#   DRILL_MAX_BACKUP_AGE_HOURS  freshness limit for the daily backup run timestamp (default 36)
#   DRILL_MAX_BACKUP_AGE_HOURS_<NAME>  per-target limit, e.g. 192 for a target that backup.sh dumps
#                          only on some weekdays (BACKUP_DAYS_<NAME>); NAME as for BACKUP_URL_<NAME>
#   DRILL_BACKUP_TZ        writer's IANA timezone (defaults to BACKUP_TZ, then Asia/Bangkok)
#   AGE_IDENTITY           age private key (content). Give this only to the drill service, and
#                          remove the service after the drill
#   BACKUP_BUCKET, RCLONE_CONFIG_R2_*, HEARTBEAT_URL, HEARTBEAT_TOKEN as for backup.sh
#   BACKUP_SIGNER_PUBKEY   (recommended) the backup job's signing public key; when set, a backup
#                          without a valid signed checksum list fails before it is decrypted
set -uo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

trap '' PIPE

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

read -r -a targets <<<"${DRILL_TARGETS:-}"
if [ "${#targets[@]}" -eq 0 ] || [ -z "${AGE_IDENTITY:-}" ] || [ -z "${BACKUP_BUCKET:-}" ]; then
  log "FATAL DRILL_TARGETS, AGE_IDENTITY and BACKUP_BUCKET are required"
  exit 2
fi
target_basis="${DRILL_TARGET_BASIS:-explicit}"
age_hours="${DRILL_MAX_BACKUP_AGE_HOURS:-36}"
backup_timezone="${DRILL_BACKUP_TZ:-${BACKUP_TZ:-Asia/Bangkok}}"
if [[ ! "$age_hours" =~ ^[0-9]{1,9}$ ]] || (( 10#$age_hours < 1 )); then
  log "FATAL DRILL_MAX_BACKUP_AGE_HOURS must be a positive whole number of hours"
  exit 2
fi
if [[ ! "$backup_timezone" =~ ^[[:alnum:]_+-]+(/[[:alnum:]_+-]+)*$ || ! -f "/usr/share/zoneinfo/$backup_timezone" ]]; then
  log "FATAL the backup timezone must name an installed IANA timezone"
  exit 2
fi
age_limit_seconds=$((10#$age_hours * 3600))
log "TARGETS basis=$target_basis count=${#targets[@]}"

work="$(mktemp -d)" || { log "FATAL could not create the drill workspace"; exit 2; }
run_id="$(date -u +%Y%m%d%H%M%S)$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
owned_pg=()     # scratch databases this run created; only these are ever dropped
owned_mysql=()
cleanup_failed=0

pg_admin() {
  psql --dbname="$DRILL_PG_ADMIN_URL" --no-psqlrc --quiet --set ON_ERROR_STOP=1 "$@" 2>>"$work/admin.err"
}
mysql_admin() {
  local MYSQL_URL_USER MYSQL_URL_PASSWORD MYSQL_URL_HOST MYSQL_URL_PORT MYSQL_URL_DATABASE
  parse_mysql_url "$DRILL_MYSQL_ADMIN_URL" || return 64
  MYSQL_PWD="$MYSQL_URL_PASSWORD" mysql --host="$MYSQL_URL_HOST" --port="$MYSQL_URL_PORT" \
    --user="$MYSQL_URL_USER" "$@" 2>>"$work/admin.err"
}

drop_owned() {
  local db
  for db in "${owned_pg[@]+"${owned_pg[@]}"}"; do
    pg_admin --command="DROP DATABASE IF EXISTS \"$db\"" || { cleanup_failed=1; log "ERROR could not drop scratch database $db"; }
  done
  for db in "${owned_mysql[@]+"${owned_mysql[@]}"}"; do
    mysql_admin --execute="DROP DATABASE IF EXISTS \`$db\`" || { cleanup_failed=1; log "ERROR could not drop scratch database $db"; }
  done
  owned_pg=()
  owned_mysql=()
}
trap 'drop_owned; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
( umask 077 && printf '%s\n' "$AGE_IDENTITY" >"$work/identity" )
[ -n "${BACKUP_SIGNER_PUBKEY:-}" ] || log "WARN BACKUP_SIGNER_PUBKEY is not set: backup signatures are not checked"

manifest_epoch() {
  local name="$1" pattern
  # Nightly keys include seconds and a random suffix. Legacy keys have minute precision.
  pattern='^([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2})([0-9]{2})(([0-9]{2})-[0-9a-f]{4})?\.(light\.)?(dump|sql\.gz)\.manifest\.tsv\.age$'
  [[ "$name" =~ $pattern ]] || return 1
  TZ="$backup_timezone" date -d "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}:${BASH_REMATCH[3]}:${BASH_REMATCH[5]:-00}" +%s 2>/dev/null
}

clear_artifacts() {
  rm -f "$work"/backup* "$work"/manifest.age "$work"/*.tsv "$work/restore.sql"
}

failed=()
results=()
stale=()
index=0

for target in "${targets[@]}"; do
  index=$((index + 1))
  start=$(date +%s)
  : >"$work/admin.err"
  : >"$work/restore.err"
  # Unique per run and per position; lowercase letters, digits and "_" only; at most 63 bytes.
  safe="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '_' | cut -c1-30)"
  scratch_db="drill_${run_id}_${index}_${safe}"
  scratch_db="${scratch_db:0:63}"
  log "START $target"

  # Newest manifest first: a manifest is uploaded only after its dump, so its dump is complete.
  if ! listing="$(rclone lsf --files-only "r2:$BACKUP_BUCKET/daily/$target/" 2>/dev/null)"; then
    log "FAIL $target: could not list daily backups"
    failed+=("$target")
    continue
  fi
  manifest="$(printf '%s\n' "$listing" | grep '\.manifest\.tsv\.age$' | LC_ALL=C sort | tail -n 1)"
  if [ -z "$manifest" ]; then
    log "FAIL $target: no daily backup with a manifest found"
    failed+=("$target")
    continue
  fi
  if ! backup_epoch="$(manifest_epoch "$manifest")"; then
    log "FAIL $target: daily manifest has an invalid backup timestamp"
    failed+=("$target")
    continue
  fi
  backup_age_seconds=$(( $(date +%s) - backup_epoch ))
  if [ "$backup_age_seconds" -lt 0 ]; then
    log "FAIL $target: daily manifest has a future backup timestamp"
    failed+=("$target")
    continue
  fi
  # A BACKUP_DAYS target is not dumped every night, so it may carry its own limit.
  target_limit_seconds=$age_limit_seconds
  limit_key="DRILL_MAX_BACKUP_AGE_HOURS_$(printf '%s' "$target" | tr '[:lower:]-' '[:upper:]_')"
  if [[ "$limit_key" =~ ^[A-Z0-9_]+$ ]] && [ -n "${!limit_key:-}" ]; then
    if [[ ! "${!limit_key}" =~ ^[0-9]{1,9}$ ]] || (( 10#${!limit_key} < 1 )); then
      log "FAIL $target: $limit_key must be a positive whole number of hours"
      failed+=("$target")
      continue
    fi
    target_limit_seconds=$((10#${!limit_key} * 3600))
  fi
  if [ "$backup_age_seconds" -gt "$target_limit_seconds" ]; then
    stale+=("$target:$backup_age_seconds")
  fi
  # A light dump (BACKUP_SKIP_DATA) leaves some tables' rows out; drill the newest full dump of
  # that target instead (in monthly/), which holds every row. Until one exists, drill the light one.
  tier=daily
  if [[ "$manifest" == *.light.* ]]; then
    full="$(rclone lsf --files-only "r2:$BACKUP_BUCKET/monthly/$target/" 2>/dev/null \
      | grep '\.manifest\.tsv\.age$' | grep -vF '.light.' | sort | tail -n 1)"
    if [ -n "$full" ]; then
      tier=monthly
      manifest="$full"
    fi
  fi
  latest="${manifest%.manifest.tsv.age}.age"
  if ! rclone copyto --s3-no-check-bucket "r2:$BACKUP_BUCKET/$tier/$target/$latest" "$work/backup.age" 2>/dev/null \
    || ! rclone copyto --s3-no-check-bucket "r2:$BACKUP_BUCKET/$tier/$target/$manifest" "$work/manifest.age" 2>/dev/null; then
    log "FAIL $target: could not download $latest and its manifest"
    failed+=("$target")
    clear_artifacts
    continue
  fi
  # Checked before anything is decrypted or parsed: a bucket writer can forge age files.
  if [ -n "${BACKUP_SIGNER_PUBKEY:-}" ] && ! verify_backup_object "$BACKUP_SIGNER_PUBKEY" \
    "$tier/$target/$latest" "$work" "$work/backup.age" "$work/manifest.age" >/dev/null 2>&1; then
    log "FAIL $target: $latest has no valid signature from the backup job"
    failed+=("$target")
    clear_artifacts
    continue
  fi
  if ! age --decrypt --identity "$work/identity" --output "$work/backup" "$work/backup.age" \
    || ! age --decrypt --identity "$work/identity" --output "$work/expected.tsv" "$work/manifest.age" \
    || ! valid_manifest "$work/expected.tsv"; then
    log "FAIL $target: could not download, decrypt or read $latest and its manifest"
    failed+=("$target")
    clear_artifacts
    continue
  fi

  restored=0
  case "$latest" in
    *.dump.age)
      if [ -z "${DRILL_PG_ADMIN_URL:-}" ]; then
        log "FAIL $target: DRILL_PG_ADMIN_URL is required for PostgreSQL targets"
        failed+=("$target")
        clear_artifacts
        continue
      fi
      scratch="$(pg_url_with_database "$DRILL_PG_ADMIN_URL" "$scratch_db")"
      if pg_admin --command="CREATE DATABASE \"$scratch_db\""; then
        owned_pg+=("$scratch_db")
        pg_restore --no-owner --no-privileges --file="$work/restore.sql" "$work/backup" 2>>"$work/restore.err" \
          && strip_pg_preamble_setting "$work/restore.sql" \
          && strip_neon_column_options "$work/restore.sql" \
          && ensure_policy_roles "$work/backup" "$scratch" "$work" >/dev/null 2>>"$work/restore.err" \
          && psql --dbname="$scratch" --no-psqlrc --set ON_ERROR_STOP=1 --single-transaction --quiet \
               --file="$work/restore.sql" >/dev/null 2>>"$work/restore.err" \
          && pg_table_counts "$scratch" >"$work/actual.tsv" 2>>"$work/restore.err" \
          && valid_manifest "$work/actual.tsv" \
          && restored=1
      fi
      ;;
    *.sql.gz.age)
      if [ -z "${DRILL_MYSQL_ADMIN_URL:-}" ]; then
        log "FAIL $target: DRILL_MYSQL_ADMIN_URL is required for MySQL targets"
        failed+=("$target")
        clear_artifacts
        continue
      fi
      if mysql_admin --execute="CREATE DATABASE \`$scratch_db\`"; then
        owned_mysql+=("$scratch_db")
        # Client sandbox (mysql_apply_dump): dump content cannot run commands or read files here.
        gzip -t "$work/backup" \
          && (
            parse_mysql_url "$DRILL_MYSQL_ADMIN_URL" && MYSQL_URL_DATABASE="$scratch_db" \
              mysql_apply_dump "$work/backup"
          ) 2>>"$work/admin.err" \
          && (
            parse_mysql_url "$DRILL_MYSQL_ADMIN_URL" && MYSQL_URL_DATABASE="$scratch_db" \
              MYSQL_COUNTS_OUT="$work/actual.tsv" mysql_table_counts
          ) 2>>"$work/restore.err" \
          && valid_manifest "$work/actual.tsv" \
          && restored=1
      fi
      ;;
  esac
  drop_owned
  seconds=$(( $(date +%s) - start ))

  if [ "$restored" != 1 ]; then
    cat "$work/admin.err" >>"$work/restore.err"
    log "FAIL $target: restore of $latest failed after ${seconds}s ($(classify_dump_error "$work/restore.err"))"
    failed+=("$target")
  else
    tables="$(wc -l <"$work/expected.tsv")"
    rows="$(awk -F'\t' '{s += $2} END {print s + 0}' "$work/expected.tsv")"
    if diff -q "$work/expected.tsv" "$work/actual.tsv" >/dev/null; then
      if [ "$backup_age_seconds" -gt "$target_limit_seconds" ]; then
        log "FAIL $target $tier/$latest: backup age ${backup_age_seconds}s exceeds ${target_limit_seconds}s. $tables tables, $rows rows match the manifest (${seconds}s)"
        failed+=("$target")
      else
        log "OK $target $tier/$latest: $tables tables, $rows rows match the manifest (${seconds}s, age ${backup_age_seconds}s)"
        results+=("$target:$tables:$rows:$seconds:$backup_age_seconds")
      fi
    else
      log "FAIL $target $latest: restored row counts differ from the manifest (${seconds}s):"
      diff "$work/expected.tsv" "$work/actual.tsv" | head -n 20
      failed+=("$target")
    fi
  fi
  clear_artifacts
done

if [ "$cleanup_failed" = 1 ]; then
  log "FAIL a scratch database could not be dropped; remove it by hand"
  failed+=("cleanup")
fi

ok=true
[ "${#failed[@]}" -gt 0 ] && ok=false
log "DONE ok=$ok passed=${#results[@]} failed=${#failed[@]} stale=${#stale[@]}"

if [ -n "${HEARTBEAT_URL:-}" ]; then
  failed_json="$(printf '%s\n' "${failed[@]+"${failed[@]}"}" | jq -R . | jq -sc 'map(select(length > 0))')"
  passed_json="$(printf '%s\n' "${results[@]+"${results[@]}"}" | jq -R 'split(":") | select(length == 5)
    | {target: .[0], tables: (.[1] | tonumber), rows: (.[2] | tonumber), seconds: (.[3] | tonumber),
       backup_age_seconds: (.[4] | tonumber)}' | jq -sc .)"
  stale_json="$(printf '%s\n' "${stale[@]+"${stale[@]}"}" | jq -R 'split(":") | select(length == 2)
    | {target: .[0], backup_age_seconds: (.[1] | tonumber)}' | jq -sc .)"
  body="$(jq -nc --argjson ok "$ok" --argjson failed "$failed_json" --argjson passed "$passed_json" \
    --argjson stale "$stale_json" --argjson backup_age_limit_seconds "$age_limit_seconds" \
    --arg target_basis "$target_basis" --argjson target_count "${#targets[@]}" \
    '{job: "restore-drill", ok: $ok, target_basis: $target_basis, target_count: $target_count,
      backup_age_limit_seconds: $backup_age_limit_seconds, stale: $stale,
      passed: $passed, failed: $failed}')"
  curl --silent --show-error --fail --max-time 20 --retry 3 \
    -H "Authorization: Bearer ${HEARTBEAT_TOKEN:-}" -H 'Content-Type: application/json' \
    --data "$body" "$HEARTBEAT_URL" >/dev/null 2>&1 || log "WARN heartbeat failed"
fi

[ "$ok" = true ]
