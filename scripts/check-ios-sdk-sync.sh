#!/usr/bin/env bash
# Fails when ios/LinkrunnerKit differs from the linkrunner-ios tag named in its VERSION file.
set -euo pipefail

REPO_URL="${LINKRUNNER_IOS_REPO:-https://github.com/linkrunner-labs/linkrunner-ios.git}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDORED="$ROOT/ios/LinkrunnerKit"
VERSION_FILE="$VENDORED/VERSION"

if [ ! -f "$VERSION_FILE" ]; then
  echo "error: $VERSION_FILE is missing" >&2
  exit 1
fi
TAG="$(tr -d '[:space:]' < "$VERSION_FILE")"

TMP="$(mktemp -d 2>/dev/null || mktemp -d -t lrios)"
trap 'rm -rf "$TMP"' EXIT

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$TAG" "$REPO_URL" "$TMP/src"

mkdir -p "$TMP/expected"
cp "$TMP/src/Sources/Linkrunner"/*.swift "$TMP/expected/"
cp "$TMP/src/Sources/Linkrunner/PrivacyInfo.xcprivacy" "$TMP/expected/"
printf '%s\n' "$TAG" > "$TMP/expected/VERSION"

status=0
if ! diff -r "$TMP/expected" "$VENDORED"; then
  echo "error: ios/LinkrunnerKit does not match linkrunner-ios $TAG. Run scripts/sync-ios-sdk.sh $TAG" >&2
  status=1
fi

if grep -nE "^[[:space:]]*(s\.dependency|pod)[[:space:]]+['\"]LinkrunnerKit['\"]" "$ROOT"/*.podspec "$ROOT"/ios/Podfile 2>/dev/null; then
  echo "error: a CocoaPods dependency on LinkrunnerKit is still declared; the SDK is vendored" >&2
  status=1
fi

if [ "$status" -eq 0 ]; then
  echo "ios/LinkrunnerKit matches linkrunner-ios $TAG"
fi
exit "$status"
