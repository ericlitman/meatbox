set -eu
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helper="$contents/Helpers/meatbox"
service_app="$contents/Helpers/MeatboxHelper.app"
agents="$contents/Library/LaunchAgents"
label="$PRODUCT_BUNDLE_IDENTIFIER.service"
plist="$agents/$label.plist"
for output in "$helper" "$service_app" "$plist"; do
    if [ -e "$output" ] || [ -L "$output" ]; then
        find "$output" -depth -delete
    fi
done
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
profile="${MEATBOX_MAC_PROFILE_PATH:-$contents/embedded.provisionprofile}"
timestamp=""
set -- "$SRCROOT/../target/release/meatbox"
if [ -n "${MEATBOX_MAC_PROFILE_PATH:-}" ]; then
    if [ -z "$identity" ] || [ "$identity" = - ] || [ ! -r "$profile" ]; then
        echo "error: distribution needs a signing identity and readable profile" >&2
        exit 1
    fi
    timestamp="--timestamp"
    lipo "$1" -verify_arch arm64
    lipo "$1" -verify_arch x86_64
    if [ -z "${MEATBOX_RELEASE:-}" ] || [ "$("$1" --version)" != "meatbox $MEATBOX_RELEASE" ]; then
        echo "error: distribution needs MEATBOX_RELEASE to match target/release/meatbox" >&2
        exit 1
    fi
else
    set -- "$1" "$SRCROOT/../target/debug/meatbox"
fi
for built do
    if [ -x "$built" ] && "$built" serve --check --exit-on-stdin-eof >/dev/null 2>&1 &&
        "$built" local initialize --help >/dev/null 2>&1; then
        if [ -n "$identity" ] && [ "$identity" != - ] && { [ ! -f "$profile" ] ||
            [ -z "${AppIdentifierPrefix:-}" ] || [ -z "${DEVELOPMENT_TEAM:-}" ]; }; then
            echo "error: signing MeatboxHelper.app needs embedded.provisionprofile, AppIdentifierPrefix and DEVELOPMENT_TEAM" >&2
            exit 1
        fi
        version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$contents/Info.plist")
        build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$contents/Info.plist")
        if [ -z "$version" ] || [ -z "$build" ]; then
            echo "error: $contents/Info.plist needs CFBundleShortVersionString and CFBundleVersion" >&2
            exit 1
        fi
        mkdir -p "$contents/Helpers" "$service_app/Contents/MacOS" "$agents" "$contents/Resources/skills"
        ditto "$SRCROOT/../skills/meatbox" "$contents/Resources/skills/meatbox"
        install -m 755 "$built" "$helper"
        install -m 755 "$built" "$service_app/Contents/MacOS/meatbox"
        cat > "$service_app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>meatbox</string>
    <key>CFBundleIdentifier</key>
    <string>$PRODUCT_BUNDLE_IDENTIFIER.helper</string>
    <key>CFBundleName</key>
    <string>MeatboxHelper</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$build</string>
    <key>LSBackgroundOnly</key>
    <true/>
</dict>
</plist>
EOF
        if [ -n "$identity" ] && [ "$identity" != - ]; then
            case "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" in
            "Developer ID Application"*) timestamp="--timestamp" ;;
            esac
            codesign --force --options runtime $timestamp --sign "$identity" "$helper"
            cp "$profile" "$service_app/Contents/embedded.provisionprofile"
            entitlements="$DERIVED_FILE_DIR/MeatboxHelper.entitlements"
            cp "$SRCROOT/MeatboxMac/MeatboxHelper.entitlements" "$entitlements"
            /usr/libexec/PlistBuddy -c "Set :com.apple.application-identifier ${AppIdentifierPrefix}${PRODUCT_BUNDLE_IDENTIFIER}" "$entitlements"
            /usr/libexec/PlistBuddy -c "Set :com.apple.developer.team-identifier ${DEVELOPMENT_TEAM}" "$entitlements"
            /usr/libexec/PlistBuddy -c "Set :keychain-access-groups:0 ${AppIdentifierPrefix}com.meatbox.t3-delivery" "$entitlements"
            codesign --force --options runtime $timestamp --entitlements "$entitlements" \
                --sign "$identity" "$service_app"
        elif [ "$identity" = - ]; then
            codesign --force --sign - "$helper"
            codesign --force --sign - "$service_app"
        fi
        cp "$SRCROOT/MeatboxMac/LaunchAgents/Service.plist" "$plist"
        plutil -replace Label -string "$label" "$plist"
        exit 0
    fi
done
if [ -n "${MEATBOX_MAC_PROFILE_PATH:-}" ]; then
    echo "error: distribution needs a compatible target/release/meatbox" >&2
    exit 1
fi
