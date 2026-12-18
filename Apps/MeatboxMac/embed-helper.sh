set -eu
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helper="$contents/Helpers/meatbox"
agents="$contents/Library/LaunchAgents"
label="$PRODUCT_BUNDLE_IDENTIFIER.service"
plist="$agents/$label.plist"
rm -f "$helper" "$plist"
for built in "$SRCROOT/../target/release/meatbox" "$SRCROOT/../target/debug/meatbox"; do
    if [ -x "$built" ] && "$built" serve --check --exit-on-stdin-eof >/dev/null 2>&1 &&
        "$built" local initialize --help >/dev/null 2>&1; then
        mkdir -p "$contents/Helpers" "$agents"
        mkdir -p "$contents/Resources/skills"
        ditto "$SRCROOT/../skills/meatbox" "$contents/Resources/skills/meatbox"
        install -m 755 "$built" "$helper"
        identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
        if [ -n "$identity" ] && [ "$identity" != - ]; then
            case "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" in
            "Developer ID Application"*)
                codesign --force --options runtime --timestamp --sign "$identity" "$helper"
                ;;
            *) codesign --force --options runtime --sign "$identity" "$helper" ;;
            esac
        fi
        cp "$SRCROOT/MeatboxMac/LaunchAgents/Service.plist" "$plist"
        plutil -replace Label -string "$label" "$plist"
        exit 0
    fi
done
