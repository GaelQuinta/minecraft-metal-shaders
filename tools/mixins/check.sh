#!/bin/sh
# Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
#
# Checks every mixin of the metal and fpshud modules against the Minecraft jar the build uses (gradle.properties'
# minecraft_version), without launching the game: target classes, shadows, accessors, invokers, each injector's method and @At
# (with its ordinal), and the handlers' signatures. What it proves and what not: see MixinCheck.java's header.
# With OLD=<version> (a version Loom has set up before, e.g. OLD=26.3) it also lists the injector targets whose bytecode changed
# since that version: the ones to read by hand after a port.
# Needs a build of both modules (./gradlew :metal:build :fpshud:build). Usage: [OLD=26.3] tools/mixins/check.sh   (JAVA_HOME = a JDK 25)
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/../.."
JAVA_BIN="${JAVA_HOME:+$JAVA_HOME/bin/}"
VERSION="$(sed -n 's/^minecraft_version=//p' "$ROOT/gradle.properties")"
MC_MAVEN="$HOME/.gradle/caches/fabric-loom/minecraftMaven/net/minecraft/minecraft-merged-deobf"
JAR="$MC_MAVEN/$VERSION/minecraft-merged-deobf-$VERSION.jar"
[ -f "$JAR" ] || { echo "no $JAR (run a gradle build first)"; exit 2; }
ASM=""
for a in asm asm-tree; do
	j="$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.ow2.asm/$a" -name "$a-9*.jar" ! -name '*sources*' | sort -V | tail -1)"
	ASM="$ASM${ASM:+:}$j"
done
OLD_JAR=""
if [ -n "$OLD" ]; then
	OLD_JAR="$MC_MAVEN/$OLD/minecraft-merged-deobf-$OLD.jar"
	[ -f "$OLD_JAR" ] || { echo "no $OLD_JAR"; exit 2; }
fi
"${JAVA_BIN}java" -cp "$ASM" "$HERE/MixinCheck.java" \
	"$ROOT/metal/build/classes/java/main:$ROOT/fpshud/build/classes/java/main" \
	"$ROOT/metal/src/main/resources:$ROOT/fpshud/src/main/resources" \
	"$JAR" $OLD_JAR
