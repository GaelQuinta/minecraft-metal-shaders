#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
# Run the shipping screen-space bounce on a Metal Mac. "compare" adds CPU truth, alternatives and GPU times.
# "dh" runs just the split-depth comparison with the joint pass and spatial filter.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mcopt-ssgicheck.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
clang -fobjc-arc -O3 -framework Foundation -framework Metal "$HERE/ssgicheck.m" -o "$OUT/ssgicheck"
"$OUT/ssgicheck" "$HERE/../../metal/src/main/resources/mcopt/shade" "$HERE" "$@"
