import Foundation
import MeatboxCore
import Testing

struct PushEnvironmentTests {
    private func profile(_ value: String) -> Data {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>Name</key><string>Synthetic</string>
        <key>Entitlements</key><dict>
        <key>aps-environment</key><string>\(value)</string>
        </dict></dict></plist>
        """
        return Data([0x30, 0x82, 0x3C, 0x00]) + Data(plist.utf8) + Data([0xA0, 0x82, 0x00])
    }

    @Test func signedEntitlementSetsEnvironmentRegardlessOfBuild() {
        #expect(PushEnvironment(apsEnvironment: "development") == .sandbox)
        #expect(PushEnvironment(apsEnvironment: "production") == .production)
        #expect(PushEnvironment(apsEnvironment: "staging") == nil)
    }

    @Test func embeddedProfileEntitlementSetsEnvironment() {
        #expect(PushEnvironment(provisioningProfile: profile("development")) == .sandbox)
        #expect(PushEnvironment(provisioningProfile: profile("production")) == .production)
        #expect(PushEnvironment(provisioningProfile: Data("no plist".utf8)) == nil)
    }
}
