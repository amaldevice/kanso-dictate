#!/usr/bin/env bash
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
repo="$(git rev-parse --show-toplevel)"
out="$(mktemp -d "${TMPDIR:-/tmp}/kanso-fv.XXXXXX")"
trap 'rm -rf "$out"' EXIT
"$repo/.agents/skills/statechart/scripts/statechart" \
  "$dir/AudioChunkStream.tla" \
  --config "$dir/AudioChunkStream.cfg" \
  --view "$dir/AudioChunkStream.view.mjs" \
  --out "$out"
