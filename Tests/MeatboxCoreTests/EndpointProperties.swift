import CryptoKit
import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

@Test func endpointMigrationSignatures() throws {
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
    let account = try AccountId("synthetic")
    let source = "https://origin.example.invalid"
    let endpoint = try #require(URL(string: source + ":443/"))
    let now = try Timestamp("2026-06-10T12:00:00Z").date
    try checkProperty(Gen.int(in: 1 ... 100_000), seed: 14, maxRuns: 12) { context, seed in
        for variant in 0 ... 9 {
            let move = try EndpointMigration(
                accountId: variant == 2 ? AccountId("other") : account,
                fromEndpoint: variant == 3 ? source + "/other" : source,
                toEndpoint: variant == 6 ? "http://next.example.invalid" :
                    "https://next.example.invalid",
                issuedAt: variant == 4 ? "2026-06-10T12:05:01Z" : "2026-06-10T12:05:00Z",
                expiresAt: variant == 5 ? "2026-06-10T12:00:00Z" : "2026-06-10T12:10:00Z",
                seq: UInt64(seed)
            )
            var body = try Data(JSONValue(encoding: move).canonicalJSON().utf8)
            if variant == 8 {
                body.append(32)
            }
            let prefix = variant == 9 ? "" : "meatbox-endpoint-migration-v1\n"
            var signature = try key.signature(for: Data(prefix.utf8) + body)
            if variant == 1 {
                signature[seed % 64] ^= 1
            }
            let header = body.base64URL + "." + signature.base64URL
            let last = UInt64(variant == 7 ? seed : seed - 1)
            let result = try? EndpointMigration.verify(
                header,
                publicKey: key.publicKey.rawRepresentation,
                account: account,
                current: (endpoint, last),
                now: now
            )
            try context.assert((result != nil) == (variant == 0))
        }
    }
}
