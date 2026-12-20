#!/usr/bin/env bash
#
# Resolve the Titanium Browser release to build and decide whether a scheduled
# run needs to build it. Prints/writes GitHub Actions outputs:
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

RELEASE_TAG="titanium-amoled-v${VERSION}"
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
# 3. Update check (scheduled runs only skip when the release is complete)
# ---------------------------------------------------------------------------
SHOULD_BUILD="true"
REASON=""
if [[ "$EVENT_NAME" == "schedule" ]]; then
  [[ -n "$RELEASE_REPO" ]] || die "RELEASE_REPO or GITHUB_REPOSITORY is required to check existing releases"
  tmp="$(mktemp)"
  trap 'rm -f "$tmp"' EXIT
  status="$(api_get_status "$API_URL/repos/$RELEASE_REPO/releases/tags/$RELEASE_TAG" "$tmp")"
  case "$status" in
    200)
      missing="$(python3 - "$tmp" "${EXPECTED[@]}" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
assets = {asset["name"] for asset in data.get("assets", [])}
missing = [name for name in sys.argv[2:] if name not in assets]
print(",".join(missing))
PY
)"
      if [[ -z "$missing" ]]; then
        SHOULD_BUILD="false"
        REASON="Release $RELEASE_TAG already contains all expected APKs (${EXPECTED[*]})"
      else
        REASON="Release $RELEASE_TAG exists but is missing: $missing"
      fi
      ;;
    404)
      REASON="No release $RELEASE_TAG yet"
      ;;
    *)
      cat "$tmp" >&2 2>/dev/null || true
      die "GitHub API returned HTTP $status checking $RELEASE_TAG in $RELEASE_REPO"
      ;;
  esac
else
  REASON="Manual workflow_dispatch run"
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
