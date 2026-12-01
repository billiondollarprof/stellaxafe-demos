#!/usr/bin/env bash
# =============================================================================
# apps/mascap-app/build.sh: builds the MASCAP demo app into sites/mascap-app.
#
# Why: request 262 (Anthony, 2026-11-27). The demo is the real Rhema app,
# built from a clean copy with the demo layer on top (apply-overlay.mjs):
# no Supabase: its database requests go to the StellaXafe Worker, which answers
# them from a Neon database (db/build.sh) holding made up data.
#
# Usage: apps/mascap-app/build.sh [Rhema git ref, default main]
#   Another hospital: DEMO_KEY=obule DEMO_NAME="Obule Hospital" DEMO_SHORT=Obule \
#     DEMO_INITIALS=OH DEMO_ADDRESS="" apps/mascap-app/build.sh
#   (no logo picture: its letters are the mark, drawn by Rhema's brand-icons.cjs)
# Needs: node 22, git, python3 with Pillow (for the icons).
#
# Never: build from anything but a fresh copy, or put real data in.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
REF="${1:-main}"
KEY="${DEMO_KEY:-mascap}"
export DEMO_KEY="$KEY"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ===== 1. A fresh copy of the Rhema app =====
git clone -q --depth 1 --branch "$REF" https://github.com/billiondollarprof/Rhema "$WORK/rhema"
COMMIT=$(git -C "$WORK/rhema" rev-parse --short HEAD)
echo "== Rhema $REF at $COMMIT"

# ===== 2. The demo layer and MASCAP's icons =====
node "$HERE/apply-overlay.mjs" "$WORK/rhema"
if [ "$KEY" = mascap ]; then
  python3 "$HERE/icons.py" "$ROOT/sites/mascap-web/i/logo-256.webp" "$WORK/rhema/web/brands/mascap"
else
  # A new hospital: its letters in a ring, then its name in the manifest.
  ( cd "$WORK/rhema" && npm ci --silent && node scripts/brand-icons.cjs "$KEY" "$DEMO_INITIALS" )
  cp -n "$WORK/rhema/web/brands/mascap/manifest.webmanifest" "$WORK/rhema/web/brands/$KEY/"
  python3 "$HERE/icons.py" - "$WORK/rhema/web/brands/$KEY"
fi

# ===== 3. Build the app =====
cd "$WORK/rhema"
npm ci --silent
( cd web && NEXT_PUBLIC_SUPABASE_URL=https://demo.invalid NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=demo NEXT_PUBLIC_BRAND=$KEY NEXT_PUBLIC_DEMO=1 npm run build )
node scripts/pitch-brand.mjs "$KEY"

# ===== 4. Into the demos site =====
rm -rf "$ROOT/sites/$KEY-app"
cp -r web/out "$ROOT/sites/$KEY-app"
echo "$COMMIT" > "$ROOT/sites/$KEY-app/rhema-commit.txt"
echo "== Built sites/$KEY-app from Rhema $COMMIT"
