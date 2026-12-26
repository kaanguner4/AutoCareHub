#!/usr/bin/env bash
# Load the synthetic AutoCare Türkiye data into the `db` compose service.
#
#   seed/load.sh --yes                    # load seed/out (run seed/generate.py first)
#   seed/load.sh --yes --restore FILE     # put back a dump made with: pg_dump -Fc autocare
#
# Drops and recreates ONLY the database `autocare` (other databases, the logins and the data volume stay),
# applies db/schema.sql, loads seed/out/*.copy.gz in one transaction (or restores the dump), gives both logins
# their rights back (db/roles.sql), runs VACUUM (ANALYZE) and proves the rights (db/check_rights.sql).
#
# Settings come from .env and are never printed. Besides the passwords:
#   AUTOCARE_RO_ROLE           name of Loquein's read-only login (default: loquein_ro)
#   AUTOCARE_RO_SET_PASSWORD   1 = also set the password of an EXISTING read-only login to
#                              SQLBUDDY_RO_PASSWORD (default 0: an existing login keeps its password)
# For tests, from the environment only: AUTOCARE_ENV_FILE (instead of .env), AUTOCARE_SEED_OUT (instead of
# seed/out), and docker compose's own COMPOSE_FILE and COMPOSE_PROJECT_NAME.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${AUTOCARE_ENV_FILE:-$ROOT/.env}"
OUT="${AUTOCARE_SEED_OUT:-$ROOT/seed/out}"
DB=autocare

usage() { echo "usage: seed/load.sh --yes [--restore FILE]" >&2; exit 1; }
fail() { echo "$1" >&2; exit 1; }

if [[ "${1:-}" != "--yes" ]]; then
  echo "This drops and recreates the database '$DB' in the compose service 'db'." >&2
  echo "Run again with --yes to continue." >&2
  exit 1
fi
shift
DUMP=""
if [[ $# -gt 0 ]]; then
  [[ $# -eq 2 && "$1" == "--restore" ]] || usage
  [[ -s "$2" ]] || fail "no dump at $2"
  DUMP="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
fi

# --- read the settings without executing them (KEY=VALUE lines only)
[[ -f "$ENV_FILE" ]] || fail "missing $ENV_FILE (copy .env.example)"
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  if [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
    value="${BASH_REMATCH[2]}"
    value="${value%\"}"; value="${value#\"}"; value="${value%\'}"; value="${value#\'}"
    export "${BASH_REMATCH[1]}=$value"
  fi
done < "$ENV_FILE"
for var in POSTGRES_PASSWORD AUTOCARE_APP_PASSWORD; do
  [[ -n "${!var:-}" ]] || fail "$var is empty in $ENV_FILE"
done
export AUTOCARE_RO_ROLE="${AUTOCARE_RO_ROLE:-loquein_ro}"
export AUTOCARE_RO_SET_PASSWORD="${AUTOCARE_RO_SET_PASSWORD:-0}"
[[ "$AUTOCARE_RO_ROLE" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] || fail "AUTOCARE_RO_ROLE is not a usable role name"
[[ "$AUTOCARE_RO_SET_PASSWORD" =~ ^[01]$ ]] || fail "AUTOCARE_RO_SET_PASSWORD must be 0 or 1"

cd "$ROOT"
compose() { docker compose --project-directory "$ROOT" "$@"; }
psql_db() { compose exec -T db psql -X -q -v ON_ERROR_STOP=1 -U postgres "$@"; }

started=$(date +%s)
echo "==> starting db"
docker network inspect autocare_shared >/dev/null 2>&1 || docker network create autocare_shared >/dev/null
compose up -d --wait db >/dev/null

# --- everything that can be checked is checked before the old database goes
if [[ -n "$DUMP" ]]; then
  echo "==> checking the dump"
  compose exec -T db pg_restore -f /dev/null < "$DUMP" || fail "the dump cannot be read; nothing was changed"
else
  [[ -f "$OUT/manifest.tsv" ]] || fail "missing $OUT/manifest.tsv; run seed/generate.py first"
  while IFS=$'\t' read -r _ _ file _; do
    gzip -t "$OUT/$file" || fail "$OUT/$file is damaged; nothing was changed"
  done < "$OUT/manifest.tsv"
fi
ro_exists=$(psql_db -d postgres -At -c "SELECT count(*) FROM pg_roles WHERE rolname = '$AUTOCARE_RO_ROLE'" </dev/null)
if [[ "$ro_exists" == 0 || "$AUTOCARE_RO_SET_PASSWORD" == 1 ]]; then
  [[ -n "${SQLBUDDY_RO_PASSWORD:-}" ]] || fail "SQLBUDDY_RO_PASSWORD is needed for the login $AUTOCARE_RO_ROLE; nothing was changed"
fi

echo "==> recreating database $DB"
psql_db -d postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE);" </dev/null
if [[ -n "$DUMP" ]]; then
  echo "==> restoring the dump"
  compose exec -T db pg_restore -U postgres -d postgres --create --exit-on-error < "$DUMP"
else
  psql_db -d postgres <<SQL
CREATE DATABASE $DB TEMPLATE template0 ENCODING 'UTF8' LOCALE_PROVIDER icu ICU_LOCALE 'tr-TR' LOCALE 'C.UTF-8';
REVOKE ALL ON DATABASE $DB FROM PUBLIC;
SQL

  echo "==> schema"
  psql_db -d "$DB" < "$ROOT/db/schema.sql"

  echo "==> data (one transaction)"
  {
    echo "SET client_min_messages = warning;"
    while IFS=$'\t' read -r table columns file rows; do
      echo "\\echo   $table ($rows rows)"
      echo "COPY public.$table ($columns) FROM STDIN;"
      gunzip -c "$OUT/$file"
      echo '\.'
    done < "$OUT/manifest.tsv"
    # identity columns continue after the loaded ids
    cat <<'SQL'
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT table_name, column_name FROM information_schema.columns
           WHERE table_schema = 'public' AND is_identity = 'YES' LOOP
    EXECUTE format('SELECT setval(pg_get_serial_sequence(%L, %L), coalesce(max(%I), 0) + 1, false) FROM public.%I',
                   'public.' || r.table_name, r.column_name, r.column_name, r.table_name);
  END LOOP;
END $$;
SQL
  } | psql_db -d "$DB" --single-transaction
fi

echo "==> roles"
role_env=(-e AUTOCARE_APP_PASSWORD -e AUTOCARE_RO_ROLE -e AUTOCARE_RO_SET_PASSWORD)
[[ -n "${SQLBUDDY_RO_PASSWORD:-}" ]] && role_env+=(-e SQLBUDDY_RO_PASSWORD)
compose exec -T "${role_env[@]}" db psql -X -q -v ON_ERROR_STOP=1 -U postgres -d "$DB" < "$ROOT/db/roles.sql"
if [[ "$ro_exists" == 1 && "$AUTOCARE_RO_SET_PASSWORD" == 0 ]]; then
  echo "    $AUTOCARE_RO_ROLE existed: rights given back, password unchanged"
fi

echo "==> vacuum analyze"
psql_db -d "$DB" -c "VACUUM (ANALYZE);" </dev/null

echo "==> checking the rights"
compose exec -T -e AUTOCARE_RO_ROLE db psql -X -q -v ON_ERROR_STOP=1 -U postgres -d "$DB" < "$ROOT/db/check_rights.sql"

elapsed=$(( $(date +%s) - started ))
size=$(psql_db -d "$DB" -At -c "SELECT pg_size_pretty(pg_database_size('$DB'))" </dev/null)
if [[ -n "$DUMP" ]]; then
  what="restored from $(basename "$DUMP")"
elif [[ -f "$OUT/as_of" ]]; then
  what="data as of $(< "$OUT/as_of")"
else
  what="data up to 2026-11-15"
fi
echo "==> done in ${elapsed}s, $what, database size $size"
cat <<EOF

Next, by hand:
  1. Web app:   curl -fsS http://127.0.0.1:3000/health   -> {"status":"ok"}
  2. Loquein, rescan: Connection page > Schema scan > Rescan, wait for "Succeeded". The scan signs in as
     $AUTOCARE_RO_ROLE and reads every table, and questions use the last good scan.
  3. Loquein, connection check: Connection page > Change connection > type the password of
     $AUTOCARE_RO_ROLE > Check. All checks must pass; leave without saving (nothing changed).
  4. Loquein, ask one question whose answer you know (README, "After a load").
EOF
