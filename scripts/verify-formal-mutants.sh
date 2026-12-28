#!/usr/bin/env bash
# Prove the TLA+ checks can fail. Each `mutants/<Switch>.<Invariant>.cfg` turns
# off one safeguard of the real code; TLC must then report that invariant
# broken. A mutant that passes, or fails some other way, is an error.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
out="$(mktemp -d "${TMPDIR:-/tmp}/kanso-mutants.XXXXXX")"
trap 'rm -rf "$out"' EXIT

check() {
  local cfg="$1" dir name invariant log
  dir="$(dirname "$(dirname "$cfg")")"
  name="$(basename "$cfg" .cfg)"
  invariant="${name#*.}"
  log="$out/$(basename "$dir")-$name.log"
  local spec
  spec="$(echo "$dir"/*.tla)"
  .agents/skills/statechart/scripts/statechart "$spec" --config "$cfg" \
    --view "${spec%.tla}.view.mjs" --out "$out/$(basename "$dir")-$name" >"$log" 2>&1 || true
  if grep -q "^## $invariant breaks" "$log"; then
    echo "caught  $(basename "$dir") $name"
  else
    echo "MISSED  $(basename "$dir") $name"
    cat "$log"
    return 1
  fi
}

# Independent runs, four at a time.
status=0
pids=()
for cfg in .agents/skills/verify-*/mutants/*.cfg; do
  check "$cfg" &
  pids+=("$!")
  if ((${#pids[@]} == 4)); then
    for pid in "${pids[@]}"; do wait "$pid" || status=1; done
    pids=()
  fi
done
for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" || status=1; done
exit "$status"
