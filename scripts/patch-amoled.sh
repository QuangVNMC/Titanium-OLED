#!/usr/bin/env bash
#
# Patch a Titanium Browser for Android APK with the single bundled Morphe
# patch "Titanium AMOLED theme" (upstream AMOLED rewrite + local night text
# contrast/Material You text fix + disable Related to recent search activity
# / Trending Searches + Save As fix, merged from morphe-saveas-patch/ into the
# upstream .mpp at run time), using the headless Morphe Desktop CLI, then align
# and sign the result.
#
# Works locally and in GitHub Actions. See --help for options.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PATCH_NAME="Titanium AMOLED theme"
TITANIUM_PACKAGE="io.github.jqssun.helium"
TITANIUM_REPO="${TITANIUM_REPO:-jqssun/android-titanium-browser}"
PATCHES_REPO="${PATCHES_REPO:-dh6k/morphe-patches}"
MORPHE_DESKTOP_REPO="${MORPHE_DESKTOP_REPO:-MorpheApp/morphe-desktop}"

# Inputs (CLI flags override these environment defaults).
VARIANT="${VARIANT:-arm64-v8a}"
TITANIUM_TAG="${TITANIUM_TAG:-}"
APK_PATH="${APK_PATH:-}"
PATCHES_RELEASE="${PATCHES_RELEASE:-}"
MORPHE_DESKTOP_VERSION="${MORPHE_DESKTOP_VERSION:-}"
AMOLED_BACKGROUND="${AMOLED_BACKGROUND:-#000000}"
AMOLED_SETTINGS_BACKGROUND="${AMOLED_SETTINGS_BACKGROUND:-#000000}"
AMOLED_SURFACE="${AMOLED_SURFACE:-#1A1A1A}"
AMOLED_TEXT="${AMOLED_TEXT:-#e3e3e3}"
AMOLED_ACCENT="${AMOLED_ACCENT:-#8ab4f8}"
AMOLED_PIN_MATERIAL_YOU="${AMOLED_PIN_MATERIAL_YOU:-true}"

WORK_DIR="${WORK_DIR:-$PWD/.amoled-work}"
DIST_DIR="${DIST_DIR:-$PWD/dist}"
OUTPUT_APK="${OUTPUT_APK:-}"
METADATA_FILE="${METADATA_FILE:-}"
KEYSTORE_PATH="${KEYSTORE_PATH:-}"
KEY_ALIAS="${KEY_ALIAS:-titanium-amoled}"
JAVA_BIN="${JAVA_BIN:-}"
APKSIGNER="${APKSIGNER:-}"
ZIPALIGN="${ZIPALIGN:-}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

usage() {
  cat <<'EOF'
Usage: patch-amoled.sh [options]

Downloads (or uses) a Titanium Browser for Android release APK, applies the
single bundled Morphe patch "Titanium AMOLED theme" (AMOLED theme, text
contrast/Material You fix, Related/Trending search suppression and Save As fix)
with the headless Morphe Desktop CLI, then aligns and signs the APK.

The bundled patch classes and extension DEX under morphe-saveas-patch/prebuilt
replace the upstream AMOLED patch in the downloaded patches-*.mpp at run time;
the workflow never applies the stock upstream AMOLED patch on its own.

Options:
  --apk PATH                Use a local Titanium APK instead of downloading one
  --tag TAG                 Titanium release tag (default: latest release)
  --variant NAME            arm64-v8a | armeabi-v7a | foss (default: arm64-v8a)
  --out PATH                Final APK path (default: <dist>/<version>-<variant>-amoled.apk)
  --dist DIR                Output directory (default: ./dist)
  --work DIR                Download/cache/work directory (default: ./.amoled-work)
  --metadata FILE           Write KEY=VALUE build metadata to FILE
  --patches-release TAG     dh6k/morphe-patches release tag (default: latest)
  --morphe-version VER      Morphe Desktop version, e.g. 2.8.0 (default: latest)
  --keystore FILE           Sign output with this JKS/PKCS12 keystore
  --key-alias ALIAS         Signing key alias (default: titanium-amoled)
  --background HEX          AMOLED background color (default: #000000)
  --settings HEX            Settings background color (default: #000000)
  --surface HEX             Surface / button color (default: #1A1A1A)
  --text HEX                Text color (default: #e3e3e3)
  --accent HEX              Accent color (default: #8ab4f8)
  --no-pin-material-you     Leave Material You role files untouched
  -h, --help                Show this help

Environment:
  GH_TOKEN                  Optional GitHub token (avoids API rate limits)
  KEYSTORE_PASSWORD         Keystore password (required when --keystore is used)
  KEY_PASSWORD              Key password (defaults to KEYSTORE_PASSWORD)
  JAVA_BIN                  Java 21+ binary (default: $JAVA_HOME/bin/java or `java`)
  APKSIGNER / ZIPALIGN      Paths to Android build-tools binaries
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apk) APK_PATH="${2:?--apk needs a value}"; shift 2 ;;
    --tag) TITANIUM_TAG="${2:?--tag needs a value}"; shift 2 ;;
    --variant) VARIANT="${2:?--variant needs a value}"; shift 2 ;;
    --out) OUTPUT_APK="${2:?--out needs a value}"; shift 2 ;;
    --dist) DIST_DIR="${2:?--dist needs a value}"; shift 2 ;;
    --work) WORK_DIR="${2:?--work needs a value}"; shift 2 ;;
    --metadata) METADATA_FILE="${2:?--metadata needs a value}"; shift 2 ;;
    --patches-release) PATCHES_RELEASE="${2:?--patches-release needs a value}"; shift 2 ;;
    --morphe-version) MORPHE_DESKTOP_VERSION="${2:?--morphe-version needs a value}"; shift 2 ;;
    --keystore) KEYSTORE_PATH="${2:?--keystore needs a value}"; shift 2 ;;
    --key-alias) KEY_ALIAS="${2:?--key-alias needs a value}"; shift 2 ;;
    --background) AMOLED_BACKGROUND="${2:?--background needs a value}"; shift 2 ;;
    --settings) AMOLED_SETTINGS_BACKGROUND="${2:?--settings needs a value}"; shift 2 ;;
    --surface) AMOLED_SURFACE="${2:?--surface needs a value}"; shift 2 ;;
    --text) AMOLED_TEXT="${2:?--text needs a value}"; shift 2 ;;
    --accent) AMOLED_ACCENT="${2:?--accent needs a value}"; shift 2 ;;
    --no-pin-material-you) AMOLED_PIN_MATERIAL_YOU="false"; shift 1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown option: $1" ;;
  esac
done

# ---------------------------------------------------------------------------
# Validate inputs
# ---------------------------------------------------------------------------
case "$VARIANT" in
  arm64-v8a|armeabi-v7a|foss) ;;
  *) die "Unsupported --variant '$VARIANT' (use arm64-v8a, armeabi-v7a or foss)" ;;
esac

validate_hex() {
  local name=$1 value=$2 re='^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$'
  [[ "$value" =~ $re ]] || die "$name must be an opaque hex color like #000000 (got: $value)"
  if [[ ${#value} -eq 9 ]]; then
    local alpha=${value:1:2}
    alpha=${alpha,,}
    [[ "$alpha" == "ff" ]] || die "$name must be opaque (alpha FF), got: $value"
  fi
}
validate_hex "AMOLED background" "$AMOLED_BACKGROUND"
validate_hex "Settings background" "$AMOLED_SETTINGS_BACKGROUND"
validate_hex "Surface color" "$AMOLED_SURFACE"
validate_hex "Text color" "$AMOLED_TEXT"
validate_hex "Accent color" "$AMOLED_ACCENT"

case "${AMOLED_PIN_MATERIAL_YOU,,}" in
  1|true|yes|on) AMOLED_PIN_MATERIAL_YOU="true" ;;
  0|false|no|off) AMOLED_PIN_MATERIAL_YOU="false" ;;
  *) die "AMOLED_PIN_MATERIAL_YOU must be true or false (got: $AMOLED_PIN_MATERIAL_YOU)" ;;
esac

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

# ---------------------------------------------------------------------------
# Java 21+ (Morphe Desktop is compiled for class file version 65)
# ---------------------------------------------------------------------------
if [[ -z "$JAVA_BIN" ]]; then
  if [[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/java" ]]; then
    JAVA_BIN="$JAVA_HOME/bin/java"
  else
    JAVA_BIN="$(command -v java || true)"
  fi
fi
[[ -n "$JAVA_BIN" && -x "$JAVA_BIN" ]] || die "Java not found. Install Java 21+ or set JAVA_BIN."
JAVA_SPEC="$("$JAVA_BIN" -XshowSettings:properties -version 2>&1 |
  awk -F= '/^[[:space:]]*java.specification.version =/{gsub(/[[:space:]]/, "", $2); print $2}')"
JAVA_MAJOR="${JAVA_SPEC%%.*}"
if ! [[ "$JAVA_MAJOR" =~ ^[0-9]+$ ]] || (( JAVA_MAJOR < 21 )); then
  die "Java 21+ is required by Morphe Desktop (found ${JAVA_SPEC:-unknown} at $JAVA_BIN)"
fi

mkdir -p "$WORK_DIR/tools" "$WORK_DIR/input" "$WORK_DIR/scratch"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
api_get() {
  local url=$1
  local -a args=(-fsSL --retry 4 --retry-delay 3 --retry-all-errors
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "${GH_TOKEN:-}" ]]; then
    args+=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  curl "${args[@]}" "$url"
}

download() {
  local url=$1 dest=$2
  if [[ -s "$dest" ]]; then
    log "Using cached $(basename "$dest")"
    return 0
  fi
  log "Downloading $(basename "$dest")"
  local tmp="${dest}.part"
  curl -fL --retry 5 --retry-delay 3 --retry-all-errors --connect-timeout 30 -o "$tmp" "$url"
  mv "$tmp" "$dest"
}

# ---------------------------------------------------------------------------
# 1. Resolve and fetch the Titanium Browser APK
# ---------------------------------------------------------------------------
if [[ -n "$APK_PATH" ]]; then
  [[ -f "$APK_PATH" ]] || die "APK not found: $APK_PATH"
  ASSET_NAME="$(basename "$APK_PATH")"
  TITANIUM_TAG="${TITANIUM_TAG:-local}"
  TITANIUM_VERSION="${TITANIUM_TAG#v}"
  log "Using local APK: $APK_PATH"
else
  log "Resolving Titanium Browser release (${TITANIUM_TAG:-latest})"
  if [[ -n "$TITANIUM_TAG" ]]; then
    rel_json="$(api_get "https://api.github.com/repos/$TITANIUM_REPO/releases/tags/$TITANIUM_TAG")"
  else
    rel_json="$(api_get "https://api.github.com/repos/$TITANIUM_REPO/releases/latest")"
  fi
  mapfile -t rel < <(printf '%s' "$rel_json" | python3 -c '
import json, sys
variant = sys.argv[1]
release = json.load(sys.stdin)
assets = [
    a for a in release.get("assets", [])
    if a["name"].endswith(".apk") and "foss" not in a["name"].lower()
]
if variant == "foss":
    candidates = [a for a in release.get("assets", []) if a["name"].endswith("-foss.apk")]
elif variant == "arm64-v8a":
    candidates = [a for a in assets if a["name"].endswith("-arm64-v8a.apk")]
elif variant == "armeabi-v7a":
    candidates = [a for a in assets if a["name"].endswith("-armeabi-v7a.apk")]
else:
    candidates = []
tag = release.get("tag_name")
if not candidates:
    sys.exit(f"No {variant} APK asset found in release {tag!r}")
asset = sorted(candidates, key=lambda a: a["name"])[-1]
print(release["tag_name"])
print(asset["name"])
print(asset["browser_download_url"])
print(asset.get("size", 0))
' "$VARIANT")
  [[ ${#rel[@]} -eq 4 ]] || die "Could not resolve Titanium APK asset"
  TITANIUM_TAG="${rel[0]}"
  ASSET_NAME="${rel[1]}"
  APK_URL="${rel[2]}"
  APK_SIZE="${rel[3]}"
  TITANIUM_VERSION="${TITANIUM_TAG#v}"
  APK_PATH="$WORK_DIR/input/$ASSET_NAME"
  download "$APK_URL" "$APK_PATH"
  if [[ "${APK_SIZE:-0}" -gt 0 ]]; then
    ACTUAL_SIZE="$(stat -c%s "$APK_PATH" 2>/dev/null || stat -f%z "$APK_PATH")"
    [[ "$ACTUAL_SIZE" == "$APK_SIZE" ]] ||
      die "Size mismatch for $(basename "$APK_PATH"): expected $APK_SIZE, got $ACTUAL_SIZE"
  fi
fi

# ---------------------------------------------------------------------------
# 2. Resolve and fetch Morphe Desktop (CLI) and the patch bundle (.mpp)
# ---------------------------------------------------------------------------
if [[ -n "$MORPHE_DESKTOP_VERSION" ]]; then
  MD_VER="${MORPHE_DESKTOP_VERSION#v}"
  MD_TAG="v$MD_VER"
  MD_ASSET="morphe-desktop-$MD_VER-all.jar"
  MD_URL="https://github.com/$MORPHE_DESKTOP_REPO/releases/download/$MD_TAG/$MD_ASSET"
else
  log "Resolving latest Morphe Desktop release"
  md_json="$(api_get "https://api.github.com/repos/$MORPHE_DESKTOP_REPO/releases/latest")"
  mapfile -t md < <(printf '%s' "$md_json" | python3 -c '
import json, sys
release = json.load(sys.stdin)
for asset in release.get("assets", []):
    name = asset["name"]
    if name.startswith("morphe-desktop-") and name.endswith("-all.jar"):
        print(release["tag_name"])
        print(name)
        print(asset["browser_download_url"])
        break
else:
    sys.exit("No morphe-desktop-*-all.jar asset found in latest release")
')
  [[ ${#md[@]} -eq 3 ]] || die "Could not resolve Morphe Desktop release"
  MD_TAG="${md[0]}"
  MD_ASSET="${md[1]}"
  MD_URL="${md[2]}"
fi
MORPHE_JAR="$WORK_DIR/tools/$MD_ASSET"
download "$MD_URL" "$MORPHE_JAR"

if [[ -n "$PATCHES_RELEASE" ]]; then
  P_TAG="$PATCHES_RELEASE"
  [[ "$P_TAG" == v* ]] || P_TAG="v$P_TAG"
  log "Resolving dh6k/morphe-patches release $P_TAG"
  p_json="$(api_get "https://api.github.com/repos/$PATCHES_REPO/releases/tags/$P_TAG")"
else
  log "Resolving latest dh6k/morphe-patches release"
  p_json="$(api_get "https://api.github.com/repos/$PATCHES_REPO/releases/latest")"
fi
mapfile -t pr < <(printf '%s' "$p_json" | python3 -c '
import json, sys
release = json.load(sys.stdin)
for asset in release.get("assets", []):
    if asset["name"].endswith(".mpp"):
        print(release["tag_name"])
        print(asset["name"])
        print(asset["browser_download_url"])
        break
else:
    sys.exit("No .mpp asset found in dh6k/morphe-patches release")
')
[[ ${#pr[@]} -eq 3 ]] || die "Could not resolve morphe-patches bundle"
PATCHES_TAG="${pr[0]}"
MPP_NAME="${pr[1]}"
MPP_URL="${pr[2]}"
UPSTREAM_MPP="$WORK_DIR/tools/$MPP_NAME"
download "$MPP_URL" "$UPSTREAM_MPP"

PATCH_NAMES=("$PATCH_NAME")
MPP="$UPSTREAM_MPP"
MERGE_SCRIPT="$ROOT_DIR/morphe-saveas-patch/merge-into-mpp.py"
PREBUILT_DIR="$ROOT_DIR/morphe-saveas-patch/prebuilt"
[[ -f "$MERGE_SCRIPT" ]] || die "Bundled Morphe patch merger not found: $MERGE_SCRIPT"
[[ -d "$PREBUILT_DIR" ]] || die "Bundled Morphe patch prebuilt directory not found: $PREBUILT_DIR"
CUSTOM_MPP="$WORK_DIR/tools/patches-titanium-custom.mpp"
MERGE_OUTPUT="$(python3 "$MERGE_SCRIPT" --upstream "$UPSTREAM_MPP" --prebuilt "$PREBUILT_DIR" --output "$CUSTOM_MPP")" ||
  die "Failed to merge the bundled Titanium Morphe patch into the upstream patch bundle"
log "$MERGE_OUTPUT"
MPP="$CUSTOM_MPP"

# ---------------------------------------------------------------------------
# 3. Build an options file that enables the bundled Titanium AMOLED patch
# ---------------------------------------------------------------------------
log "Preparing Morphe options for: ${PATCH_NAMES[*]}"
OPTIONS_RAW="$WORK_DIR/options.raw.json"
OPTIONS_FILE="$WORK_DIR/options.json"
"$JAVA_BIN" -cp "$MORPHE_JAR" app.morphe.MorpheLauncherKt options-create \
  --patches "$MPP" --filter-package-name "$TITANIUM_PACKAGE" -o "$OPTIONS_RAW" \
  >"$WORK_DIR/options-create.log" 2>&1 || {
    cat "$WORK_DIR/options-create.log" >&2
    die "Morphe options-create failed"
  }

python3 - "$OPTIONS_RAW" "$OPTIONS_FILE" "$PATCH_NAME" \
  "$AMOLED_BACKGROUND" "$AMOLED_SETTINGS_BACKGROUND" "$AMOLED_SURFACE" \
  "$AMOLED_TEXT" "$AMOLED_ACCENT" "$AMOLED_PIN_MATERIAL_YOU" <<'PY'
import json
import sys

src, dst, patch_name, bg, settings, surface, text, accent, pin = sys.argv[1:10]
pin_bool = pin.strip().lower() in ("1", "true", "yes", "on")
data = json.load(open(src, encoding="utf-8"))
found = False

for bundle in data:
    patches = bundle.get("patches", {})
    for name, patch in patches.items():
        if name == patch_name:
            found = True
            patch["enabled"] = True
            options = patch.setdefault("options", {})
            options["backgroundColor"] = bg
            options["settingsBackgroundColor"] = settings
            options["surfaceColor"] = surface
            options["textColor"] = text
            options["accentColor"] = accent
            options["pinMaterialYou"] = pin_bool
        else:
            patch["enabled"] = False

if not found:
    sys.exit(f"Patch {patch_name!r} was not found for package io.github.jqssun.helium")

with open(dst, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2)
    handle.write("\n")
PY

# ---------------------------------------------------------------------------
# 4. Run Morphe headless CLI with the selected patches (--exclusive)
# ---------------------------------------------------------------------------
UNSIGNED_APK="$WORK_DIR/patched-unsigned.apk"
RESULT_JSON="$WORK_DIR/patch-result.json"
rm -f "$UNSIGNED_APK" "$RESULT_JSON"

PATCH_ARGS=()
for patch_name in "${PATCH_NAMES[@]}"; do
  PATCH_ARGS+=(-e "$patch_name")
done

log "Applying patches (${PATCH_NAMES[*]}) to $(basename "$APK_PATH") (this takes ~5-20s)"
if ! "$JAVA_BIN" -Xmx4g -cp "$MORPHE_JAR" app.morphe.MorpheLauncherKt patch \
  -p "$MPP" \
  "${PATCH_ARGS[@]}" \
  --exclusive \
  --unsigned \
  --options-file "$OPTIONS_FILE" \
  -o "$UNSIGNED_APK" \
  -r "$RESULT_JSON" \
  -t "$WORK_DIR/scratch" \
  "$APK_PATH" 2>&1 | tee "$WORK_DIR/patch.log"; then
  die "Morphe patching failed (log: $WORK_DIR/patch.log)"
fi

python3 - "$RESULT_JSON" "${PATCH_NAMES[@]}" <<'PY'
import json
import sys

path = sys.argv[1]
expected = sorted(sys.argv[2:])
with open(path, encoding="utf-8") as handle:
    result = json.load(handle)
if not result.get("success"):
    sys.exit(f"Morphe reported failure: {result.get('failedPatches')}")
failed = result.get("failedPatches") or []
applied = result.get("appliedPatches") or []
if failed:
    sys.exit(f"Patches failed: {failed}")
if sorted(applied) != expected:
    sys.exit(f"Expected patches {expected!r} to be applied, got {applied!r}")
PY
[[ -s "$UNSIGNED_APK" ]] || die "Morphe did not produce $UNSIGNED_APK"
log "Patched APK applied patches: ${PATCH_NAMES[*]}"

# ---------------------------------------------------------------------------
# 5. Output name, alignment and signing
# ---------------------------------------------------------------------------
if [[ -z "$OUTPUT_APK" ]]; then
  mkdir -p "$DIST_DIR"
  OUTPUT_APK="$DIST_DIR/${TITANIUM_VERSION}-${VARIANT}-amoled.apk"
fi
mkdir -p "$(dirname "$OUTPUT_APK")"

find_android_tool() {
  local name=$1 preset=${2:-} sdk bt
  if [[ -n "$preset" ]]; then
    [[ -x "$preset" ]] || die "$name not executable: $preset"
    printf '%s\n' "$preset"
    return 0
  fi
  if command -v "$name" >/dev/null 2>&1; then
    command -v "$name"
    return 0
  fi
  for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" /usr/local/lib/android/sdk /opt/android-sdk "$HOME/Android/Sdk"; do
    [[ -n "$sdk" && -d "$sdk/build-tools" ]] || continue
    bt="$(find "$sdk/build-tools" -maxdepth 2 -type f -name "$name" 2>/dev/null | sort -V | tail -n 1)"
    if [[ -n "$bt" && -x "$bt" ]]; then
      printf '%s\n' "$bt"
      return 0
    fi
  done
  return 1
}

APKSIGNER_RESOLVED="$(find_android_tool apksigner "${APKSIGNER:-}" || true)"
ZIPALIGN_RESOLVED="$(find_android_tool zipalign "${ZIPALIGN:-}" || true)"

SIGNED="no"
if [[ -n "$KEYSTORE_PATH" ]]; then
  [[ -f "$KEYSTORE_PATH" ]] || die "Keystore not found: $KEYSTORE_PATH"
  [[ -n "${KEYSTORE_PASSWORD:-}" ]] || die "KEYSTORE_PASSWORD is required when signing"
  [[ -n "$APKSIGNER_RESOLVED" ]] || die "apksigner not found. Install Android build-tools or set APKSIGNER."
  [[ -n "$ZIPALIGN_RESOLVED" ]] || die "zipalign not found. Install Android build-tools or set ZIPALIGN."

  ALIGNED_APK="$WORK_DIR/patched-aligned.apk"
  log "Aligning APK (16 KiB page alignment for native libraries)"
  ZIPALIGN_USAGE="$("$ZIPALIGN_RESOLVED" 2>&1 || true)"
  if grep -q -- '-P' <<<"$ZIPALIGN_USAGE"; then
    "$ZIPALIGN_RESOLVED" -P 16 -f 4 "$UNSIGNED_APK" "$ALIGNED_APK"
  else
    log "zipalign has no -P flag; falling back to -p 4"
    "$ZIPALIGN_RESOLVED" -p -f 4 "$UNSIGNED_APK" "$ALIGNED_APK"
  fi

  log "Signing APK with $KEYSTORE_PATH (alias: $KEY_ALIAS)"
  export KEYSTORE_PASSWORD
  export KEY_PASSWORD="${KEY_PASSWORD:-$KEYSTORE_PASSWORD}"
  rm -f "$OUTPUT_APK" "$OUTPUT_APK.idsig"
  "$APKSIGNER_RESOLVED" sign \
    --ks "$KEYSTORE_PATH" \
    --ks-key-alias "$KEY_ALIAS" \
    --ks-pass env:KEYSTORE_PASSWORD \
    --key-pass env:KEY_PASSWORD \
    --v2-signing-enabled true \
    --v3-signing-enabled true \
    --v4-signing-enabled false \
    --out "$OUTPUT_APK" \
    "$ALIGNED_APK"
  "$APKSIGNER_RESOLVED" verify "$OUTPUT_APK" >/dev/null ||
    die "apksigner verification failed for $OUTPUT_APK"
  if "$ZIPALIGN_RESOLVED" -c -P 16 4 "$OUTPUT_APK" >/dev/null 2>&1; then
    :
  elif ! "$ZIPALIGN_RESOLVED" -c -p 4 "$OUTPUT_APK" >/dev/null 2>&1; then
    die "zipalign verification failed for $OUTPUT_APK"
  fi
  SIGNED="yes"
else
  log "No --keystore supplied: writing an unsigned (but aligned) APK"
  if [[ -n "$ZIPALIGN_RESOLVED" ]]; then
    ZIPALIGN_USAGE="$("$ZIPALIGN_RESOLVED" 2>&1 || true)"
    if grep -q -- '-P' <<<"$ZIPALIGN_USAGE"; then
      "$ZIPALIGN_RESOLVED" -P 16 -f 4 "$UNSIGNED_APK" "$OUTPUT_APK"
    else
      "$ZIPALIGN_RESOLVED" -p -f 4 "$UNSIGNED_APK" "$OUTPUT_APK"
    fi
  else
    cp "$UNSIGNED_APK" "$OUTPUT_APK"
  fi
  printf 'warning: output APK is unsigned; sign it before installing (see README.md)\n' >&2
fi

# ---------------------------------------------------------------------------
# 6. Metadata
# ---------------------------------------------------------------------------
if [[ -n "$METADATA_FILE" ]]; then
  mkdir -p "$(dirname "$METADATA_FILE")"
  {
    printf 'TITANIUM_TAG=%s\n' "$TITANIUM_TAG"
    printf 'TITANIUM_VERSION=%s\n' "$TITANIUM_VERSION"
    printf 'VARIANT=%s\n' "$VARIANT"
    printf 'ASSET_NAME=%s\n' "$ASSET_NAME"
    printf 'APK_PATH=%s\n' "$APK_PATH"
    printf 'OUTPUT_APK=%s\n' "$OUTPUT_APK"
    printf 'OUTPUT_NAME=%s\n' "$(basename "$OUTPUT_APK")"
    printf 'PATCHES_TAG=%s\n' "$PATCHES_TAG"
    printf 'MORPHE_DESKTOP_TAG=%s\n' "$MD_TAG"
    printf 'SIGNED=%s\n' "$SIGNED"
  } > "$METADATA_FILE"
fi

cat <<EOF

Done.
  Titanium Browser : $TITANIUM_TAG ($ASSET_NAME)
  Patch bundle     : $PATCHES_TAG (Morphe Desktop $MD_TAG)
  Applied patches  : ${PATCH_NAMES[*]}
  Output           : $OUTPUT_APK
  Signed           : $SIGNED
EOF
