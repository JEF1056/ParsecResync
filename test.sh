#!/bin/sh
# Headless tests (fake displayplacer, no hardware). Exit 0 = all pass.
set -eu
cd "$(dirname "$0")"

mkdir -p .build
chmod +x Tests/fake-displayplacer.sh

SRCS=$(ls Sources/*.swift | grep -v '/AppMain\.swift$')
# shellcheck disable=SC2086
swiftc $SRCS Tests/main.swift Tests/ParserTests.swift Tests/PolicyTests.swift Tests/StateMachineTests.swift \
  -o .build/parsecresync-tests

.build/parsecresync-tests