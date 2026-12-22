import Foundation

public extension SyncEngine {
    func synchronizeWithBackoff() async throws {
        var delay: Duration = .seconds(1)
        let reported: [URLError.Code] = [
            .cancelled, .userAuthenticationRequired, .serverCertificateUntrusted,
            .serverCertificateHasBadDate, .serverCertificateNotYetValid,
            .serverCertificateHasUnknownRoot, .secureConnectionFailed,
            .clientCertificateRejected, .clientCertificateRequired,
        ]
        while true {
            try Task.checkCancellation()
            do {
                try await synchronize()
                return
            } catch let error as URLError where !reported.contains(error.code) {
                try await Task.sleep(for: delay)
            } catch let InboxError.rejected(status, _) where status == 429 || status >= 500 {
                try await Task.sleep(for: delay)
            }
            delay *= 2
        }
    }
}
