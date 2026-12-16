#!/bin/sh
# Headless tests: log parser, memory-JSON extraction, config + hot reload,
# signature state, policy, and the session state machine driven by a fake
# displayplacer script that records calls. No display hardware or Parsec
# needed. Exit 0 = all pass.
set -eu
cd "$(dirname "$0")"

mkdir -p .build
chmod +x Tests/fake-displayplacer.sh

SRCS=$(ls Sources/*.swift | grep -v '/AppMain\.swift$')
# shellcheck disable=SC2086
swiftc $SRCS Tests/main.swift Tests/ParserTests.swift Tests/PolicyTests.swift Tests/StateMachineTests.swift \
  -o .build/parsecresync-tests

.build/parsecresync-tests