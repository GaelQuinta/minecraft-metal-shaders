#!/usr/bin/env python3
# Copyright 2026 mcopt-shade contributors. Apache-2.0.
"""Run after :metal:build, with JDK 25 and Metal access. Optional assembled source override."""
import os
from pathlib import Path
import subprocess
import sys

here = Path(__file__).resolve().parent
root = here.parents[2]
out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)
cache = Path(os.environ.get('GRADLE_USER_HOME', str(Path.home()/'.gradle')))/'caches/modules-2/files-2.1'
deps = []
for group in ['org.joml/joml', 'org.lwjgl/lwjgl', 'org.lwjgl/lwjgl-stb', 'net.fabricmc/fabric-loader']:
    deps.extend(str(p) for p in sorted((cache/group).rglob('*.jar')) if 'sources' not in p.name and 'javadoc' not in p.name)
# Gradle may only cache the Java classes. Use the same local LWJGL natives as lightingcheck.
for lw in [os.environ.get('LWJGL_DIR'), Path.home()/'Library/Application Support/PrismLauncher/libraries/org/lwjgl',
           Path.home()/'Library/Application Support/minecraft/libraries/org/lwjgl']:
    if not lw:
        continue
    natives = [p for p in [Path(lw)/'lwjgl-natives-macos-arm64/3.4.3/lwjgl-natives-macos-arm64-3.4.3.jar',
                           Path(lw)/'lwjgl/3.4.3/lwjgl-3.4.3-natives-macos-arm64.jar'] if p.is_file()]
    if natives:
        deps.append(str(natives[0]))
        break
cp = os.pathsep.join([str(root/'metal/build/classes/java/main'), str(root/'metal/src/main/resources')] + deps)
java = Path(os.environ['JAVA_HOME'])/'bin' if 'JAVA_HOME' in os.environ else Path('')
def run(args):
    subprocess.run([str(a) for a in args], check=True)
run([java/'javac', '-cp', cp, '-d', out, here/'EdgeFixtures.java'])
run([java/'java', '--enable-native-access=ALL-UNNAMED', '-Dmcopt.shade=true', '-Dmcopt.shade.clouds.mode=off', '-cp', str(out)+os.pathsep+cp, 'EdgeFixtures', out])
run(['clang', '-fobjc-arc', '-O2', '-framework', 'Foundation', '-framework', 'Metal', here/'check.m', '-o', out/'check'])
sys.exit(subprocess.run([str(out/'check'), str(out)] + sys.argv[2:]).returncode)
