#!/usr/bin/env bash
# Run every repo TLA+ verification skill strictly.
# Any invariant violation or tooling/spec error exits non-zero.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

strict_skills=(
  "live-insertion-clipboard"
  "audio-chunk-stream"
  "whistle-actor"
  "engine-switch-live"
  "event-tap-lifecycle"
  "ptt-trigger-semantics"
  "live-bridge-drain"
)

for s in "${strict_skills[@]}"; do
  echo "== verify-$s"
  bash ".agents/skills/verify-$s/run.sh"
done
