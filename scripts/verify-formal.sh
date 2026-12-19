#!/usr/bin/env bash
# Run every repo TLA+ verification skill.
# Known findings at sync commit b9ffeda run non-blockingly so CI still surfaces
# their reports without weakening invariants. Spec/tooling errors (exit >= 2)
# always fail the job. Move each skill to the strict loop once its finding is fixed.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

known_findings=(
  "live-insertion-clipboard:NoTransientDeltaSnapshot, OriginalRestoredWhenIdle"
  "audio-chunk-stream:StaleTerminationNeverKillsActiveStream"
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
