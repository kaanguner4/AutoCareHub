#!/usr/bin/env bash
# Test seed/load.sh against a throwaway PostgreSQL 16 container (own compose project, no published port).
#
#   PYTHON=seed/.venv/bin/python seed/test_load.sh [--as-of YYYY-MM-DD] [--keep]
#
# 1. load the default data into an empty server   2. dump it, then restore the dump over it
# 3. change the read-only login's password by hand, then load the --as-of data over the database
# 4. check rights, passwords, dates and patterns. The container and its volume are removed at the end;
# --keep leaves them running (the last lines say how to use and remove them).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON="${PYTHON:-python3}"
AS_OF=2027-01-01
KEEP=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --as-of) AS_OF="$2"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    *) echo "usage: seed/test_load.sh [--as-of YYYY-MM-DD] [--keep]" >&2; exit 1 ;;
  esac
done

export COMPOSE_PROJECT_NAME=autocare-seedtest COMPOSE_FILE="$ROOT/seed/compose.test.yml"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/autocare-seedtest.XXXXXX")"
random() { openssl rand -hex 16; }
POSTGRES_PASSWORD="$(random)"; export POSTGRES_PASSWORD
BY_HAND="$(random)"
export AUTOCARE_ENV_FILE="$WORK/settings"
SEED_DEMO_PASSWORD="$(random)"; export SEED_DEMO_PASSWORD
APP_PASSWORD="$(random)"
printf 'POSTGRES_PASSWORD=%s\nAUTOCARE_APP_PASSWORD=%s\nSQLBUDDY_RO_PASSWORD=%s\nSEED_DEMO_PASSWORD=%s\n' \
  "$POSTGRES_PASSWORD" "$APP_PASSWORD" "$(random)" "$SEED_DEMO_PASSWORD" > "$AUTOCARE_ENV_FILE"

compose() { docker compose --project-directory "$ROOT" "$@"; }
finish() {
  code=$?
  if [[ $KEEP == 0 ]]; then
    compose down -v >/dev/null 2>&1 || true
    [[ -n "$WORK" && -d "$WORK" ]] && find "$WORK" -depth -delete
  fi
  [[ $code == 0 ]] && echo "PASS" || echo "FAIL (exit $code)"
}
trap finish EXIT

sql() { compose exec -T db psql -X -q -v ON_ERROR_STOP=1 -U postgres -d autocare -At "$@"; }
# As the read-only login over the network address, which asks for the password (localhost does not).
as_ro() { compose exec -T -e PGPASSWORD="$BY_HAND" -e PGOPTIONS="${RO_OPTIONS:-}" db psql -X -q -v ON_ERROR_STOP=1 -h db -U loquein_ro -d autocare "$@"; }
refused() {     # refused "what" "expected message" SQL
  local answer  # without the login's read-only default, so that only the missing right can refuse
  if answer=$(RO_OPTIONS="-c default_transaction_read_only=off" as_ro -c "$3" 2>&1 </dev/null); then echo "NOT refused: $1" >&2; exit 1; fi
  [[ "$answer" == *"$2"* ]] || { echo "unexpected answer for $1: $answer" >&2; exit 1; }
  echo "    refused as it should be: $1"
}
counts() { sql -c "SELECT count(*), sum(total_try), max(issued_at) FROM invoices" </dev/null; }

echo "### generate (default and as of $AS_OF)"
"$PYTHON" "$ROOT/seed/generate.py" --out "$WORK/default" > /dev/null &
first=$!
"$PYTHON" "$ROOT/seed/generate.py" --as-of "$AS_OF" --out "$WORK/as-of" > /dev/null
wait "$first"

echo "### 1. default data into an empty server"
AUTOCARE_SEED_OUT="$WORK/default" "$ROOT/seed/load.sh" --yes | grep '^==> \|rights ok'
before="$(counts)"

echo "### 2. dump, and restore it over the database"
compose exec -T db pg_dump -U postgres -Fc autocare > "$WORK/before.dump"
"$ROOT/seed/load.sh" --yes --restore "$WORK/before.dump" | grep '^==> done\|rights ok\|unchanged'
[[ "$(counts)" == "$before" ]] || { echo "the restored data differs" >&2; exit 1; }
head -c 100000 "$WORK/before.dump" > "$WORK/broken.dump"
if "$ROOT/seed/load.sh" --yes --restore "$WORK/broken.dump" > /dev/null 2>&1; then
  echo "a broken dump was accepted" >&2; exit 1
fi
[[ "$(counts)" == "$before" ]] || { echo "a broken dump changed the database" >&2; exit 1; }
echo "    a broken dump is refused before anything is dropped"

echo "### 3. password changed by hand, then the data as of $AS_OF over it"
printf "ALTER ROLE loquein_ro PASSWORD '%s';\n" "$BY_HAND" | sql
AUTOCARE_SEED_OUT="$WORK/as-of" "$ROOT/seed/load.sh" --yes | grep '^==> done\|rights ok\|unchanged'

echo "### 4. checks"
[[ "$(as_ro -At -c "SELECT count(*) > 0 FROM invoices" </dev/null)" == t ]]
echo "    loquein_ro signs in with the password set by hand"
refused "temporary table" "permission denied to create temporary tables" "CREATE TEMP TABLE t (i int)"
refused "write" "permission denied for table branches" "DELETE FROM branches"
sql -v as_of="$AS_OF" < "$ROOT/db/as_of_checks.sql"
as_ro -v as_of="$AS_OF" < "$ROOT/db/pattern_checks.sql" > "$WORK/patterns.txt"
echo "    pattern queries ran as loquein_ro ($(grep -c '^==' "$WORK/patterns.txt") queries)"
# another name for the read-only login
compose exec -T -e AUTOCARE_APP_PASSWORD="$APP_PASSWORD" -e SQLBUDDY_RO_PASSWORD="$(random)" -e AUTOCARE_RO_ROLE=report_ro db \
  psql -X -q -v ON_ERROR_STOP=1 -U postgres -d autocare < "$ROOT/db/roles.sql"
compose exec -T -e AUTOCARE_RO_ROLE=report_ro db psql -X -q -U postgres -d autocare < "$ROOT/db/check_rights.sql"

if [[ $KEEP == 1 ]]; then
  echo "kept: project $COMPOSE_PROJECT_NAME, files in $WORK"
  echo "remove: docker compose -p $COMPOSE_PROJECT_NAME down -v"
fi
