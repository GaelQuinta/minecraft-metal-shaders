#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
# On a Metal Mac, run the CORTAO pass at its three quality tiers on synthetic opaque depth. No game or assets.
# "compare" adds CPU ray references and isolated GPU timings. "compare sweep" also
# varies ray/sample counts and compares the lookup, analytic and spatial filter paths.
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mcopt-aocheck.XXXXXX")"
trap 'rm -rf "$OUT"' EXIT
clang -fobjc-arc -O3 -framework Foundation -framework Metal "$HERE/aocheck.m" -o "$OUT/aocheck"
"$OUT/aocheck" "$HERE/../../metal/src/main/resources/mcopt/shade" "$@"
