#!/usr/bin/env bash
# Runs the Swift test suite.
#
# With the Command Line Tools alone, the build sometimes does not pass the Swift Testing
# macro plugin to the compiler ("plugin for module 'TestingMacros' not found"): giving its
# folder explicitly makes every run behave the same.
#
# The whole suite, passed on a commit with no uncommitted changes, leaves .build/tested-<commit>:
# scripts/build-app.sh builds only a commit that has it.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# The commit being tested, if the tree is exactly that commit; empty otherwise.
clean_head() { [[ -z "$(git status --porcelain)" ]] && git rev-parse HEAD; }
head="$( (( $# == 0 )) && clean_head || true)"

plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
options=()
[[ -d "$plugins" ]] && options=(-Xswiftc -plugin-path -Xswiftc "$plugins")
swift test ${options[@]+"${options[@]}"} "$@"

# Only if nothing changed while the tests ran.
if [[ -n "$head" && "$(clean_head || true)" == "$head" ]]; then
  mkdir -p .build
  touch ".build/tested-$head"
fi
