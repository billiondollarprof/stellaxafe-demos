#!/usr/bin/env bash
# =============================================================================
# apps/mascap-app/db/build.sh: builds (or rebuilds) one hospital demo database
# on Neon, or on any PostgreSQL.
#
# Why: request 262 and 266 (Anthony, 2026-11-28/29). The demo app runs on the
# StellaXafe Cloudflare Worker with a Neon database behind it (no Supabase).
# This script drops the demo's database, creates it again, loads the stand-in
# for Supabase's sign in tables and roles (shim.sql), then every Rhema
# migration, then the made up data (../seed). Run nightly by
# .github/workflows/neon-build.yml so "today" is always today.
#
# Usage: db/build.sh <direct admin connection url> <database name> [number prefix, default MCP]
#   "direct" = the Neon address WITHOUT -pooler (the pooled address cannot
#   keep one session, which the made up data needs).
#
# Never: run against a database that holds anything real. It drops <database
# name> first.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ADMIN_URL="${1:?Give the direct connection url}"
DB="${2:?Give the database name}"
# The made up patients' number prefix: MCP for MASCAP, OBH for Obule.
PREFIX="${3:-MCP}"
[[ "$PREFIX" =~ ^[A-Z]{2,4}$ ]] || { echo "Prefix: 2 to 4 capital letters"; exit 2; }
[[ "$DB" =~ ^[a-z][a-z0-9_]*$ ]] || { echo "Database name: lower case letters, numbers and _"; exit 2; }

# The same address, pointing at the demo's own database.
DB_URL="$(python3 - "$ADMIN_URL" "$DB" <<'PY'
import sys
from urllib.parse import urlsplit, urlunsplit
parts = urlsplit(sys.argv[1])
print(urlunsplit((parts.scheme, parts.netloc, '/' + sys.argv[2], parts.query, '')))
PY
)"

run() { psql "$1" -v ON_ERROR_STOP=1 -q -o /dev/null -f "$2"; }

echo "== Dropping and creating $DB"
psql "$ADMIN_URL" -v ON_ERROR_STOP=1 -q -c "drop database if exists \"$DB\" with (force)" -c "create database \"$DB\""

echo "== Stand-in for Supabase's roles and sign in tables"
run "$DB_URL" "$HERE/shim.sql"
# The connecting person may act as the three roles the app's rules use.
psql "$DB_URL" -v ON_ERROR_STOP=1 -q -c "grant anon, authenticated, service_role to current_user"

echo "== Migrations"
# Each migration as Rhema wrote it, except the setting for Supabase's web
# gateway (the role authenticator, Rhema request 328). The demo has no such
# gateway, its own Worker answers instead, and Neon refuses the setting
# (2026-12-16). Everything else in the file runs unchanged.
for file in "$HERE"/migrations/*.sql; do
  sed '/^alter role authenticator set /d' "$file" | psql "$DB_URL" -v ON_ERROR_STOP=1 -q -o /dev/null -f -
done

echo "== Made up data"
for file in "$HERE"/../seed/*.sql; do
  # The numbers file names the prefix; every other file loads as it is.
  if [ "$(basename "$file")" = 05-mascap-numbers.sql ]; then
    sed "s/MCP-/$PREFIX-/" "$file" > "$HERE/.numbers.tmp.sql"
    run "$DB_URL" "$HERE/.numbers.tmp.sql"
    rm -f "$HERE/.numbers.tmp.sql"
  else
    run "$DB_URL" "$file"
  fi
done

psql "$DB_URL" -v ON_ERROR_STOP=1 -At -c "select 'patients: ' || count(*) from public.patients" -c "select 'staff: ' || count(*) from public.staff"
echo "== Done: $DB"
