#!/usr/bin/env bash
# Shared helpers for backup.sh, restore.sh and restore-drill.sh.

# Decode %XX escapes exactly once. "+" stays literal (URI userinfo is not form encoding) and
# existing backslashes are protected from printf's escape handling.
urldecode() {
  local value="${1//\\/\\\\}"
  printf '%b' "${value//%/\\x}"
}

# Parse mysql://user[:password]@host[:port]/database[?params] into MYSQL_URL_* variables.
# Handles percent-encoded components, a missing password and bracketed IPv6 hosts.
parse_mysql_url() {
  local url="$1"
  local re='^mysql://([^:@/]+)(:([^@]*))?@(\[[0-9A-Fa-f:.]+\]|[^:/?]+)(:([0-9]+))?/([^?]+)'
  if [[ ! "$url" =~ $re ]]; then
    return 1
  fi
  MYSQL_URL_USER="$(urldecode "${BASH_REMATCH[1]}")"
  MYSQL_URL_PASSWORD="$(urldecode "${BASH_REMATCH[3]}")"
  MYSQL_URL_HOST="${BASH_REMATCH[4]#[}"
  MYSQL_URL_HOST="${MYSQL_URL_HOST%]}"
  MYSQL_URL_PORT="${BASH_REMATCH[6]:-3306}"
  MYSQL_URL_DATABASE="$(urldecode "${BASH_REMATCH[7]}")"
  export MYSQL_URL_USER MYSQL_URL_PASSWORD MYSQL_URL_HOST MYSQL_URL_PORT MYSQL_URL_DATABASE
}

# Point a postgres:// URL at another database: replace the path and drop any dbname= query
# parameter, which libpq would otherwise let override the path.
pg_url_with_database() {
  local url="$1" db="$2" base query="" param
  local -a params=() kept=()
  base="${url%%\?*}"
  if [ "$base" != "$url" ]; then
    IFS='&' read -r -a params <<<"${url#*\?}"
    for param in "${params[@]}"; do
      # libpq decodes keys before use, so %64bname is dbname too.
      [[ "$(urldecode "${param%%=*}")" == dbname ]] || kept+=("$param")
    done
    [ "${#kept[@]}" -gt 0 ] && query="?$(IFS='&'; printf '%s' "${kept[*]}")"
  fi
  printf '%s/%s%s' "${base%/*}" "$db" "$query"
}

# Map a client error file to a short, secret-free category for the logs.
classify_dump_error() {
  local file="$1"
  if [ ! -s "$file" ]; then echo "no error output"
  elif grep -q '^cross-schema dependency' "$file"; then echo "cross-schema dependency (schema dump cannot restore alone)"
  elif grep -qi 'permission denied' "$file"; then echo "permission denied"
  elif grep -qiE 'password authentication failed|access denied' "$file"; then echo "authentication failed"
  elif grep -qiE 'could not connect|connection refused|timeout|could not translate host|unknown mysql server host' "$file"; then echo "connection failed"
  elif grep -qiE 'server version|version mismatch' "$file"; then echo "client/server version mismatch"
  elif grep -qiE 'already exists|does not exist' "$file"; then echo "object exists / missing"
  elif grep -qiE 'invalid|unrecognized|syntax' "$file"; then echo "invalid connection URL, option or SQL"
  else echo "see a manual run for details"
  fi
}

# A manifest is "name<TAB>count" lines with integer counts; anything else means a failed count.
valid_manifest() {
  [ -f "$1" ] && ! grep -qvE $'^[^\t]+\t[0-9]+$' "$1"
}

# Combine bucket directory names and configured backup aliases into a drill target list.
restore_drill_targets() {
  local target
  local -a discovered=() expected_targets=() targets=()
  mapfile -t discovered <<<"$1"
  read -r -a expected_targets <<<"${2//$'\n'/ }"
  for target in "${discovered[@]}" "${expected_targets[@]}"; do
    target="${target%/}"
    [ -n "$target" ] || continue
    [[ "$target" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    targets+=("$target")
  done
  if [ "${#targets[@]}" -gt 0 ]; then
    printf '%s\n' "${targets[@]}" | LC_ALL=C sort -u | paste -sd ' ' -
  fi
}

# pg_restore emits `SET transaction_timeout = 0;` in the script preamble; servers before 17
# reject it. Remove it only from the preamble (before the first CREATE/ALTER/COPY/SELECT), so a
# data row that happens to start with the same text is never touched.
strip_pg_preamble_setting() {
  awk '!body && /^SET transaction_timeout = / {next}
       /^(CREATE|ALTER|COPY|SELECT|COMMENT) / {body = 1}
       {print}' "$1" >"$1.tmp" && mv "$1.tmp" "$1"
}

# Neon keeps an internal `pg_attver` entry in column options, and pg_dump writes it out as
# `ALTER TABLE ONLY t ALTER COLUMN c SET (pg_attver=N);`. Vanilla PostgreSQL rejects the
# parameter, which made the empire database impossible to restore outside Neon (drill
# 2026-11-18). Remove the entry, and the statement when nothing else is left; other options
# stay. Only top-level statements are edited: COPY data blocks (`COPY ... FROM stdin;` to `\.`),
# dollar-quoted bodies (`$tag$ ... $tag$`) and single-quoted literals spanning lines (multi-line
# COMMENT text) pass unchanged; `--` comments and `''` escapes are honoured.
# Identifiers may be double-quoted (spaces, doubled quotes) as pg_dump writes them.
strip_neon_column_options() {
  awk '
    BEGIN {
      id = "(\"([^\"]|\"\")+\"|[^ .\"]+)"
      stmt = "^ALTER TABLE (ONLY )?" id "(\\." id ")? ALTER COLUMN " id " SET \\([^()]*\\);$"
      q = sprintf("%c", 39)
    }
    # Track lexical state across lines: inside a single-quoted literal (inq) or a dollar-quoted
    # body (tag). Only a line that starts outside both is a top-level statement.
    function scan(line,    i, n, c, rest, pos) {
      i = 1; n = length(line)
      while (i <= n) {
        if (tag != "") {
          pos = index(substr(line, i), tag)
          if (!pos) return
          i += pos - 1 + length(tag); tag = ""; continue
        }
        c = substr(line, i, 1)
        if (inq) {
          if (c == q) { if (substr(line, i + 1, 1) == q) i += 2; else { inq = 0; i++ } } else i++
          continue
        }
        if (c == q) { inq = 1; i++; continue }
        if (c == "\"") { pos = index(substr(line, i + 1), "\""); if (!pos) return; i += pos + 1; continue }
        if (c == "-" && substr(line, i + 1, 1) == "-") return
        if (c == "$") {
          rest = substr(line, i)
          if (match(rest, /^\$[A-Za-z_][A-Za-z_0-9]*\$|^\$\$/)) { tag = substr(rest, 1, RLENGTH); i += RLENGTH; continue }
        }
        i++
      }
    }
    copy { if ($0 == "\\.") copy = 0; print; next }
    !inq && tag == "" && /^COPY .* FROM stdin;$/ { copy = 1; print; next }
    !inq && tag == "" && $0 ~ stmt && /pg_attver=/ {
      match($0, / SET \([^()]*\);$/)
      head = substr($0, 1, RSTART + 5); opts = substr($0, RSTART + 6); sub(/\);$/, "", opts)
      n = split(opts, parts, /, */); kept = ""
      for (i = 1; i <= n; i++) if (parts[i] !~ /^pg_attver=/) kept = kept (kept == "" ? "" : ", ") parts[i]
      if (kept != "") print head kept ");"
      next
    }
    { scan($0); print }' "$1" >"$1.tmp" && mv "$1.tmp" "$1"
}

# A one-schema dump (BACKUP_SCHEMA_<NAME>) restores alone only if nothing in it points outside the
# schema (pg_catalog and information_schema excepted). Counts, in one query:
#   foreign keys to tables in other schemas (e.g. auth.users),
#   views or rules in the schema that read relations or call functions of other schemas,
#   extensions installed into the schema (pg_dump --schema leaves CREATE EXTENSION out),
#   columns whose type lives in another schema (enums, domains, extension types),
#   column defaults calling functions or sequences of other schemas (nextval('other.seq')),
#   row-level security policies calling functions or reading tables of other schemas (auth.uid()),
#   oid columns or domains over oid (large-object references: pg_dump --schema leaves large
#   objects out), triggers whose function lives in another schema,
#   partitions or inheritance children that cross the schema boundary (rows the manifest counts
#   through the parent but pg_dump --schema leaves out).
pg_cross_schema_fk_sql_for() {
  printf '%s' "SELECT
 (SELECT count(*) FROM pg_constraint c
   JOIN pg_class s ON s.oid = c.conrelid JOIN pg_namespace sn ON sn.oid = s.relnamespace
   JOIN pg_class r ON r.oid = c.confrelid JOIN pg_namespace rn ON rn.oid = r.relnamespace
  WHERE c.contype = 'f' AND sn.nspname = '$1' AND rn.nspname <> '$1')
+(SELECT count(DISTINCT (w.oid, d.refobjid)) FROM pg_rewrite w
   JOIN pg_class v ON v.oid = w.ev_class JOIN pg_namespace vn ON vn.oid = v.relnamespace
   JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = w.oid
   LEFT JOIN pg_proc fp ON d.refclassid = 'pg_proc'::regclass AND fp.oid = d.refobjid
   LEFT JOIN pg_class rc ON d.refclassid = 'pg_class'::regclass AND rc.oid = d.refobjid
   JOIN pg_namespace rn ON rn.oid = coalesce(fp.pronamespace, rc.relnamespace)
  WHERE vn.nspname = '$1' AND rn.nspname NOT IN ('$1', 'pg_catalog', 'information_schema'))
+(SELECT count(*) FROM pg_extension e JOIN pg_namespace en ON en.oid = e.extnamespace
  WHERE en.nspname = '$1')
+(SELECT count(*) FROM pg_attribute a
   JOIN pg_class t ON t.oid = a.attrelid JOIN pg_namespace tn ON tn.oid = t.relnamespace
   JOIN pg_type y ON y.oid = a.atttypid JOIN pg_namespace yn ON yn.oid = y.typnamespace
  WHERE tn.nspname = '$1' AND a.attnum > 0 AND NOT a.attisdropped
    AND yn.nspname NOT IN ('$1', 'pg_catalog', 'information_schema'))
+(SELECT count(DISTINCT (d.objid, d.refobjid)) FROM pg_attrdef ad
   JOIN pg_class t ON t.oid = ad.adrelid JOIN pg_namespace tn ON tn.oid = t.relnamespace
   JOIN pg_depend d ON d.classid = 'pg_attrdef'::regclass AND d.objid = ad.oid
   LEFT JOIN pg_proc fp ON d.refclassid = 'pg_proc'::regclass AND fp.oid = d.refobjid
   LEFT JOIN pg_class rc ON d.refclassid = 'pg_class'::regclass AND rc.oid = d.refobjid
   JOIN pg_namespace rn ON rn.oid = coalesce(fp.pronamespace, rc.relnamespace)
  WHERE tn.nspname = '$1' AND rn.nspname NOT IN ('$1', 'pg_catalog', 'information_schema'))
+(SELECT count(DISTINCT (d.objid, d.refobjid)) FROM pg_policy po
   JOIN pg_class t ON t.oid = po.polrelid JOIN pg_namespace tn ON tn.oid = t.relnamespace
   JOIN pg_depend d ON d.classid = 'pg_policy'::regclass AND d.objid = po.oid
   LEFT JOIN pg_proc fp ON d.refclassid = 'pg_proc'::regclass AND fp.oid = d.refobjid
   LEFT JOIN pg_class rc ON d.refclassid = 'pg_class'::regclass AND rc.oid = d.refobjid
   JOIN pg_namespace rn ON rn.oid = coalesce(fp.pronamespace, rc.relnamespace)
  WHERE tn.nspname = '$1' AND rn.nspname NOT IN ('$1', 'pg_catalog', 'information_schema'))
+(SELECT count(*) FROM pg_attribute a
   JOIN pg_class t ON t.oid = a.attrelid JOIN pg_namespace tn ON tn.oid = t.relnamespace
  WHERE tn.nspname = '$1' AND t.relkind IN ('r', 'p') AND a.attnum > 0 AND NOT a.attisdropped
    AND (a.atttypid = 'oid'::regtype
         OR a.atttypid IN (SELECT oid FROM pg_type WHERE typtype = 'd' AND typbasetype = 'oid'::regtype)))
+(SELECT count(*) FROM pg_trigger g
   JOIN pg_class t ON t.oid = g.tgrelid JOIN pg_namespace tn ON tn.oid = t.relnamespace
   JOIN pg_proc fp ON fp.oid = g.tgfoid JOIN pg_namespace fn ON fn.oid = fp.pronamespace
  WHERE tn.nspname = '$1' AND NOT g.tgisinternal
    AND fn.nspname NOT IN ('$1', 'pg_catalog', 'information_schema'))
+(SELECT count(*) FROM pg_inherits i
   JOIN pg_class p ON p.oid = i.inhparent JOIN pg_namespace pn ON pn.oid = p.relnamespace
   JOIN pg_class k ON k.oid = i.inhrelid JOIN pg_namespace kn ON kn.oid = k.relnamespace
  WHERE pn.nspname <> kn.nspname AND '$1' IN (pn.nspname, kn.nspname))"
}


PG_COUNT_SQL="SELECT table_schema || '.' || table_name,
       (xpath('/row/c/text()', query_to_xml(
          format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name), false, true, '')))[1]::text
FROM information_schema.tables
WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('pg_catalog', 'information_schema')
ORDER BY 1"

# PG_COUNT_SQL limited to one schema (a name already checked by valid_schema_name).
pg_count_sql_for() {
  if [ -n "${1:-}" ]; then
    local quote="'" filter
    filter="AND table_schema = ${quote}$1${quote}"$'\n'"ORDER BY 1"
    printf '%s' "${PG_COUNT_SQL/ORDER BY 1/$filter}"
  else
    printf '%s' "$PG_COUNT_SQL"
  fi
}

# A plain lower-case identifier: the only form accepted for BACKUP_SCHEMA_<NAME>.
valid_schema_name() {
  [[ "${1:-}" =~ ^[a-z_][a-z0-9_]{0,62}$ ]]
}

# Exact row count per base table of a live database, as "schema.table<TAB>count" lines.
pg_table_counts() {
  psql --dbname="$1" --no-psqlrc --quiet --no-align --tuples-only --field-separator=$'\t' \
    --set ON_ERROR_STOP=1 --command="$PG_COUNT_SQL"
}

# Stop a coprocess: ask it to finish, then kill it if it is still running after 10 s.
stop_coproc() {
  local pid="$1"
  [ -n "$pid" ] || return 0
  for _ in $(seq 1 10); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
  done
  kill "$pid" 2>/dev/null
  sleep 1
  kill -9 "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  return 0
}

# pg_dump plus a row-count manifest taken from the very same snapshot: one REPEATABLE READ
# transaction stays open, exports its snapshot to pg_dump and then counts every table, so rows
# written meanwhile can never make the manifest disagree with the dump. Every coprocess write
# and read is guarded (the callers ignore SIGPIPE), and the coprocess is always stopped.
# An optional 5th argument dumps and counts one schema only (a shared database such as Supabase,
# whose auth tables a read-only role cannot dump under row-level security).
#   pg_dump_with_manifest <url> <dump-file> <manifest-file> <stderr-file> [schema]
pg_dump_with_manifest() {
  local url="$1" out="$2" manifest="$3" err="$4" schema="${5:-}" skip="${6:-}" snapshot="" line="" status=0
  local -a only=() skip_tables=()
  local t
  if [ -n "$schema" ]; then
    valid_schema_name "$schema" || return 64
    only=(--schema="$schema")
  fi
  # Light dump: leave these tables' rows out (their definitions stay in the dump).
  if [ -n "${skip//[ ,]/}" ]; then
    skip_data_tables "$skip" >/dev/null || return 64
    mapfile -t skip_tables < <(skip_data_tables "$skip")
    for t in "${skip_tables[@]}"; do
      only+=(--exclude-table-data="$t")
    done
  fi
  local to_psql="" from_psql="" psql_pid=""
  # exec: the coprocess PID is psql itself, so killing it never leaves a client behind.
  coproc SNAP {
    exec psql --dbname="$url" --no-psqlrc --quiet --no-align --tuples-only --field-separator=$'\t' \
      --set ON_ERROR_STOP=1 2>>"$err"
  }
  # A client that fails immediately may already be gone, and bash then unsets SNAP.
  to_psql="${SNAP[1]-}"
  from_psql="${SNAP[0]-}"
  psql_pid="${SNAP_PID-}"
  if [ -z "$to_psql" ] || [ -z "$from_psql" ]; then
    stop_coproc "$psql_pid"
    return 1
  fi
  if ! printf '%s\n' "BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;" "SELECT pg_export_snapshot();" 1>&"$to_psql" 2>/dev/null \
    || ! IFS= read -r -t 120 snapshot <&"$from_psql" \
    || [[ ! "$snapshot" =~ ^[0-9A-Fa-f-]+$ ]]; then
    kill "$psql_pid" 2>/dev/null
    stop_coproc "$psql_pid"
    return 1
  fi
  if [ -n "$schema" ]; then
    local external=""
    if ! printf '%s;\n' "$(pg_cross_schema_fk_sql_for "$schema")" 1>&"$to_psql" 2>/dev/null \
      || ! IFS= read -r -t 120 external <&"$from_psql" || [[ ! "$external" =~ ^[0-9]+$ ]]; then
      kill "$psql_pid" 2>/dev/null
      stop_coproc "$psql_pid"
      return 1
    fi
    if [ "$external" != 0 ]; then
      echo "cross-schema dependency: $external objects in schema $schema depend on other schemas" >>"$err"
      kill "$psql_pid" 2>/dev/null
      stop_coproc "$psql_pid"
      return 65
    fi
  fi
  pg_dump --snapshot="$snapshot" --format=custom --compress=6 --no-owner --no-privileges "${only[@]}" \
    --dbname="$url" --file="$out" 2>>"$err" || status=1
  if [ "$status" = 0 ]; then
    if printf '%s;\n' "$(pg_count_sql_for "$schema")" "SELECT '__END__'" 1>&"$to_psql" 2>/dev/null; then
      : >"$manifest"
      while IFS= read -r -t 600 line <&"$from_psql"; do
        [ "$line" = "__END__" ] && break
        printf '%s\n' "$line" >>"$manifest"
      done
    fi
    [ "$line" = "__END__" ] || status=1
  fi
  if [ "$status" = 0 ]; then
    printf '%s\n' "COMMIT;" '\q' 1>&"$to_psql" 2>/dev/null || true
  else
    kill "$psql_pid" 2>/dev/null   # timeout or error: never wait on a client that may be blocked
  fi
  stop_coproc "$psql_pid"
  if [ "$status" = 0 ] && [ "${#skip_tables[@]}" -gt 0 ] \
    && ! zero_manifest_counts "$manifest" "${skip_tables[@]}"; then
    echo "BACKUP_SKIP_DATA names a table that does not exist" >>"$err"
    return 65
  fi
  [ "$status" = 0 ] \
    && pg_restore --file=/dev/null "$out" 2>>"$err" \
    && valid_manifest "$manifest"
}

# Row counts taken from a mysqldump file written with --skip-extended-insert and --add-locks:
# one INSERT per row, and table data only between `LOCK TABLES <t> WRITE;` and `UNLOCK TABLES;`.
# Only those INSERTs count, so INSERT text inside a dumped routine never adds phantom rows.
# Quoted identifiers are parsed with doubled-backtick escaping. Tables without rows count as 0.
mysql_manifest_from_dump() {
  gunzip -c "$1" | awk '
    function ident(s, start,    i, c, out) {
      out = ""
      for (i = start; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "`") {
          if (substr(s, i + 1, 1) == "`") { out = out "`"; i++; continue }
          return out
        }
        out = out c
      }
      return ""
    }
    # Routines and events come after all table data; nothing past this point is row data.
    /^-- Dumping (routines|events) for database/ { done = 1 }
    done                         { next }
    # Trigger and routine bodies are written between DELIMITER ;; and DELIMITER ;
    /^DELIMITER ;;/              { body = 1; next }
    /^DELIMITER ;$/              { body = 0; next }
    body                         { next }
    /^CREATE TABLE `/            { t = ident($0, 15); if (!(t in n)) n[t] = 0; next }
    /^LOCK TABLES `.*` WRITE;$/  { data = ident($0, 14); next }
    /^UNLOCK TABLES;$/           { data = ""; next }
    data != "" && index($0, "INSERT INTO `") == 1 {
      if (ident($0, 14) == data) n[data]++
    }
    END { for (t in n) printf "%s\t%d\n", t, n[t] }' | LC_ALL=C sort
}

# Exact row count per base table of a live MySQL database; parse_mysql_url must have run first.
# Fails if any count fails, instead of emitting an empty count.
mysql_table_counts() {
  local tables table count
  tables="$(MYSQL_PWD="$MYSQL_URL_PASSWORD" mysql --host="$MYSQL_URL_HOST" --port="$MYSQL_URL_PORT" \
    --user="$MYSQL_URL_USER" --batch --skip-column-names "$MYSQL_URL_DATABASE" \
    --execute="SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'")" || return 1
  {
    while IFS= read -r table; do
      [ -n "$table" ] || continue
      count="$(MYSQL_PWD="$MYSQL_URL_PASSWORD" mysql --host="$MYSQL_URL_HOST" --port="$MYSQL_URL_PORT" \
        --user="$MYSQL_URL_USER" --batch --skip-column-names "$MYSQL_URL_DATABASE" \
        --execute="SELECT COUNT(*) FROM \`${table//\`/\`\`}\`")" || return 1
      [[ "$count" =~ ^[0-9]+$ ]] || return 1
      printf '%s\t%s\n' "$table" "$count"
    done <<<"$tables"
  } >"${MYSQL_COUNTS_OUT:?set MYSQL_COUNTS_OUT}.unsorted" || return 1
  LC_ALL=C sort "$MYSQL_COUNTS_OUT.unsorted" >"$MYSQL_COUNTS_OUT" && rm -f "$MYSQL_COUNTS_OUT.unsorted"
}

# Roles named in the TO clause of the archive's POLICY entries. Roles are cluster-wide and not
# part of a database dump, so restoring onto a fresh server fails with "role … does not exist"
# unless they exist first. Only POLICY archive entries are rendered (never table data or function
# bodies), and identifiers are tokenized with PostgreSQL quoting ("a""b", commas inside quotes).
# Prints one role name per line.
#   pg_policy_roles <custom-format-archive> <work-dir>
pg_policy_roles() {
  local archive="$1" dir="$2"
  pg_restore --list "$archive" | grep -E '^[0-9]+; [0-9]+ [0-9]+ POLICY ' >"$dir/policies.list" || return 0
  pg_restore --use-list="$dir/policies.list" --file="$dir/policies.sql" "$archive" || return 1
  awk '
    function flush() {
      if (quoted) { if (tok != "public") roles[tok] = 1 }  # "public" is a reserved role name
      else if (tok != "" && tok != "public" && tok != "PUBLIC" && tok != "CURRENT_USER" && tok != "SESSION_USER" && tok != "CURRENT_ROLE") roles[tok] = 1
      tok = ""; quoted = 0
    }
    /^CREATE POLICY / { stmt = ""; inpol = 1 }
    inpol { stmt = stmt " " $0; if ($0 ~ /;[[:space:]]*$/) { parse(stmt); inpol = 0 } }
    function parse(st,    i, c, n, inq, depth, state, word) {
      # Walk the statement outside quotes/parentheses; collect identifiers after " TO ".
      state = 0; inq = 0; depth = 0; tok = ""; quoted = 0; word = ""
      n = length(st)
      for (i = 1; i <= n; i++) {
        c = substr(st, i, 1)
        if (inq) {
          if (c == "\"") { if (substr(st, i + 1, 1) == "\"") { tok = tok "\""; i++ } else inq = 0 }
          else tok = tok c
          continue
        }
        if (c == "\"") { inq = 1; quoted = 1; continue }
        if (c == "(") depth++
        if (c == ")") depth--
        if (depth > 0) continue
        if (state == 1) {
          if (c == ",") { flush(); continue }
          if (c ~ /[[:space:];]/) {
            if (!quoted && (tok == "USING" || tok == "WITH")) { tok = ""; break }
            if (tok != "" || quoted) flush()
            if (c == ";") break
            continue
          }
          tok = tok c
          continue
        }
        if (c ~ /[[:space:]]/) { if (word == "TO") { state = 1; tok = "" } word = ""; continue }
        word = word c
      }
      if (state == 1) flush()
    }
    END { for (r in roles) if (r != "") print r }
  ' "$dir/policies.sql" | LC_ALL=C sort -u
}

# Create every policy role the archive needs that the target server lacks, as NOLOGIN roles.
#   ensure_policy_roles <custom-format-archive> <database-url> <work-dir>
ensure_policy_roles() {
  local role roles
  roles="$(pg_policy_roles "$1" "$3")" || return 1
  while IFS= read -r role; do
    [ -n "$role" ] || continue
    psql --dbname="$2" --no-psqlrc --quiet --set ON_ERROR_STOP=1 --set role="$role" <<'SQL' || return 1
SELECT format('CREATE ROLE %I NOLOGIN', :'role') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'role') \gexec
SQL
    echo "ensured role $role"
  done <<<"$roles"
}

# Whether a target is due today. `days` lists ISO weekdays (1 = Monday ... 7 = Sunday) separated
# by spaces or commas; empty means every day. Exit 0 = due, 1 = not today, 2 = `days` is malformed
# (a typo must fail the target loudly, not silently stop its backups).
#   backup_due_today <days> <iso-weekday>
backup_due_today() {
  local days="${1//,/ }" today="$2" d due=1
  [ -n "${days// /}" ] || return 0
  for d in $days; do
    case "$d" in
      [1-7]) [ "$d" = "$today" ] && due=0 ;;
      *) return 2 ;;
    esac
  done
  return "$due"
}

# The extra tiers a dump made today is copied to, one per line. A nightly target: Sunday's dump
# goes to weekly/ and the 1st's to monthly/. A target with BACKUP_DAYS runs too seldom for that
# to catch it, so every one of its dumps goes to weekly/ and every one in days 1-7 to monthly/
# (at least one each week and each month; an occasional second copy only expires with its tier).
#   backup_tiers <days> <iso-weekday> <day-of-month>
backup_tiers() {
  local days="${1//,/ }" dow="$2" dom="$3"
  if [ -n "${days// /}" ]; then
    echo weekly
    [ "${dom#0}" -le 7 ] && echo monthly
  else
    [ "$dow" = "7" ] && echo weekly
    [ "$dom" = "01" ] && echo monthly
  fi
  return 0
}

# Light dumps (BACKUP_SKIP_DATA_<NAME>): the tables whose rows most runs leave out, so a database
# with a large append-only table (the knowledge store's store_versions) does not send it over a
# metered network every time. Its schema is still dumped; only the run that is copied to monthly/
# (backup_is_full) dumps every row.
#
# The listed tables, one per line. Each must be a plain lower-case "schema.table" name (spaces or
# commas between them); exit 2 on anything else, so a typo fails the target instead of silently
# dumping (or leaving out) the wrong table.
#   skip_data_tables <list>
skip_data_tables() {
  local list="${1//,/ }" t
  for t in $list; do
    [[ "$t" =~ ^[a-z_][a-z0-9_]{0,62}\.[a-z_][a-z0-9_]{0,62}$ ]] || return 2
  done
  for t in $list; do
    printf '%s\n' "$t"
  done
  return 0
}

# Whether today's dump of a target is full: the one copied to monthly/ (see backup_tiers).
#   backup_is_full <days> <iso-weekday> <day-of-month>
backup_is_full() {
  [[ $'\n'"$(backup_tiers "$@")"$'\n' == *$'\n'monthly$'\n'* ]]
}

# A light dump holds no rows of the left-out tables, so its manifest says 0 for them and the
# restore drill expects them empty. Exit 3 if a listed table is not in the manifest (a name that
# matches no table: pg_dump --exclude-table-data would ignore it without a word).
#   zero_manifest_counts <manifest> <schema.table>...
zero_manifest_counts() {
  local manifest="$1" t
  shift
  for t in "$@"; do
    # No pipe into grep -q: under pipefail with SIGPIPE ignored (backup.sh) an early exit of
    # grep would fail the writer and so the match.
    awk -F'\t' -v t="$t" '$1 == t { found = 1 } END { exit !found }' "$manifest" || return 3
  done
  awk -F'\t' -v OFS='\t' -v list="$*" '
    BEGIN { n = split(list, names, " "); for (i = 1; i <= n; i++) skip[names[i]] = 1 }
    ($1 in skip) { $2 = 0 }
    { print }' "$manifest" >"$manifest.tmp" && mv "$manifest.tmp" "$manifest"
}

# Apply a gzipped mysqldump to the database in MYSQL_URL_* (see parse_mysql_url). The dump is
# untrusted input (anyone with the public AGE_RECIPIENT can encrypt one), so --sandbox makes the
# client refuse its own commands that reach this host (`\! cmd` / `system`, `source`, `tee`,
# `pager`), and --local-infile=0 refuses LOAD DATA LOCAL INFILE. Needs a MariaDB client with
# --sandbox (10.11.8 or newer; Debian bookworm ships it).
#   mysql_apply_dump <dump.sql.gz>
mysql_apply_dump() {
  gunzip -c "$1" | MYSQL_PWD="$MYSQL_URL_PASSWORD" mysql --sandbox --local-infile=0 \
    --host="$MYSQL_URL_HOST" --port="$MYSQL_URL_PORT" --user="$MYSQL_URL_USER" "$MYSQL_URL_DATABASE"
}

# Backup signatures. age gives secrecy only: anyone with the public AGE_RECIPIENT can encrypt a
# forged dump and a matching manifest and put them in the bucket. So each backup also gets a
# checksum list, "<stem>.sums" (its object names and the SHA-256 of the encrypted dump and
# manifest), signed with an Ed25519 SSH key that only the backup job holds (BACKUP_SIGNING_KEY):
# "<stem>.sums.sig". With BACKUP_SIGNER_PUBKEY set, both restore paths verify it before they
# decrypt or parse anything, and refuse a backup whose signature is missing or wrong. A holder of
# the R2 token alone cannot forge it.
BACKUP_SUMS_FORMAT="platform-db-backup-sums-v1"
BACKUP_SIG_NAMESPACE="platform-db-backup"
BACKUP_SIG_PRINCIPAL="db-backup"

sha256_of() {
  [ -f "$1" ] || return 1
  sha256sum <"$1" | cut -d' ' -f1
}

# Write the checksum list of one backup to stdout. Names are relative to the tier prefix
# (<target>/<stamp>.<ext>.age), so the weekly and monthly copies share the list.
#   write_backup_sums <name> <encrypted-dump> <manifest-name> <encrypted-manifest>
write_backup_sums() {
  local dump_sum manifest_sum
  dump_sum="$(sha256_of "$2")" || return 1
  manifest_sum="$(sha256_of "$4")" || return 1
  printf 'format\t%s\nobject\t%s\nsha256\t%s\nmanifest\t%s\nmanifest_sha256\t%s\n' \
    "$BACKUP_SUMS_FORMAT" "$1" "$dump_sum" "$3" "$manifest_sum"
}

# Sign a checksum list with an OpenSSH private key file (mode 0600, no passphrase); writes
# <sums>.sig.
#   sign_backup_sums <key-file> <sums>
sign_backup_sums() {
  rm -f "$2.sig"
  ssh-keygen -q -Y sign -f "$1" -n "$BACKUP_SIG_NAMESPACE" "$2" >/dev/null 2>&1 && [ -s "$2.sig" ]
}

# One field of a checksum list; fails unless the key appears exactly once.
sums_field() {
  awk -F'\t' -v k="$2" '$1 == k { n++; v = $2 } END { if (n != 1) exit 1; print v }' "$1"
}

# Exit 0 only if <sig> is a valid signature over <sums> by <signer-pubkey> (one line,
# "ssh-ed25519 AAAA... [comment]"), the list names exactly <name> and its manifest, and the SHA-256
# of <dump> (and of <manifest>, when given) match it.
#   verify_backup_sums <signer-pubkey> <sums> <sig> <name> <dump> [<manifest>]
verify_backup_sums() {
  local pubkey="$1" sums="$2" sig="$3" name="$4" dump="$5" manifest="${6:-}" allowed rc
  local want_sum got_sum
  local -a key_parts
  read -r -a key_parts <<<"$pubkey"
  if [ "${#key_parts[@]}" -lt 2 ] || [ "${key_parts[0]}" != ssh-ed25519 ] || [[ ! "${key_parts[1]}" =~ ^[A-Za-z0-9+/]+=*$ ]]; then
    echo "BACKUP_SIGNER_PUBKEY is not an ssh-ed25519 public key" >&2
    return 1
  fi
  if [ ! -s "$sums" ] || [ ! -s "$sig" ]; then return 1; fi
  allowed="$(mktemp)" || return 1
  printf '%s namespaces="%s" %s %s\n' "$BACKUP_SIG_PRINCIPAL" "$BACKUP_SIG_NAMESPACE" "${key_parts[0]}" "${key_parts[1]}" >"$allowed"
  ssh-keygen -q -Y verify -f "$allowed" -I "$BACKUP_SIG_PRINCIPAL" -n "$BACKUP_SIG_NAMESPACE" \
    -s "$sig" <"$sums" >/dev/null 2>&1
  rc=$?
  rm -f "$allowed"
  [ "$rc" -eq 0 ] || return 1
  # Exactly the five known lines, so nothing else can ride along in a signed list.
  [ "$(wc -l <"$sums")" -eq 5 ] || return 1
  [ "$(sums_field "$sums" format)" = "$BACKUP_SUMS_FORMAT" ] || return 1
  [ "$(sums_field "$sums" object)" = "$name" ] || return 1
  [ "$(sums_field "$sums" manifest)" = "${name%.age}.manifest.tsv.age" ] || return 1
  want_sum="$(sums_field "$sums" sha256)" || return 1
  got_sum="$(sha256_of "$dump")" || return 1
  if [[ ! "$want_sum" =~ ^[0-9a-f]{64}$ ]] || [ "$got_sum" != "$want_sum" ]; then return 1; fi
  if [ -n "$manifest" ]; then
    want_sum="$(sums_field "$sums" manifest_sha256)" || return 1
    got_sum="$(sha256_of "$manifest")" || return 1
    if [[ ! "$want_sum" =~ ^[0-9a-f]{64}$ ]] || [ "$got_sum" != "$want_sum" ]; then return 1; fi
  fi
}

# Download the signed checksum list of a backup already downloaded to <dump> (and <manifest>)
# and verify it (verify_backup_sums). <object> is the bucket path <tier>/<target>/<file>.age.
#   verify_backup_object <signer-pubkey> <object> <work-dir> <dump> [<manifest>]
verify_backup_object() {
  local pubkey="$1" object="$2" dir="$3" dump="$4" manifest="${5:-}" stem
  if [[ ! "$object" =~ ^[a-z]+/[^/]+/[^/]+\.age$ ]]; then
    echo "object path must be <tier>/<target>/<file>.age" >&2
    return 1
  fi
  stem="${object%.age}"
  rm -f "$dir/backup.sums" "$dir/backup.sums.sig"
  rclone copyto --s3-no-check-bucket "r2:$BACKUP_BUCKET/$stem.sums" "$dir/backup.sums" \
    && rclone copyto --s3-no-check-bucket "r2:$BACKUP_BUCKET/$stem.sums.sig" "$dir/backup.sums.sig" \
    && verify_backup_sums "$pubkey" "$dir/backup.sums" "$dir/backup.sums.sig" "${object#*/}" "$dump" "$manifest"
}
