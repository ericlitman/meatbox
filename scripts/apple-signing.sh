#!/bin/sh
set -eu
umask 077

case "$1" in
version)
    python3 - <<'PY'
import os, re

identifiers = r"[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*"
prerelease = False
if os.environ["GITHUB_EVENT_NAME"] == "push":
    tag = os.environ["GITHUB_REF_NAME"]
    match = re.fullmatch(rf"v([0-9]+\.[0-9]+\.[0-9]+)(-{identifiers})?(\+{identifiers})?", tag)
    if not match:
        raise SystemExit("Expected vMAJOR.MINOR.PATCH[-prerelease][+build]")
    version = match[1]
    prerelease = match[2] is not None
else:
    version = os.getenv("INPUT_VERSION")
    if not version:
        import tomllib
        with open("Cargo.toml", "rb") as cargo:
            version = tomllib.load(cargo)["workspace"]["package"]["version"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise SystemExit("Expected MAJOR.MINOR.PATCH")
print(f"MARKETING_VERSION={version}")
print(f"PRERELEASE={str(prerelease).lower()}")
print(f"CURRENT_PROJECT_VERSION={os.environ['GITHUB_RUN_NUMBER']}")
if os.environ["GITHUB_EVENT_NAME"] == "push":
    print(f"RELEASE_TAG={os.environ['GITHUB_REF_NAME']}")
else:
    print(f"RELEASE_TAG=v{version}-pre.{os.environ['GITHUB_RUN_ID']}.{os.environ['GITHUB_RUN_ATTEMPT']}")
PY
    ;;
verify-appcast)
    appcast=$2
    dmg=$3
    public_key=$4
    expected_url=$5
    expected_link=$6
    expected_build=$7
    expected_marketing=$8
    swift - "$appcast" "$dmg" "$public_key" "$expected_url" "$expected_link" \
        "$expected_build" "$expected_marketing" <<'SWIFT'
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 8 else { fatalError("verify-appcast expects seven arguments") }
final class AppcastParser: NSObject, XMLParserDelegate {
    var items = 0
    var version = ""
    var marketingVersion = ""
    var link = ""
    var url = ""
    var length = ""
    var signature = ""
    var currentElement = ""
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName: String?, attributes attributeDict: [String : String] = [:]) {
        currentElement = elementName
        if elementName == "item" { items += 1 }
        guard elementName == "enclosure" else { return }
        if let value = attributeDict["sparkle:version"] { version = value }
        if let value = attributeDict["sparkle:shortVersionString"] { marketingVersion = value }
        url = attributeDict["url"] ?? ""
        length = attributeDict["length"] ?? ""
        signature = attributeDict["sparkle:edSignature"] ?? ""
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        switch currentElement {
        case "link": link += string
        case "sparkle:version": version += string
        case "sparkle:shortVersionString": marketingVersion += string
        default: break
        }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName: String?) { currentElement = "" }
}
let parser = AppcastParser()
let xmlData = try Data(contentsOf: URL(fileURLWithPath: args[1]))
let xmlParser = XMLParser(data: xmlData)
xmlParser.delegate = parser
guard xmlParser.parse(), parser.items == 1 else { fatalError("expected one appcast item") }
let dmg = try Data(contentsOf: URL(fileURLWithPath: args[2]))
let expectedLength = String(dmg.count)
guard parser.version == args[6], parser.marketingVersion == args[7],
      parser.url == args[4], parser.length == expectedLength,
      parser.link.trimmingCharacters(in: .whitespacesAndNewlines) == args[5]
else { fatalError("appcast metadata does not match expected release") }
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[3])!)
let signature = try Data(base64Encoded: parser.signature)!
guard key.isValidSignature(signature, for: dmg) else { fatalError("invalid DMG signature") }
SWIFT
    ;;
setup-keychain)
    state=$2
    mkdir -p "$state"
    keychain="$state/signing.keychain-db"
    password=$(openssl rand -hex 32)
    printenv "$3" > "$state/certificate.b64"
    base64 -D -i "$state/certificate.b64" -o "$state/certificate.p12"
    passphrase=$(printenv "$4")
    security list-keychains -d user > "$state/search-list"
    printf '%s\n' "$keychain" > "$state/keychain"
    security create-keychain -p "$password" "$keychain"
    security set-keychain-settings "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    security list-keychains -d user -s "$keychain"
    security import "$state/certificate.p12" -k "$keychain" -P "$passphrase" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
    identities=$(security find-identity -v -p codesigning "$keychain")
    case "$identities" in
        *"$5"*) ;;
        *) echo "Missing signing identity: $5" >&2; exit 1 ;;
    esac
    ;;
install-profile)
    state=$2
    mkdir -p "$state"
    base64 -D -i "$3" -o "$state/profile"
    security cms -D -i "$state/profile" -o "$state/profile.plist"
    python3 - "$state" "$4" "$5" "$6" "$7" "${8:-}" <<'PY'
import datetime, plistlib, shutil, sys
from pathlib import Path
from uuid import UUID

state, team, bundle, apns, extension, app_group = sys.argv[1:]
state = Path(state)
profile = plistlib.loads((state / "profile.plist").read_bytes())
if team not in profile["TeamIdentifier"]:
    raise SystemExit("Wrong provisioning team")
if profile["ExpirationDate"] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None):
    raise SystemExit("Expired provisioning profile")
prefix = profile["ApplicationIdentifierPrefix"][0] + "."
entitlements = profile["Entitlements"]
mac = extension == "provisionprofile"
identifier = "com.apple.application-identifier" if mac else "application-identifier"
push = "com.apple.developer.aps-environment" if mac else "aps-environment"
if entitlements.get(identifier) != prefix + bundle:
    raise SystemExit("Wrong provisioning app identifier")
if app_group and app_group not in entitlements.get("com.apple.security.application-groups", []):
    raise SystemExit("Missing provisioning App Group")
if apns != "none":
    if entitlements.get(push) != apns:
        raise SystemExit("Wrong provisioning APNs environment")
    domains = entitlements.get("com.apple.developer.associated-domains")
    if domains != "*" and not (
        isinstance(domains, list) and ("*" in domains or "applinks:meatbox.app" in domains)
    ):
        raise SystemExit("Missing provisioning Associated Domains entitlement")
uuid = profile["UUID"]
name = profile["Name"]
if str(UUID(uuid)) != uuid.lower() or not name or name.splitlines() != [name]:
    raise SystemExit("Invalid profile UUID or name")
with (state / "installed").open("a") as paths:
    for folder in ("MobileDevice", "Developer/Xcode/UserData"):
        directory = Path.home() / "Library" / folder / "Provisioning Profiles"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / f"{uuid}.{extension}"
        print(path, file=paths, flush=True)
        shutil.copyfile(state / "profile", path)
print(f"UUID={uuid}")
print(f"NAME={name}")
print(f"APP_ID_PREFIX={prefix}")
print(f"INSTALLED_PATH={path}")
PY
    ;;
cleanup)
    python3 - "$2" <<'PY'
import os, shlex, subprocess, sys
from pathlib import Path

state = Path(sys.argv[1])
if "RUNNER_TEMP" in os.environ:
    (Path(os.environ["RUNNER_TEMP"]) / "AuthKey.p8").unlink(missing_ok=True)
for file in ("certificate.b64", "certificate.p12", "profile", "profile.plist",
             "app.b64", "widgets.b64", "notification-service.b64", "mac.b64"):
    (state / file).unlink(missing_ok=True)
if (state / "installed").exists():
    for path in (state / "installed").read_text().splitlines():
        Path(path).unlink(missing_ok=True)
if (state / "keychain").exists():
    previous = shlex.split((state / "search-list").read_text())
    subprocess.run(["security", "list-keychains", "-d", "user", "-s", *previous], check=True)
    keychain = (state / "keychain").read_text().strip()
    if Path(keychain).exists():
        subprocess.run(["security", "delete-keychain", keychain], check=True)
for file in ("installed", "keychain", "search-list"):
    (state / file).unlink(missing_ok=True)
if state.exists() and not any(state.iterdir()):
    state.rmdir()
PY
    ;;
*) exit 2 ;;
esac
