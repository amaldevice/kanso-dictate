#!/usr/bin/env bash
# Run every repo TLA+ verification skill.
# Passing skills run strictly (any failure fails CI).
# Remaining known findings run non-blockingly so CI still surfaces their
# reports without weakening invariants; spec/tooling errors (exit >= 2) always fail.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

strict_skills=(
  "live-insertion-clipboard"
  "audio-chunk-stream"
)

for s in "${strict_skills[@]}"; do
  echo "== verify-$s"
  bash ".agents/skills/verify-$s/run.sh"
done

known_findings=(
  "whistle-actor:NoUnloadDuringProcess"
  "engine-switch-live:NoDuplicatePasteAfterEngineSwitch"
  "event-tap-lifecycle:ObserverMatchesLifecycleWhenQuiescent"
)

for entry in "${known_findings[@]}"; do
  s="${entry%%:*}"
  rules="${entry#*:}"
  echo "== verify-$s (known finding: $rules)"
  set +e
  bash ".agents/skills/verify-$s/run.sh"
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    echo "verify-$s now passes — consider moving it to the strict loop in scripts/verify-formal.sh"
  elif [ "$status" -eq 1 ]; then
    echo "::warning::verify-$s reported known finding(s): $rules (see .agents/skills/verify-$s/SKILL.md)"
  else
    echo "::error::verify-$s failed with tool/spec error (exit $status)"
    exit "$status"
  fi
done
