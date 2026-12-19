#!/usr/bin/env bash
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
repo="$(git rev-parse --show-toplevel)"
out="$(mktemp -d "${TMPDIR:-/tmp}/kanso-fv.XXXXXX")"
trap 'rm -rf "$out"' EXIT
"$repo/.agents/skills/statechart/scripts/statechart" \
  "$dir/LiveInsertionClipboard.tla" \
  --config "$dir/LiveInsertionClipboard.cfg" \
  --view "$dir/LiveInsertionClipboard.view.mjs" \
  --out "$out"
