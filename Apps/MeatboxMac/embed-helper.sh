set -eu
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helper="$contents/Helpers/meatbox"
service_app="$contents/Helpers/MeatboxHelper.app"
agents="$contents/Library/LaunchAgents"
label="$PRODUCT_BUNDLE_IDENTIFIER.service"
plist="$agents/$label.plist"
rm -rf "$helper" "$service_app" "$plist"
for built in "$SRCROOT/../target/release/meatbox" "$SRCROOT/../target/debug/meatbox"; do
    if [ -x "$built" ] && "$built" serve --check --exit-on-stdin-eof >/dev/null 2>&1 &&
        "$built" local initialize --help >/dev/null 2>&1; then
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
    <string>$PRODUCT_BUNDLE_IDENTIFIER</string>
    <key>CFBundleName</key>
    <string>MeatboxHelper</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MARKETING_VERSION:-0.1.0}</string>
    <key>CFBundleVersion</key>
    <string>${CURRENT_PROJECT_VERSION:-1}</string>
    <key>LSBackgroundOnly</key>
    <true/>
</dict>
</plist>
EOF
        identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
        if [ -n "$identity" ] && [ "$identity" != - ]; then
            timestamp=""
            case "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" in
            "Developer ID Application"*) timestamp="--timestamp" ;;
            esac
            codesign --force --options runtime $timestamp --sign "$identity" "$helper"
            profile="$contents/embedded.provisionprofile"
            if [ -f "$profile" ] && [ -n "${AppIdentifierPrefix:-}" ] && [ -n "${DEVELOPMENT_TEAM:-}" ]; then
                cp "$profile" "$service_app/Contents/embedded.provisionprofile"
                entitlements="$DERIVED_FILE_DIR/MeatboxHelper.entitlements"
                cp "$SRCROOT/MeatboxMac/MeatboxHelper.entitlements" "$entitlements"
                /usr/libexec/PlistBuddy -c "Set :com.apple.application-identifier ${AppIdentifierPrefix}${PRODUCT_BUNDLE_IDENTIFIER}" "$entitlements"
                /usr/libexec/PlistBuddy -c "Set :com.apple.developer.team-identifier ${DEVELOPMENT_TEAM}" "$entitlements"
                /usr/libexec/PlistBuddy -c "Set :keychain-access-groups:0 ${AppIdentifierPrefix}com.meatbox.t3-delivery" "$entitlements"
                codesign --force --options runtime $timestamp --entitlements "$entitlements" \
                    --sign "$identity" "$service_app"
            else
                codesign --force --options runtime $timestamp --sign "$identity" "$service_app"
            fi
        fi
        cp "$SRCROOT/MeatboxMac/LaunchAgents/Service.plist" "$plist"
        plutil -replace Label -string "$label" "$plist"
        exit 0
    fi
done
