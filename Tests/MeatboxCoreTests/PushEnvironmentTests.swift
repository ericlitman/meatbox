import MeatboxCore
import Testing

struct PushEnvironmentTests {
    @Test func signedEntitlementSetsEnvironmentRegardlessOfBuild() {
        #expect(PushEnvironment(apsEnvironment: "development") == .sandbox)
        #expect(PushEnvironment(apsEnvironment: "production") == .production)
        #expect(PushEnvironment(apsEnvironment: "staging") == nil)
    }
}
