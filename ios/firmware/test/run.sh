#!/bin/sh
# Host tests for the editor_key contract. No board, no Arduino core, no serial.
#
#   firmware/test/run.sh
#
# 1. editor_keys_test.cpp — the chord translation, compiled from the exact header
#    the firmware includes, with clang's address and undefined-behaviour
#    sanitizers.
# 2. canonical_keys.mjs — the key *list*, checked against the real
#    kernel/runtime/skydive/commands.mjs decoder and the iOS client.
#
# Exits non-zero on any failure so it can gate a build.
set -eu

cd "$(dirname "$0")"
out="${TMPDIR:-/tmp}/joyride-editor-keys-test"
CXX="${CXX:-clang++}"

"$CXX" -std=c++17 -Wall -Wextra -Werror -O1 \
    -fsanitize=address,undefined -fno-omit-frame-pointer \
    -o "$out" editor_keys_test.cpp
"$out"

if command -v node >/dev/null 2>&1; then
    node canonical_keys.mjs
else
    echo "canonical_keys: skipped (node not on PATH)"
fi
