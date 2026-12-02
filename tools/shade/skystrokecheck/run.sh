#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
# Assembles the prelude + fantasy.metal (exactly as the runtime does) and runs the painted sky's stroke model on the GPU.
# Needs a built metal module (./gradlew :metal:build) and JAVA_HOME = a JDK 25.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
METAL="$HERE/../../../metal"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mcopt-skystroke.XXXXXX")"
JAVA_BIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
CP="$METAL/build/classes/java/main:$METAL/src/main/resources:$(find ~/.gradle/caches -name 'jspecify-*.jar' | grep -v sources | head -1)"
cat > "$OUT/Dump.java" <<'EOF'
import java.nio.file.*;
import mcopt.metal.shade.ShadeMsl;
public class Dump {
	public static void main(String[] a) throws Exception {
		Path out = Path.of(a[0]);
		Files.createDirectories(out);
		Files.writeString(out.resolve("fantasy.metal"), ShadeMsl.prelude() + ShadeMsl.resource("fantasy.metal"));
	}
}
EOF
"${JAVA_BIN}javac" -d "$OUT/classes" -cp "$CP" "$OUT/Dump.java"
"${JAVA_BIN}java" -cp "$OUT/classes:$CP" Dump "$OUT"
clang -fobjc-arc -O1 -framework Foundation -framework Metal "$HERE/skystrokecheck.m" -o "$OUT/skystrokecheck"
"$OUT/skystrokecheck" "$OUT/fantasy.metal"
echo "Evidence: $OUT"
