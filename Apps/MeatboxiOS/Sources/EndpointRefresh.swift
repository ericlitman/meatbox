import Foundation
import MeatboxCore

extension Timestamp {
    var instant: Date {
        Date(timeIntervalSince1970: Double(unixSeconds) + Double(nanoseconds) / 1_000_000_000)
    }
}

extension IOSAppCoordinator {
    func refreshEndpoint() async {
        guard let enrollment, let transport = sessions?.transport, let saved = accounts.first,
              await transport.endpoint != saved.endpoint,
              let export = try? await enrollment.export(transport),
              transport === sessions?.transport, export.account.id == saved.id else { return }
        approval.stop()
        replaceEndpoint(export.account)
        if !export.synchronized {
            error = "iCloud Keychain unavailable. Use Add Device to pair."
        }
    }
}
