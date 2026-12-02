#!/usr/bin/env bash
# Monthly automated restore drill (Railway service `restore-drill` in ops-restore-drill, 1st at
# 03:00 UTC). Restores into PostgreSQL in this container, then removes the temporary data.
# DRILL_EXPECTED_TARGETS adds inventory aliases to bucket discovery; DRILL_TARGETS selects an explicit drill.
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

: "${BACKUP_BUCKET:?BACKUP_BUCKET is required}"

fail_target_selection() {
  local category="$1" message="$2" body
  echo "FAIL $category: $message" >&2
  if [ -n "${HEARTBEAT_URL:-}" ]; then
    body="$(jq -nc --arg failed "$category" '{job:"restore-drill",ok:false,failed:[$failed]}')"
    curl --silent --fail --max-time 20 --retry 3 -H "Authorization: Bearer ${HEARTBEAT_TOKEN:-}" \
      -H 'Content-Type: application/json' --data "$body" "$HEARTBEAT_URL" >/dev/null 2>&1 || true
  fi
  exit 1
}

target_basis=explicit
if [ -z "${DRILL_TARGETS:-}" ]; then
  listing="$(rclone lsf --dirs-only "r2:$BACKUP_BUCKET/daily/" 2>/dev/null)" \
    || fail_target_selection target-discovery "could not list daily backups"
  expected_aliases="$(restore_drill_targets "" "${DRILL_EXPECTED_TARGETS:-}")" \
    || fail_target_selection target-configuration "invalid expected backup alias"
  DRILL_TARGETS="$(restore_drill_targets "$listing" "$expected_aliases")" \
    || fail_target_selection target-discovery "invalid directory name in daily backups"
  [ -n "$DRILL_TARGETS" ] || fail_target_selection target-discovery "no backup targets found"
  target_basis=discovered
  [ -z "$expected_aliases" ] || target_basis='expected-and-discovered'
fi
export DRILL_TARGETS

pgbin="$(find /usr/lib/postgresql -maxdepth 2 -type d -name bin | sort -V | tail -n 1)"
[ -x "$pgbin/initdb" ] || { echo "FATAL no PostgreSQL server binaries in this image" >&2; exit 2; }

# Hardening (a dump is untrusted input: anyone who could write the bucket could plant SQL):
# - the server starts with an EMPTY environment, so it never holds AGE_IDENTITY, R2 or heartbeat
#   credentials even if SQL reaches it;
# - no TCP: only a unix socket inside the 0700 temp dir;
# - restores run as `drill`, a NON-superuser (CREATEDB, CREATEROLE for the RLS policy roles), so
#   COPY ... TO PROGRAM, untrusted languages and file access are refused. BYPASSRLS only lets the
#   row counts see rows behind FORCE ROW LEVEL SECURITY, as the manifest (taken as owner) does.
scratch="$(mktemp -d)"   # mode 0700
stop_server() {
  env -i PATH="$PATH" "$pgbin/pg_ctl" -D "$scratch/db" -m fast -w stop >/dev/null 2>&1 || true
  rm -rf "$scratch"
}
trap stop_server EXIT
env -i PATH="$PATH" "$pgbin/initdb" -D "$scratch/db" -U bootstrap --auth=trust -E UTF8 --no-instructions >/dev/null
env -i PATH="$PATH" "$pgbin/pg_ctl" -D "$scratch/db" -w -l "$scratch/server.log" \
  -o "-c listen_addresses='' -c unix_socket_directories=$scratch -c fsync=off" start >/dev/null
env -i PATH="$PATH" psql --host="$scratch" --username=bootstrap --dbname=postgres --no-psqlrc --quiet \
  --set ON_ERROR_STOP=1 --command="CREATE ROLE drill LOGIN CREATEDB CREATEROLE BYPASSRLS NOSUPERUSER" >/dev/null
export DRILL_PG_ADMIN_URL="postgresql://drill@/postgres?host=$scratch"

# Not exec: the trap must stop the scratch server after the drill reports its heartbeat.
DRILL_TARGET_BASIS="$target_basis" "$(dirname "$0")/restore-drill.sh"
