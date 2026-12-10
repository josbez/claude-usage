#!/bin/bash
# Builds ClaudeUsage.app and packs it into a shareable DMG (+ .sig).
#   ./scripts/make-dmg.sh
# (--swift is still accepted as an argument; since task 47 there is only the Swift version)
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
    ""|--swift) ;;
    *) echo "✗ unknown option: $1" >&2; exit 1 ;;
esac

./scripts/build-swift.sh --release
SRC=dist-swift/ClaudeUsage.app

STAGE=$(mktemp -d)
chmod 755 "$STAGE"
cp -R "$SRC" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

DMG=ClaudeUsage.dmg
rm -f "$DMG" "$DMG.sig"
hdiutil create -volname "Usage Meter" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

# Notarization (taak 33): sign the DMG, let Apple check it (covers the app inside),
# staple the ticket so Gatekeeper also passes offline. Stapling changes the DMG,
# so the Ed25519 signature below must come after this.
IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
PROFILE="${NOTARY_PROFILE:-menubar-apps-notary}"
codesign --force --timestamp --sign "$IDENTITY" "$DMG" || { echo "✗ signing the DMG failed" >&2; exit 1; }
echo "⏳ Notarizing (usually 1–5 min)..."
NOTARY_OUT=$(xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait --timeout 30m 2>&1) || true
echo "$NOTARY_OUT" | tail -3
grep -q "status: Accepted" <<<"$NOTARY_OUT" \
    || { echo "✗ notarization not accepted — see: xcrun notarytool log <id> --keychain-profile $PROFILE" >&2; exit 1; }
xcrun stapler staple "$DMG" || { echo "✗ stapling failed" >&2; exit 1; }
spctl -a -t open --context context:primary-signature -vv "$DMG" 2>&1 | grep -q "Notarized Developer ID" \
    || { echo "✗ Gatekeeper does not see the DMG as notarized" >&2; exit 1; }

echo "✓ $DMG done, notarized ($(du -h "$DMG" | cut -f1))"

# Signature for in-app updates. Without a .sig the updater rejects the DMG.
if [ -f "$HOME/.config/claude-usage/release-signing-key.pem" ]; then
    "$SRC/Contents/MacOS/ClaudeUsage" --sign-release "$DMG"
    "$SRC/Contents/MacOS/ClaudeUsage" --verify-release "$DMG" "$DMG.sig"
    echo "  Release: upload both $DMG and $DMG.sig"
else
    echo "⚠ No signing key — $DMG is unsigned and cannot be installed via the in-app update."
fi
