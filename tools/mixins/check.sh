#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
#
# Checks every mixin of the metal and fpshud modules against the Minecraft jar the build uses (gradle.properties'
# minecraft_version), without launching the game: target classes, shadows, accessors, invokers, each injector's method and @At
# (with its ordinal), and the handlers' signatures. What it proves and what not: see MixinCheck.java's header.
# The same script runs on main (26.3) and on mc/26.4: it reads the version from gradle.properties.
# With OLD=<version> (a version Loom has set up before) it also lists the injector targets whose bytecode differs between
# the two versions: the ones to read by hand after a port or before carrying a mixin across. On mc/26.4: OLD=26.3. On main:
# OLD=26.4 (the 26.4 jar exists once a build of mc/26.4 has run on this machine).
# Needs a build of both modules (./gradlew :metal:build :fpshud:build). Usage: [OLD=<version>] tools/mixins/check.sh
# (JAVA_HOME = a JDK 25). Exit 0: no errors; 1: errors (listed as ERROR lines); 2: a missing input.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../.."
JAVA_BIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
VERSION="$(sed -n 's/^minecraft_version=//p' "$ROOT/gradle.properties")"
MC_MAVEN="$HOME/.gradle/caches/fabric-loom/minecraftMaven/net/minecraft/minecraft-merged-deobf"
JAR="$MC_MAVEN/$VERSION/minecraft-merged-deobf-$VERSION.jar"
[ -f "$JAR" ] || { echo "no $JAR (run a gradle build first)"; exit 2; }
for m in metal fpshud; do
	[ -d "$ROOT/$m/build/classes/java/main" ] || { echo "no $m/build/classes/java/main (build both modules first)"; exit 2; }
done
ASM=""
for a in asm asm-tree; do
	j="$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.ow2.asm/$a" -name "$a-9*.jar" ! -name '*sources*' | sort -V | tail -1)"
	[ -n "$j" ] || { echo "no org.ow2.asm:$a 9.x in the gradle cache (run a gradle build first)"; exit 2; }
	ASM="$ASM${ASM:+:}$j"
done
OLD_JAR=""
if [ -n "$OLD" ]; then
	OLD_JAR="$MC_MAVEN/$OLD/minecraft-merged-deobf-$OLD.jar"
	[ -f "$OLD_JAR" ] || { echo "no $OLD_JAR (build a $OLD checkout once so Loom sets it up)"; exit 2; }
fi
"${JAVA_BIN}java" -cp "$ASM" "$HERE/MixinCheck.java" \
	"$ROOT/metal/build/classes/java/main:$ROOT/fpshud/build/classes/java/main" \
	"$ROOT/metal/src/main/resources:$ROOT/fpshud/src/main/resources" \
	"$JAR" $OLD_JAR
