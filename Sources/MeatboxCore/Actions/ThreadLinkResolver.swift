import Foundation

public struct ThreadLinkResolver: Sendable {
    public let portableCopyURL: URL
    public let openCandidates: [URL]

    public init(_ url: URL) {
        let prefix = "t3-thread://v2/"
        let link = url.absoluteString
        guard link.hasPrefix(prefix) else {
            portableCopyURL = url
            openCandidates = [url]
            return
        }
        let path = link.dropFirst(prefix.count)
        let hosted = URL(string: "https://app.t3.codes/threads/" + path)
        let native = URL(string: "t3code://threads/" + path)
        portableCopyURL = hosted ?? url
        openCandidates = [native, hosted].compactMap(\.self)
    }

    @MainActor
    public func open(with opener: (URL, @escaping @Sendable (Bool) -> Void) -> Void) async -> Bool {
        for url in openCandidates {
            let accepted = await withCheckedContinuation { continuation in
                opener(url) { continuation.resume(returning: $0) }
            }
            if accepted {
                return true
            }
        }
        return false
    }
}
