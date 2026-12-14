#!/bin/sh
# Build Crisp.app once, then package the same signed (and optionally notarized/stapled) copy.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
PKG_DIR="$ROOT/packaging/pkg"
VERSION=1.3.0
OUT="$ROOT/dist"
APP_ID=
INSTALLER_ID=
AD_HOC=0
NOTARIZE=0
PKG_ONLY=0
PORTAL=https://developer.apple.com/account/resources/certificates/add

usage() {
  echo "Usage: $0 [--version X.Y.Z] [--out-dir DIR] [--pkg-only] [--ad-hoc | [--sign-app IDENTITY] [--sign-installer IDENTITY] [--notarize]]" >&2
  exit 64
}
fail() { echo "Error: $*" >&2; exit 1; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) [ -n "${2:-}" ] || usage; VERSION=$2; shift ;;
    --out-dir) [ -n "${2:-}" ] || usage; OUT=$2; shift ;;
    --sign-app) [ -n "${2:-}" ] || usage; APP_ID=$2; shift ;;
    --sign-installer) [ -n "${2:-}" ] || usage; INSTALLER_ID=$2; shift ;;
    --ad-hoc) AD_HOC=1 ;;
    --notarize) NOTARIZE=1 ;;
    --pkg-only) PKG_ONLY=1 ;;
    *) usage ;;
  esac
  shift
done
printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+){0,2}$' || usage
[ "$(uname -m)" = arm64 ] || fail "Build on Apple Silicon using an arm64 shell."

find_identity() {
  security find-identity -v -p "$1" | awk -F '"' -v prefix="Developer ID $2:" '
    index($2, prefix) == 1 {print $2; exit}'
}
if [ "$AD_HOC" = 1 ]; then
  [ -z "$APP_ID$INSTALLER_ID" ] && [ "$NOTARIZE" = 0 ] || usage
  APP_ID=-
  echo "Local ad-hoc build. The installer will be unsigned." >&2
else
  [ -n "$APP_ID" ] || APP_ID=$(find_identity codesigning Application)
  [ -n "$APP_ID" ] && [ "$APP_ID" != - ] ||
    fail "Developer ID Application required. Create it at $PORTAL or use --ad-hoc for local testing."
  [ -n "$INSTALLER_ID" ] || INSTALLER_ID=$(find_identity basic Installer)
  if [ -z "$INSTALLER_ID" ]; then
    echo "Warning: No Developer ID Installer identity. The PKG will be unsigned and skipped for notarization. The DMG will be signed. Create the certificate at $PORTAL" >&2
  fi
fi
if [ "$NOTARIZE" = 1 ]; then
  command -v asc >/dev/null || fail "Install and configure asc before using --notarize."
  xcrun --find stapler >/dev/null
fi

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd -P)
WORK=$(mktemp -d /private/tmp/crisp-release.XXXXXXXX)
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' HUP INT TERM
NAME=Crisp-$VERSION-arm64
APP="$WORK/app/Crisp.app"
DRIVER=CrispVirtualAudio.driver
PKG="$WORK/$NAME.pkg"
DMG="$WORK/$NAME.dmg"
mkdir -p "$WORK/driver" "$WORK/components" "$WORK/scripts" "$WORK/resources" "$WORK/image"

CRISP_BUILD_DIR="$WORK/app" "$ROOT/apps/CrispMenuBar/build.sh" --release --version "$VERSION" --sign "$APP_ID"
if plutil -type CrispRepoRoot "$APP/Contents/Info.plist" >/dev/null 2>&1; then
  fail "Unexpected repo root in release build."
fi
codesign --verify --deep --strict "$APP"
if [ "$AD_HOC" = 0 ]; then
  details=$(codesign --display --verbose=4 "$APP" 2>&1)
  echo "$details" | grep '^Authority=Developer ID Application:' || fail "Unexpected signing authority."
  echo "$details" | grep '^Timestamp=' || fail "Missing secure timestamp."
fi

# Run outside the checkout with no inherited model, library, or Python settings.
CHECK="$WORK/check.json"
(cd /tmp && env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$APP/Contents/Helpers/crisp-df-native" --check) > "$CHECK"
cat "$CHECK"
[ "$(plutil -extract ok raw "$CHECK")" = true ] || fail "Native smoke test failed."
[ "$(plutil -extract libraryPath raw "$CHECK")" = "$APP/Contents/Frameworks/libdeepfilter.dylib" ] ||
  fail "Helper did not load the bundled DeepFilter library."
[ "$(plutil -extract modelPath raw "$CHECK")" = "$APP/Contents/Resources/DeepFilterNet3_onnx.tar.gz" ] ||
  fail "Helper did not load the bundled model."
du -sh "$APP"

notarize() {
  asc notarization submit --file "$1" --wait
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
  shift
  target=$1
  shift
  spctl --assess --verbose=2 "$@" "$target"
}
if [ "$NOTARIZE" = 1 ]; then
  ditto -c -k --keepParent "$APP" "$WORK/Crisp.zip"
  notarize "$WORK/Crisp.zip" "$APP" --type execute
fi

# Pin the install locations even if another Crisp.app exists on this Mac.
component() {
  kind=$1
  location=$2
  id=$3
  shift 3
  plist="$WORK/$kind.plist"
  pkgbuild --analyze --root "$WORK/$kind" "$plist"
  plutil -replace 0.BundleIsRelocatable -bool false "$plist"
  plutil -replace 0.BundleOverwriteAction -string upgrade "$plist"
  pkgbuild --root "$WORK/$kind" --component-plist "$plist" --install-location "$location" \
    --identifier "$id" --version "$VERSION" --ownership recommended "$@" "$WORK/components/$id"
}
ditto "$APP/Contents/Resources/$DRIVER" "$WORK/driver/$DRIVER"
cp "$PKG_DIR/postinstall" "$WORK/scripts/"
chmod 755 "$WORK/scripts/postinstall"
mkdir -p "$WORK/app-scripts"
install -m 755 "$PKG_DIR/preinstall" "$WORK/app-scripts/preinstall"
component app /Applications app.crisp-local.menubar.pkg --scripts "$WORK/app-scripts"
component driver /Library/Audio/Plug-Ins/HAL app.crisp-local.driver.pkg --scripts "$WORK/scripts"
cat > "$WORK/resources/Welcome.txt" <<WELCOME
Crisp Local $VERSION for Apple Silicon

This installs Crisp Local in Applications and adds the Crisp virtual microphone and speaker. Quit Crisp Local and finish any calls first. Installation briefly interrupts audio on this Mac.
WELCOME
cat > "$WORK/resources/Conclusion.txt" <<'CONCLUSION'
Open Crisp Local from Applications. Allow microphone access when prompted, then choose your physical microphone in Crisp Local and select Crisp Microphone and Crisp Speaker in your calling app.
CONCLUSION
productbuild --distribution "$PKG_DIR/distribution.xml" --resources "$WORK/resources" \
  --package-path "$WORK/components" "$WORK/unsigned.pkg"
if [ -n "$INSTALLER_ID" ]; then
  productsign --sign "$INSTALLER_ID" --timestamp "$WORK/unsigned.pkg" "$PKG"
  pkgutil --check-signature "$PKG"
  if [ "$NOTARIZE" = 1 ]; then
    notarize "$PKG" "$PKG" --type install
  fi
else
  mv "$WORK/unsigned.pkg" "$PKG"
fi

if [ "$PKG_ONLY" = 1 ]; then
  mv -f "$PKG" "$OUT/"
  (cd "$OUT" && shasum -a 256 "$NAME.pkg" > SHA256SUMS.txt)
  echo "Built $OUT/$NAME.pkg and $OUT/SHA256SUMS.txt"
  exit 0
fi

ditto "$APP" "$WORK/image/Crisp.app"
ln -s /Applications "$WORK/image/Applications"
cp "$PKG_DIR/uninstall-crisp.sh" "$WORK/image/Uninstall Crisp.command"
chmod 755 "$WORK/image/Uninstall Crisp.command"
cat > "$WORK/image/README.txt" <<README
Crisp Local $VERSION for Apple Silicon, macOS 14.2 or newer

Drag Crisp to Applications and open it there. In Settings, install the Crisp
audio driver before your first call. This requires an administrator password
and briefly interrupts audio. Allow microphone access when prompted.
Select your physical microphone in Crisp Local and Crisp Microphone / Crisp Speaker in your call.

To remove the app and driver, quit Crisp Local and run Uninstall Crisp.command.
Your settings and downloaded models are kept unless you choose to delete them.
README
hdiutil create -volname "Crisp Local" -srcfolder "$WORK/image" -fs HFS+ -format UDZO "$DMG"
if [ "$AD_HOC" = 1 ]; then
  codesign --sign - "$DMG"
else
  codesign --sign "$APP_ID" --timestamp "$DMG"
fi
codesign --verify --strict "$DMG"
if [ "$NOTARIZE" = 1 ]; then
  notarize "$DMG" "$DMG" --type open --context context:primary-signature
fi
hdiutil verify "$DMG"
mv -f "$PKG" "$DMG" "$OUT/"
(cd "$OUT" && shasum -a 256 "$NAME.pkg" "$NAME.dmg" > SHA256SUMS.txt)
echo "Built $OUT/$NAME.pkg, $OUT/$NAME.dmg, and $OUT/SHA256SUMS.txt"
