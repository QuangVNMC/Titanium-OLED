#!/usr/bin/env bash
#
# Rebuild the prebuilt patch classes and extension DEX for the local Morphe
# patches (Titanium AMOLED text contrast fix + Titanium Save As fix). Normal
# users do NOT need to run this: prebuilt files are committed and
# merge-into-mpp.py is enough. Run this only if you edit the Kotlin patch
# sources under src/patch/ or the extension helper under src/ext/.
#
# Requirements: JDK 17+, curl, unzip, Android build-tools (d8), android.jar.
# Env overrides:
#   ANDROID_JAR=/path/to/android.jar
#   MORPHE_JAR=/path/to/morphe-desktop-2.8.0-all.jar
#   BUILD_CACHE=/path/to/cache (default: ./.build-cache)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
CACHE="${BUILD_CACHE:-$ROOT/.build-cache}"
TJARS="$CACHE/jars"
mkdir -p "$TJARS"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

fetch() {
    local url=$1 dest=$2
    if [[ ! -s "$dest" ]]; then
        log "Downloading $(basename "$dest")"
        curl -fLsS --retry 3 -o "$dest.part" "$url"
        mv "$dest.part" "$dest"
    fi
}

find_android_jar() {
    if [[ -n "${ANDROID_JAR:-}" ]]; then
        [[ -f "$ANDROID_JAR" ]] || die "ANDROID_JAR not found: $ANDROID_JAR"
        printf '%s\n' "$ANDROID_JAR"
        return 0
    fi
    local sdk jar
    for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" /opt/android-sdk /usr/local/lib/android/sdk "$HOME/Android/Sdk"; do
        [[ -n "$sdk" && -d "$sdk/platforms" ]] || continue
        jar="$(find "$sdk/platforms" -maxdepth 2 -name android.jar 2>/dev/null | sort -V | tail -n 1)"
        if [[ -n "$jar" ]]; then
            printf '%s\n' "$jar"
            return 0
        fi
    done
    return 1
}

find_d8() {
    if command -v d8 >/dev/null 2>&1; then
        command -v d8
        return 0
    fi
    local sdk
    for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" /opt/android-sdk /usr/local/lib/android/sdk "$HOME/Android/Sdk"; do
        [[ -n "$sdk" && -d "$sdk/build-tools" ]] || continue
        local d
        d="$(find "$sdk/build-tools" -maxdepth 2 -type f -name d8 2>/dev/null | sort -V | tail -n 1)"
        if [[ -n "$d" && -x "$d" ]]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

M2=https://repo1.maven.org/maven2
fetch "$M2/org/jetbrains/kotlin/kotlin-compiler-embeddable/2.4.21/kotlin-compiler-embeddable-2.4.21.jar" "$TJARS/kotlin-compiler-embeddable-2.4.21.jar"
fetch "$M2/org/jetbrains/kotlin/kotlin-stdlib/2.4.21/kotlin-stdlib-2.4.21.jar" "$TJARS/kotlin-stdlib-2.4.21.jar"
fetch "$M2/org/jetbrains/kotlin/kotlin-reflect/2.4.21/kotlin-reflect-2.4.21.jar" "$TJARS/kotlin-reflect-2.4.21.jar"
fetch "$M2/org/jetbrains/kotlin/kotlin-script-runtime/2.4.21/kotlin-script-runtime-2.4.21.jar" "$TJARS/kotlin-script-runtime-2.4.21.jar"
fetch "$M2/org/jetbrains/kotlinx/kotlinx-coroutines-core-jvm/1.11.0/kotlinx-coroutines-core-jvm-1.11.0.jar" "$TJARS/kotlinx-coroutines-core-jvm-1.11.0.jar"
fetch "$M2/org/jetbrains/intellij/deps/trove4j/1.0.20200330/trove4j-1.0.20200330.jar" "$TJARS/trove4j-1.0.20200330.jar"
fetch "$M2/org/jetbrains/annotations/13.0/annotations-13.0.jar" "$TJARS/annotations-13.0.jar"
fetch "https://github.com/MorpheApp/morphe-desktop/releases/download/v2.8.0/morphe-desktop-2.8.0-all.jar" "$TJARS/morphe-desktop-2.8.0-all.jar"

ANDROID_JAR_RESOLVED="$(find_android_jar || true)"
[[ -n "$ANDROID_JAR_RESOLVED" ]] || die "android.jar not found; set ANDROID_JAR"
D8_BIN="${D8:-$(find_d8 || true)}"
[[ -n "$D8_BIN" ]] || die "d8 not found; install Android build-tools"
JAVA_BIN="${JAVA_BIN:-$(command -v java)}"
JAVAC_BIN="${JAVAC_BIN:-$(command -v javac)}"
[[ -n "$JAVA_BIN" && -n "$JAVAC_BIN" ]] || die "JDK not found"
MORPHE_JAR_RESOLVED="${MORPHE_JAR:-$TJARS/morphe-desktop-2.8.0-all.jar}"

TMP="$ROOT/.build-tmp"
rm -rf "$TMP"
mkdir -p "$TMP/extclasses" "$TMP/extdex" "$TMP/patchclasses"

log "Compiling extension helpers"
mapfile -t EXT_SOURCES < <(find "$ROOT/src/ext" -name '*.java' -type f | sort)
[[ ${#EXT_SOURCES[@]} -gt 0 ]] || die "No Java extension sources found under $ROOT/src/ext"
"$JAVAC_BIN" -source 8 -target 8 -Xlint:-options -encoding UTF-8 \
    -bootclasspath "$ANDROID_JAR_RESOLVED" \
    -d "$TMP/extclasses" \
    "${EXT_SOURCES[@]}"

log "Dexing extension helper"
mapfile -t EXT_CLASSES < <(find "$TMP/extclasses" -name '*.class')
"$D8_BIN" --release --lib "$ANDROID_JAR_RESOLVED" --min-api 29 \
    --output "$TMP/extdex" "${EXT_CLASSES[@]}"

log "Compiling Morphe patch (Kotlin)"
KOTLIN_CP="$TJARS/kotlin-compiler-embeddable-2.4.21.jar:$TJARS/kotlin-stdlib-2.4.21.jar:$TJARS/kotlin-reflect-2.4.21.jar:$TJARS/kotlin-script-runtime-2.4.21.jar:$TJARS/kotlinx-coroutines-core-jvm-1.11.0.jar:$TJARS/trove4j-1.0.20200330.jar:$TJARS/annotations-13.0.jar"
mapfile -t PATCH_SOURCES < <(find "$ROOT/src/patch" -name '*.kt' -type f | sort)
[[ ${#PATCH_SOURCES[@]} -gt 0 ]] || die "No Kotlin patch sources found under $ROOT/src/patch"
"$JAVA_BIN" -cp "$KOTLIN_CP" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -no-stdlib -no-reflect -jvm-target 11 \
    -classpath "$TJARS/kotlin-stdlib-2.4.21.jar:$MORPHE_JAR_RESOLVED" \
    -d "$TMP/patchclasses" \
    "${PATCH_SOURCES[@]}"

PREBUILT="$ROOT/prebuilt"
rm -rf "$PREBUILT/app" "$PREBUILT/extensions"
mkdir -p "$PREBUILT/app/morphe/patches/helium" "$PREBUILT/extensions"
cp "$TMP"/patchclasses/app/morphe/patches/helium/*.class "$PREBUILT/app/morphe/patches/helium/"
cp "$TMP/extdex/classes.dex" "$PREBUILT/extensions/saveasfix.mpe"

log "Updated prebuilt artifacts in $PREBUILT"
find "$PREBUILT" -type f -printf '  %s %p\n' | sort -k2
