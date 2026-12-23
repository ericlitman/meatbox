import TearPBT

@discardableResult
func checkAsyncProperty<Value: Sendable>(
    _ gen: Gen<Value>,
    seed: UInt64? = nil,
    maxRuns: Int? = nil,
    fileID: String = #fileID,
    function: String = #function,
    _ body: (PropertyContext, Value) async throws -> Void,
    isolation: isolated (any Actor)? = #isolation
) async throws -> PropertyReport {
    try await checkPropertyAsync(
        gen,
        seed: seed,
        maxRuns: maxRuns,
        suppressHealthChecks: [.tooSlow],
        fileID: fileID,
        function: function,
        body,
        isolation: isolation
    )
}
