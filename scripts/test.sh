#!/usr/bin/env bash
# Runs the Swift test suite.
#
# With the Command Line Tools alone, the build sometimes does not pass the Swift Testing
# macro plugin to the compiler ("plugin for module 'TestingMacros' not found"): giving its
# folder explicitly makes every run behave the same.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
if [ -d "$plugins" ]; then
  exec swift test -Xswiftc -plugin-path -Xswiftc "$plugins" "$@"
fi
exec swift test "$@"
