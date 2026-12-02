#!/usr/bin/env bash
# =============================================================================
# apps/mascap-app/sync-migrations.sh: copies every Rhema migration the demos do
# not have yet into db/migrations.
#
# Why: Anthony, 2026-12-02: "the demos follow the app". Every demo database is
# built from Rhema's migrations plus the demo shim and seeds, so a new Rhema
# migration has to be here before the demo databases are rebuilt.
#
# Usage: apps/mascap-app/sync-migrations.sh <path to a copy of the Rhema repo>
#
# It only ADDS files. A migration the demos already have is never changed.
# Never: edit a migration here by hand; fix it in the Rhema app.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RHEMA="${1:?Give the path to a copy of the Rhema repo}"
SOURCE="$RHEMA/supabase/migrations"
[ -d "$SOURCE" ] || { echo "No migrations folder at $SOURCE"; exit 2; }
added=0
for file in "$SOURCE"/*.sql; do
  name="$(basename "$file")"
  if [ ! -f "$HERE/db/migrations/$name" ]; then
    cp "$file" "$HERE/db/migrations/$name"
    echo "Added $name"
    added=$((added + 1))
  fi
done
echo "== $added migration(s) added"
