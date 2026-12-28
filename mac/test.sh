#!/bin/zsh
# Tests the parts of PenRelay that need no tablet. Posts no events and opens no sockets.
cd "${0:A:h}" && T=$(mktemp -d) && trap 'rm -rf "$T"' EXIT &&
swiftc PenCore.swift tests/main.swift -o "$T/tests" && "$T/tests"
