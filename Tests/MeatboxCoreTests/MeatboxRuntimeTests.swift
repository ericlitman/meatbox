import Foundation
import MeatboxCore
import Testing

@Test func decodesHealth() throws {
    let body = #"{"app":"Meatbox","schemaVersion":1,"endpoint":"http://127.0.0.1:7420"}"#
    let health = try JSONDecoder().decode(MeatboxRuntime.LocalHealth.self, from: Data(body.utf8))
    #expect(health.app == MeatboxRuntime.appName)
    #expect(health.schemaVersion == MeatboxRuntime.schemaVersion)
    #expect(health.endpoint == MeatboxRuntime.defaultEndpoint)
}
