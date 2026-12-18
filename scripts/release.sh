#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds a release of PostframeNotProton: universal dylib, signed with a Developer ID (hardened runtime, secure
# timestamp), notarized by Apple, packaged with postframe.conf, README.md and LICENSE as
# build/release/PostframeNotProton-<version>.zip. Uploads nothing to GitHub: it prints the `gh release` command.
#
#   scripts/release.sh <version>            e.g. scripts/release.sh 1.0.0
#
# Environment:
#   SIGN_ID   the signing identity          (default: Developer ID Application: Jonathan Burga (5BWX7ZE7W8))
#   NOTARY    notarytool keychain profile   (default: postframe-notary; made once with
#             `xcrun notarytool store-credentials postframe-notary`)
#   SKIP_NOTARIZE=1   sign and package without notarizing (for checking the package; not for publishing)
set -euo pipefail

VERSION=${1:-}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: $0 <version, e.g. 1.0.0>" >&2; exit 2; }
SIGN_ID=${SIGN_ID:-"Developer ID Application: Jonathan Burga (5BWX7ZE7W8)"}
NOTARY=${NOTARY:-postframe-notary}

cd "$(dirname "$0")/.."
OUT=build/release
STAGE=$OUT/PostframeNotProton-$VERSION
ZIP=$OUT/PostframeNotProton-$VERSION.zip

echo "== build and sign"
make clean >/dev/null
make SIGN="$SIGN_ID"
DYLIB=build/PostframeNotProton.dylib
codesign --verify --strict --verbose=2 "$DYLIB"
for a in arm64 x86_64; do lipo "$DYLIB" -verify_arch "$a" || { echo "no $a in $DYLIB" >&2; exit 1; }; done

if [ "${SKIP_NOTARIZE:-}" != 1 ]; then
    echo "== notarize (uploads the dylib to Apple's notary service)"
    SUBMIT=$OUT/notarize-$VERSION.zip
    rm -f "$SUBMIT"
    ditto -c -k "$DYLIB" "$SUBMIT"
    xcrun notarytool submit "$SUBMIT" --keychain-profile "$NOTARY" --wait
    rm -f "$SUBMIT"
    # A bare dylib can't be stapled: Gatekeeper looks the ticket up online the first time it checks the file.
    spctl --assess --type install --verbose=2 "$DYLIB" 2>&1 || true
else
    echo "== notarizing skipped (SKIP_NOTARIZE=1): don't publish this package"
fi

echo "== package"
rm -rf "$STAGE" "$ZIP"
mkdir -p "$STAGE"
cp "$DYLIB" postframe.conf README.md LICENSE "$STAGE/"
ditto -c -k --norsrc --noextattr --keepParent "$STAGE" "$ZIP"
shasum -a 256 "$ZIP" | tee "$ZIP.sha256"

echo
echo "Release package: $ZIP"
echo "To publish (not done by this script):"
echo "  gh release create v$VERSION \"$ZIP\" \"$ZIP.sha256\" --title \"PostframeNotProton $VERSION\" --notes-file <notes.md>"
