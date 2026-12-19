#!/bin/sh
# Compiles the session log and LRC parser with their self-checks and runs them.
set -e
cd "$(dirname "$0")/.."
out="${TMPDIR:-/tmp}/sessionlog_check"
swiftc -swift-version 5 sessionlog.swift lrc.swift learning.swift sitting.swift tests/lrc_check.swift tests/learning_check.swift tests/sitting_check.swift tests/main.swift -o "$out"
"$out"
