#!/bin/sh
set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/RightClickX.xcodeproj"
ENTITLEMENTS="$ROOT_DIR/App/RightClickX.entitlements"
SCHEME="RightClickX"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
APP_PATH="$DERIVED_DATA/Build/Products/Release/QuickHub.app"
ZIP_PATH="$BUILD_DIR/QuickHub-arm64_app.zip"
NOTARY_ZIP_PATH="$BUILD_DIR/QuickHub-arm64_app-notary.zip"
GITHUB_ZIP_PATH="$BUILD_DIR/QuickHub-arm64.zip"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-Apple-Notary}"
PUBLISH_GITHUB_RELEASE="${PUBLISH_GITHUB_RELEASE:-1}"
GH_REPOSITORY="${GH_REPOSITORY:-$(git -C "$ROOT_DIR" remote get-url origin | sed -E 's#^git@github.com:##; s#^https://github.com/##; s#\.git$##')}"

APP_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$ROOT_DIR/App/Info.plist")"
RELEASE_TAG="${RELEASE_TAG:-$APP_VERSION}"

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
codesign --force --deep --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "Verifying embedded entitlements..."
if ! codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null | grep -q "com.apple.security.automation.apple-events"; then
  echo "Missing com.apple.security.automation.apple-events entitlement on signed app!" >&2
  exit 1
fi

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
else
  mv -f "$NOTARY_ZIP_PATH" "$ZIP_PATH"
fi

if [ "$PUBLISH_GITHUB_RELEASE" != "0" ]; then
  echo "Uploading zip to GitHub release..."
  if gh release view "$RELEASE_TAG" --repo "$GH_REPOSITORY" >/dev/null 2>&1; then
    cp -f "$ZIP_PATH" "$GITHUB_ZIP_PATH"
    gh release upload "$RELEASE_TAG" "$GITHUB_ZIP_PATH" --repo "$GH_REPOSITORY" --clobber
    rm -f "$GITHUB_ZIP_PATH"
  else
    echo "GitHub release tag '$RELEASE_TAG' does not exist in '$GH_REPOSITORY'." >&2
    echo "Create the release first, or run with RELEASE_TAG set to an existing tag." >&2
    exit 1
  fi
fi

echo "Release artifact ready:"
echo "$ZIP_PATH"
