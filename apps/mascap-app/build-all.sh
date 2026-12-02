#!/usr/bin/env bash
# =============================================================================
# apps/mascap-app/build-all.sh: rebuilds every demo app in hospitals.txt from
# the latest Rhema main (one build.sh run each).
#
# Why: Anthony, 2026-12-02: "the demos follow the app". Skill sync-demos in the
# Rhema repository says when to run it.
#
# Usage: apps/mascap-app/build-all.sh [Rhema git ref, default main]
# Never: put a secret in hospitals.txt; it is public.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REF="${1:-main}"
while IFS='|' read -r key name short initials address; do
  case "$key" in ''|\#*) continue ;; esac
  echo "=== Building $key ==="
  DEMO_KEY="$key" DEMO_NAME="$name" DEMO_SHORT="$short" DEMO_INITIALS="$initials" DEMO_ADDRESS="$address" \
    "$HERE/build.sh" "$REF"
done < "$HERE/hospitals.txt"
