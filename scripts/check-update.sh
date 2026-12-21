#!/usr/bin/env bash
#
# Resolve the Titanium Browser release to build and decide whether a scheduled
# run needs to build it. New builds get a unique immutable-safe release tag
# (titanium-amoled-v<version>-r<run_id>-<attempt>); scheduled checks look for
# any complete release matching the version prefix. Prints/writes GitHub
# Actions outputs:
#   version, tag, release_tag, should_build, publish_release, reason
#
# Environment:
#   UPSTREAM_REPO    Titanium repo (default: jqssun/android-titanium-browser)
#   RELEASE_REPO     Repo that holds the patched releases (default: $GITHUB_REPOSITORY)
#   EVENT_NAME       workflow_dispatch | schedule
#   INPUT_TAG        Optional pinned Titanium tag (blank = latest)
#   INPUT_PUBLISH    "true" to publish a release on manual runs
#   VARIANTS         Space-separated variants expected in the release
#                    (default: "arm64-v8a armeabi-v7a")
#   GITHUB_OUTPUT    If set, append outputs there; otherwise print them.
#   GH_TOKEN         Optional GitHub token.

set -euo pipefail

UPSTREAM_REPO="${UPSTREAM_REPO:-jqssun/android-titanium-browser}"
RELEASE_REPO="${RELEASE_REPO:-${GITHUB_REPOSITORY:-}}"
EVENT_NAME="${EVENT_NAME:-workflow_dispatch}"
INPUT_TAG="${INPUT_TAG:-}"
INPUT_PUBLISH="${INPUT_PUBLISH:-false}"
VARIANTS="${VARIANTS:-arm64-v8a armeabi-v7a}"
OUTPUT_FILE="${GITHUB_OUTPUT:-}"
API_URL="${GITHUB_API_URL:-https://api.github.com}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || die "curl is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

api_args() {
  API_ARGS=(-fsSL --retry 3 --retry-delay 2
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "${GH_TOKEN:-}" ]]; then
    API_ARGS+=(-H "Authorization: Bearer $GH_TOKEN")
  fi
}

api_get() {
  api_args
  curl "${API_ARGS[@]}" "$1"
}

# Returns the HTTP status code; response body is written to $2 (may be empty).
api_get_status() {
  local url=$1 out=$2
  API_ARGS=(-sS --retry 3 --retry-delay 2 -o "$out" -w '%{http_code}'
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -n "${GH_TOKEN:-}" ]]; then
    API_ARGS+=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  curl "${API_ARGS[@]}" "$url"
}

# ---------------------------------------------------------------------------
# 1. Resolve the Titanium release tag/version
# ---------------------------------------------------------------------------
if [[ -n "$INPUT_TAG" ]]; then
  TI_TAG="$INPUT_TAG"
  [[ "$TI_TAG" == v* ]] || TI_TAG="v$TI_TAG"
  VERSION="${TI_TAG#v}"
else
  rel_json="$(api_get "$API_URL/repos/$UPSTREAM_REPO/releases/latest")"
  TI_TAG="$(printf '%s' "$rel_json" | python3 -c '
import json, sys
print(json.load(sys.stdin)["tag_name"])
')"
  VERSION="${TI_TAG#v}"
fi
[[ -n "$VERSION" ]] || die "Could not resolve Titanium release version"

BASE_RELEASE_TAG="titanium-amoled-v${VERSION}"
# GitHub immutable releases permanently reserve a published release's tag name,
# even after the release/tag is deleted. Mint a unique tag for every new build
# and let the scheduled update check find any complete release under the version
# prefix instead of trying to recreate a reserved tag.
RUN_ID="${GITHUB_RUN_ID:-$(date -u +%Y%m%d%H%M%S)}"
RUN_ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}"
RELEASE_TAG="${BASE_RELEASE_TAG}-r${RUN_ID}-${RUN_ATTEMPT}"
EXPECTED=()
for variant in $VARIANTS; do
  EXPECTED+=("${VERSION}-${variant}-amoled.apk")
done

# ---------------------------------------------------------------------------
# 2. Publish decision
# ---------------------------------------------------------------------------
PUBLISH="false"
if [[ "$EVENT_NAME" == "schedule" ]]; then
  PUBLISH="true"
elif [[ "${INPUT_PUBLISH,,}" == "true" ]]; then
  PUBLISH="true"
fi

# ---------------------------------------------------------------------------
# 3. Update check (scheduled runs only skip when a release is complete)
# ---------------------------------------------------------------------------
SHOULD_BUILD="true"
REASON=""
if [[ "$EVENT_NAME" == "schedule" ]]; then
  [[ -n "$RELEASE_REPO" ]] || die "RELEASE_REPO or GITHUB_REPOSITORY is required to check existing releases"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  NDJSON="$TMP_DIR/releases.ndjson"
  : > "$NDJSON"
  page=1
  while :; do
    page_file="$TMP_DIR/page-$page.json"
    status="$(api_get_status "$API_URL/repos/$RELEASE_REPO/releases?per_page=100&page=$page" "$page_file")"
    case "$status" in
      200) ;;
      404)
        # No releases at all yet; treat as no complete release.
        break
        ;;
      *)
        cat "$page_file" >&2 2>/dev/null || true
        die "GitHub API returned HTTP $status listing releases in $RELEASE_REPO"
        ;;
    esac
    page_len="$(python3 - "$page_file" "$NDJSON" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
with open(sys.argv[2], "a", encoding="utf-8") as out:
    for item in data:
        out.write(json.dumps(item, separators=(",", ":")) + "\n")
print(len(data))
PY
)"
    if [[ "$page_len" -lt 100 ]]; then
      break
    fi
    page=$((page + 1))
    if [[ "$page" -gt 50 ]]; then
      break
    fi
  done

  # Find any non-draft release for this Titanium version whose tag is either the
  # legacy exact form or the immutable-safe unique form, and has all APKs.
  FOUND_RELEASE="$(python3 - "$NDJSON" "$BASE_RELEASE_TAG" "${EXPECTED[@]}" <<'PY'
import json
import sys

ndjson_path = sys.argv[1]
prefix = sys.argv[2]
expected = set(sys.argv[3:])
try:
    lines = open(ndjson_path, encoding="utf-8").read().splitlines()
except OSError:
    lines = []
for line in lines:
    if not line.strip():
        continue
    release = json.loads(line)
    if release.get("draft"):
        continue
    tag = release.get("tag_name", "")
    if tag != prefix and not tag.startswith(prefix + "-r"):
        continue
    assets = {asset.get("name") for asset in release.get("assets", [])}
    if expected.issubset(assets):
        missing = sorted(expected - assets)
        if not missing:
            print(tag)
            break
PY
)"
  if [[ -n "$FOUND_RELEASE" ]]; then
    SHOULD_BUILD="false"
    RELEASE_TAG="$FOUND_RELEASE"
    REASON="Release $FOUND_RELEASE already contains all expected APKs (${EXPECTED[*]})"
  else
    REASON="No complete release for $BASE_RELEASE_TAG; immutable-safe release tag is $RELEASE_TAG"
  fi
else
  REASON="Manual workflow_dispatch run; immutable-safe release tag is $RELEASE_TAG"
fi

emit() {
  if [[ -n "$OUTPUT_FILE" ]]; then
    printf '%s=%s\n' "$1" "$2" >> "$OUTPUT_FILE"
  else
    printf '%s=%s\n' "$1" "$2"
  fi
}
emit version "$VERSION"
emit tag "$TI_TAG"
emit release_tag "$RELEASE_TAG"
emit should_build "$SHOULD_BUILD"
emit publish_release "$PUBLISH"
emit reason "$REASON"
