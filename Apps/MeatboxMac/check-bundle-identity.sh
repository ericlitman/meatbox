set -eu
app=$1
plist="$app/Contents/Info.plist"
resources="$app/Contents/Resources"
value() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true
}
id=$(value CFBundleIdentifier "$plist")
icon=$(value CFBundleIconFile "$plist")
if [ -z "$id" ] || [ -z "$icon" ] || [ -z "$(value CFBundleIconName "$plist")" ]; then
    echo "error: $plist needs CFBundleIdentifier, CFBundleIconFile and CFBundleIconName" >&2
    exit 1
fi
for file in "$resources/${icon%.icns}.icns" "$resources/Assets.car"; do
    if [ ! -s "$file" ]; then
        echo "error: missing or empty $file" >&2
        exit 1
    fi
done
find "$app/Contents" -mindepth 2 -name Info.plist | while IFS= read -r nested; do
    if [ "$(value CFBundleIdentifier "$nested")" = "$id" ]; then
        echo "error: $nested shares CFBundleIdentifier $id with $plist" >&2
        exit 1
    fi
done
