#!/usr/bin/env bash
# Replaces ios/LinkrunnerKit with the iOS SDK sources from the given linkrunner-ios tag.
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "usage: $0 <linkrunner-ios tag>" >&2
  exit 2
fi

TAG="$1"
REPO_URL="${LINKRUNNER_IOS_REPO:-https://github.com/linkrunner-labs/linkrunner-ios.git}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/ios/LinkrunnerKit"
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t lrios)"
trap 'rm -rf "$TMP"' EXIT

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$TAG" "$REPO_URL" "$TMP/src"

SRC="$TMP/src/Sources/Linkrunner"
if [ ! -f "$SRC/PrivacyInfo.xcprivacy" ]; then
  echo "error: $SRC/PrivacyInfo.xcprivacy not found at tag $TAG" >&2
  exit 1
fi

rm -rf "$DEST"
mkdir -p "$DEST"
cp "$SRC"/*.swift "$DEST/"
cp "$SRC/PrivacyInfo.xcprivacy" "$DEST/"
printf '%s\n' "$TAG" > "$DEST/VERSION"

echo "Synced ios/LinkrunnerKit to linkrunner-ios $TAG ($(ls "$DEST"/*.swift | wc -l | tr -d ' ') Swift files)"
