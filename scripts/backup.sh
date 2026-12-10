#!/usr/bin/env bash
# Dump every database in BACKUP_TARGETS, encrypt each dump with age, upload it to R2 and report
# the result to the uptime monitor's heartbeat endpoint. One failed target never stops the rest;
# the job exits non-zero if any target failed.
#
# Required environment (see README.md for the full list):
#   BACKUP_TARGETS            space-separated target names, e.g. "habits tax ev3"
#   BACKUP_URL_<NAME>         connection URL per target (postgres:// or mysql://); NAME is the
#                             target name upper-cased with "-" replaced by "_"
#   AGE_RECIPIENT             age public key; the private key never lives on Railway
#   BACKUP_BUCKET             R2 bucket name
#   RCLONE_CONFIG_R2_*        rclone remote "r2" (type s3, provider Cloudflare)
# Optional:
#   BACKUP_SCHEMA_<NAME>      PostgreSQL only: dump and count this one schema (e.g. x_intel on Supabase)
#   BACKUP_DAYS_<NAME>        ISO weekdays this target is dumped on (1 = Monday ... 7 = Sunday,
#                             e.g. "7"); unset or empty = every night. Use it for large databases
#                             on a plan with a monthly transfer quota (Neon free: 5 GB out per project)
#   BACKUP_SKIP_DATA_<NAME>   PostgreSQL only: "schema.table" names (spaces or commas) whose rows are
#                             left out of every dump but the one copied to monthly/ (a "light" dump,
#                             named <stamp>.light.dump.age; its manifest counts those tables as 0).
#                             For a large append-only history table on a metered network
#   HEARTBEAT_URL, HEARTBEAT_TOKEN   uptime monitor heartbeat endpoint
#   BACKUP_TZ                 timezone used for file names and the weekly/monthly copies
#                             (default Asia/Bangkok)
#   BACKUP_SIGNING_KEY        OpenSSH Ed25519 private key (content) that signs each backup's
#                             checksum list (see lib.sh "Backup signatures"); unset = unsigned
set -uo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

# A write to a client that already exited must fail that one target, not kill the whole run.
trap '' PIPE

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

for var in AGE_RECIPIENT BACKUP_BUCKET; do
  if [ -z "${!var:-}" ]; then
    log "FATAL missing $var"
    exit 2
  fi
done
read -r -a targets <<<"${BACKUP_TARGETS:-}"
if [ "${#targets[@]}" -eq 0 ]; then
  log "FATAL BACKUP_TARGETS is empty"
  exit 2
fi

export TZ="${BACKUP_TZ:-Asia/Bangkok}"
# Seconds plus a random suffix: a retry never overwrites an earlier run's objects, so a dump and
# its manifest always come from the same run.
stamp="$(date +%Y-%m-%dT%H%M%S)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
day_of_week="$(date +%u)"  # 7 = Sunday
day_of_month="$(date +%d)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Restores that require signatures (BACKUP_SIGNER_PUBKEY) refuse unsigned backups.
signing_key=""
if [ -n "${BACKUP_SIGNING_KEY:-}" ]; then
  signing_key="$work/signing-key"
  ( umask 077 && printf '%s\n' "$BACKUP_SIGNING_KEY" >"$signing_key" )
else
  log "WARN BACKUP_SIGNING_KEY is not set: backups are not signed"
fi

# Upload the current backup to one tier. The dump goes up first, then its signed checksum list,
# and its manifest last, so a manifest only ever exists next to a complete (signed) dump; the
# restore drill starts from manifests.
upload_backup() {
  local tier="$1" stem="${name%.age}"
  rclone copyto --s3-no-check-bucket "$enc" "r2:$BACKUP_BUCKET/$tier/$name" || return 1
  if [ "$signed" = 1 ]; then
    rclone copyto --s3-no-check-bucket "$sums" "r2:$BACKUP_BUCKET/$tier/$stem.sums" || return 1
    rclone copyto --s3-no-check-bucket "$sums.sig" "r2:$BACKUP_BUCKET/$tier/$stem.sums.sig" || return 1
  fi
  rclone copyto --s3-no-check-bucket "$manifest_enc" "r2:$BACKUP_BUCKET/$tier/$manifest_name"
}

failed=()
succeeded=0
skipped=0
total_bytes=0

# Each dumper writes the dump and its manifest (exact row count per table, consistent with the
# dump) and sends client errors to the given file, never to the log.
dump_postgres() {
  local url="$1" out="$2" err="$3" schema="${4:-}" skip="${5:-}"
  # Also validates the archive by reading every data block (pg_restore --file=/dev/null).
  pg_dump_with_manifest "$url" "$out" "$out.manifest.tsv" "$err" "$schema" "$skip"
}

dump_mysql() {
  local url="$1" out="$2" err="$3"
  parse_mysql_url "$url" || return 64
  # --skip-extended-insert writes one INSERT per row, so the manifest is counted from the dump
  # itself and always matches it.
  MYSQL_PWD="$MYSQL_URL_PASSWORD" mysqldump --host="$MYSQL_URL_HOST" --port="$MYSQL_URL_PORT" \
    --user="$MYSQL_URL_USER" --single-transaction --skip-extended-insert --add-locks --routines --triggers \
    --events --skip-lock-tables "$MYSQL_URL_DATABASE" 2>>"$err" \
    | gzip -6 >"$out" \
    && gzip -t "$out" \
    && mysql_manifest_from_dump "$out" >"$out.manifest.tsv" \
    && valid_manifest "$out.manifest.tsv"
}

for target in "${targets[@]}"; do
  key="BACKUP_URL_$(printf '%s' "$target" | tr '[:lower:]-' '[:upper:]_')"
  url="${!key:-}"
  if [ -z "$url" ]; then
    log "FAIL $target: $key is not set"
    failed+=("$target")
    continue
  fi

  case "$url" in
    postgres://* | postgresql://*) ext="dump"; dumper=dump_postgres ;;
    mysql://*) ext="sql.gz"; dumper=dump_mysql ;;
    *)
      log "FAIL $target: unsupported URL scheme"
      failed+=("$target")
      continue
      ;;
  esac

  days_key="BACKUP_DAYS_$(printf '%s' "$target" | tr '[:lower:]-' '[:upper:]_')"
  backup_due_today "${!days_key:-}" "$day_of_week"
  case $? in
    0) ;;
    1)
      log "SKIP $target: not scheduled today ($days_key=${!days_key})"
      skipped=$((skipped + 1))
      continue
      ;;
    *)
      log "FAIL $target: $days_key must list weekdays 1-7"
      failed+=("$target")
      continue
      ;;
  esac

  # Light dump: leave out the rows of BACKUP_SKIP_DATA tables, except in the run copied to monthly/.
  skip_key="BACKUP_SKIP_DATA_$(printf '%s' "$target" | tr '[:lower:]-' '[:upper:]_')"
  skip=""
  if [ -n "${!skip_key:-}" ]; then
    if [ "$dumper" != dump_postgres ] || ! skip="$(skip_data_tables "${!skip_key}" | tr '\n' ' ')"; then
      log "FAIL $target: $skip_key must list schema.table names of a PostgreSQL target"
      failed+=("$target")
      continue
    fi
    backup_is_full "${!days_key:-}" "$day_of_week" "$day_of_month" && skip=""
  fi
  kind=""
  [ -n "$skip" ] && kind="light."

  raw="$work/$target.$ext"
  enc="$raw.age"
  name="$target/$stamp.$kind$ext.age"
  log "START $target${skip:+ (light: rows of ${skip% } left out)}"

  schema_key="BACKUP_SCHEMA_$(printf '%s' "$target" | tr '[:lower:]-' '[:upper:]_')"
  : >"$work/$target.err"
  "$dumper" "$url" "$raw" "$work/$target.err" "${!schema_key:-}" "$skip"
  status=$?
  if [ "$status" -ne 0 ]; then
    # Never log the raw client error: libpq and mysql can echo parts of the connection string.
    log "FAIL $target: dump failed (exit $status, $(classify_dump_error "$work/$target.err"))"
    failed+=("$target")
    rm -f "$raw" "$raw.manifest.tsv"
    continue
  fi

  manifest_enc="$raw.manifest.tsv.age"
  if ! age --encrypt --recipient "$AGE_RECIPIENT" --output "$enc" "$raw" \
    || ! age --encrypt --recipient "$AGE_RECIPIENT" --output "$manifest_enc" "$raw.manifest.tsv"; then
    log "FAIL $target: encryption failed"
    failed+=("$target")
    rm -f "$raw" "$raw.manifest.tsv" "$enc" "$manifest_enc"
    continue
  fi
  tables="$(wc -l <"$raw.manifest.tsv")"
  rm -f "$raw" "$raw.manifest.tsv"

  manifest_name="${name%.age}.manifest.tsv.age"
  sums="$raw.sums"
  signed=0
  if [ -n "$signing_key" ] && write_backup_sums "$name" "$enc" "$manifest_name" "$manifest_enc" >"$sums" \
    && sign_backup_sums "$signing_key" "$sums"; then
    signed=1
  fi
  # A signing failure still uploads the (unsigned) backup, so the data is kept, and fails the
  # target below so the heartbeat alerts.
  if ! upload_backup daily; then
    log "FAIL $target: upload failed"
    failed+=("$target")
    rm -f "$enc" "$manifest_enc" "$sums" "$sums.sig"
    continue
  fi
  # Weekly and monthly copies live under their own prefixes so R2 lifecycle rules can expire each
  # tier on its own schedule (backup_tiers: Sunday and the 1st, or every run of a BACKUP_DAYS target).
  copy_ok=1
  for tier in $(backup_tiers "${!days_key:-}" "$day_of_week" "$day_of_month"); do
    upload_backup "$tier" || copy_ok=0
  done
  if [ "$copy_ok" = 0 ]; then
    log "FAIL $target: weekly/monthly copy failed"
    failed+=("$target")
    rm -f "$enc" "$manifest_enc" "$sums" "$sums.sig"
    continue
  fi
  if [ -n "$signing_key" ] && [ "$signed" != 1 ]; then
    log "FAIL $target: signing failed (uploaded unsigned as daily/$name; check BACKUP_SIGNING_KEY)"
    failed+=("$target")
    rm -f "$enc" "$manifest_enc" "$sums" "$sums.sig"
    continue
  fi

  bytes="$(stat -c %s "$enc")"
  total_bytes=$((total_bytes + bytes))
  succeeded=$((succeeded + 1))
  log "OK $target $bytes bytes, $tables tables -> daily/$name$([ "$signed" = 1 ] && printf ' (signed)')"
  rm -f "$enc" "$manifest_enc" "$sums" "$sums.sig"
done

ok=true
[ "${#failed[@]}" -gt 0 ] && ok=false
log "DONE ok=$ok succeeded=$succeeded skipped=$skipped failed=${#failed[@]} bytes=$total_bytes"

if [ -n "${HEARTBEAT_URL:-}" ]; then
  failed_json="$(printf '%s\n' "${failed[@]+"${failed[@]}"}" | jq -R . | jq -sc 'map(select(length > 0))')"
  body="$(jq -nc --argjson ok "$ok" --argjson succeeded "$succeeded" --argjson failed "$failed_json" \
    --argjson bytes "$total_bytes" --arg stamp "$stamp" \
    '{job: "db-backup", ok: $ok, succeeded: $succeeded, failed: $failed, bytes: $bytes, stamp: $stamp}')"
  if ! curl --silent --show-error --fail --max-time 20 --retry 3 \
    -H "Authorization: Bearer ${HEARTBEAT_TOKEN:-}" -H 'Content-Type: application/json' \
    --data "$body" "$HEARTBEAT_URL" >/dev/null; then
    log "WARN heartbeat failed; the monitor will alert on the missing heartbeat"
  fi
fi

[ "$ok" = true ]
