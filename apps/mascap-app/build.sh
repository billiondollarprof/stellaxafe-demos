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
# Needs: node 22, git, python3 with Pillow (for the icons).
#
# Never: build from anything but a fresh copy, or put real data in.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
REF="${1:-main}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ===== 1. A fresh copy of the Rhema app =====
git clone -q --depth 1 --branch "$REF" https://github.com/billiondollarprof/Rhema "$WORK/rhema"
COMMIT=$(git -C "$WORK/rhema" rev-parse --short HEAD)
echo "== Rhema $REF at $COMMIT"

# ===== 2. The demo layer and MASCAP's icons =====
node "$HERE/apply-overlay.mjs" "$WORK/rhema"
python3 "$HERE/icons.py" "$ROOT/sites/mascap-web/i/logo-256.webp" "$WORK/rhema/web/brands/mascap"

# ===== 3. Build the app =====
cd "$WORK/rhema"
npm ci --silent
( cd web && NEXT_PUBLIC_SUPABASE_URL=https://demo.invalid NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=demo NEXT_PUBLIC_BRAND=mascap NEXT_PUBLIC_DEMO=1 npm run build )
node scripts/pitch-brand.mjs mascap

# ===== 4. Into the demos site =====
rm -rf "$ROOT/sites/mascap-app"
cp -r web/out "$ROOT/sites/mascap-app"
echo "$COMMIT" > "$ROOT/sites/mascap-app/rhema-commit.txt"
echo "== Built sites/mascap-app from Rhema $COMMIT"
