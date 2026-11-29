#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=${1:-$(mktemp -d "${TMPDIR:-/tmp}/mcopt-framegen.XXXXXX")}
mkdir -p "$out"
clang -fno-objc-arc -O2 -mmacosx-version-min=15.0 -framework AppKit -framework Metal -weak_framework MetalFX \
    -framework QuartzCore -framework CoreVideo "$here/check.m" -o "$out/check"
"$out/check"
