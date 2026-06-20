#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/RightClickX.xcodeproj"
SCHEME="RightClickX"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
APP_PATH="$DERIVED_DATA/Build/Products/Release/QuickHub.app"
ZIP_PATH="$BUILD_DIR/QuickHub-arm64.zip"
NOTARY_ZIP_PATH="$BUILD_DIR/QuickHub-arm64-notary.zip"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-Apple-Notary}"

if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -p codesigning -v 2>/dev/null | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1)"
fi

if [ -z "$SIGN_IDENTITY" ]; then
  echo "No Developer ID Application signing identity found." >&2
  echo "Set SIGN_IDENTITY explicitly or install a Developer ID certificate." >&2
  exit 1
fi

mkdir -p "$BUILD_DIR"
rm -rf "$DERIVED_DATA"

echo "Building Release app..."
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release -destination "generic/platform=macOS" -derivedDataPath "$DERIVED_DATA" build

if [ ! -d "$APP_PATH" ]; then
  echo "Expected app not found at: $APP_PATH" >&2
  exit 1
fi

echo "Signing exported app..."
codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "Creating zip..."
rm -f "$ZIP_PATH" "$NOTARY_ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$NOTARY_ZIP_PATH"

if [ -n "$NOTARY_PROFILE" ]; then
  echo "Submitting for notarization..."
  xcrun notarytool submit "$NOTARY_ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  echo "Stapling ticket to app..."
  xcrun stapler staple "$APP_PATH"
  xcrun stapler validate "$APP_PATH"
  echo "Repacking stapled app into final zip..."
  ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
  rm -f "$NOTARY_ZIP_PATH"
fi

echo "Release artifact ready:"
echo "$ZIP_PATH"
