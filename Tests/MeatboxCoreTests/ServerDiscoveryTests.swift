import Foundation
@testable import MeatboxCore
import os
import Testing

private struct GateCase {
    let body: NotchGeometry.Body
    let choosing: Bool
    let preview: Bool
    let expected: Bool
}

private final class BrowseProbe: Sendable {
    struct State: Sendable {
        var starts = 0
        var terminations = 0
        var received: [[URL]] = []
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    private let browser = OSAllocatedUnfairLock<AsyncStream<[URL]>.Continuation?>(initialState: nil)
    let updated: AsyncStream<Void>
    let terminated: AsyncStream<Void>
    private let signalUpdate: AsyncStream<Void>.Continuation
    private let signalTermination: AsyncStream<Void>.Continuation

    init() {
        (updated, signalUpdate) = AsyncStream<Void>.makeStream()
        (terminated, signalTermination) = AsyncStream<Void>.makeStream()
    }

    func start(body: NotchGeometry.Body, choosing: Bool) -> Task<Void, Never> {
        Task {
            await ServerDiscovery.browseBonjour(
                body: body, choosingSetupServer: choosing, preview: false,
                stream: {
                    self.state.withLock { $0.starts += 1 }
                    return AsyncStream { continuation in
                        continuation.onTermination = { _ in
                            self.state.withLock { $0.terminations += 1 }
                            self.signalTermination.yield()
                        }
                        self.browser.withLock { $0 = continuation }
                    }
                },
                onUpdate: { received in
                    self.state.withLock { $0.received.append(received) }
                    self.signalUpdate.yield()
                }
            )
        }
    }

    func browse(_ endpoints: [URL]) {
        browser.withLock { $0 }?.yield(endpoints)
    }
}

@Test func bonjourDiscoveryGateMatchesSurfaceAndSetupStep() {
    let cases = [
        GateCase(body: .collapsed, choosing: true, preview: false, expected: false),
        GateCase(body: .collapsed, choosing: false, preview: false, expected: false),
        GateCase(body: .peek(.status), choosing: true, preview: false, expected: false),
        GateCase(body: .peek(.row), choosing: true, preview: false, expected: false),
        GateCase(body: .inbox, choosing: true, preview: false, expected: false),
        GateCase(body: .inbox, choosing: false, preview: false, expected: false),
        GateCase(body: .detail, choosing: true, preview: false, expected: false),
        GateCase(body: .wide, choosing: true, preview: false, expected: false),
        GateCase(body: .setup, choosing: false, preview: false, expected: false),
        GateCase(body: .setup, choosing: true, preview: false, expected: true),
        GateCase(body: .pairing(details: false), choosing: false, preview: false, expected: true),
        GateCase(body: .pairing(details: true), choosing: false, preview: false, expected: true),
        GateCase(body: .pairing(details: false), choosing: true, preview: true, expected: false),
        GateCase(body: .setup, choosing: true, preview: true, expected: false),
    ]
    for entry in cases {
        #expect(
            ServerDiscovery.shouldBrowseBonjour(
                body: entry.body, choosingSetupServer: entry.choosing, preview: entry.preview
            ) == entry.expected
        )
    }
}

@Test func bonjourBrowseSkipsInactiveStates() async {
    let starts = OSAllocatedUnfairLock(initialState: 0)
    let updates = OSAllocatedUnfairLock(initialState: 0)
    let inactive = [
        GateCase(body: .collapsed, choosing: true, preview: false, expected: false),
        GateCase(body: .peek(.status), choosing: false, preview: false, expected: false),
        GateCase(body: .inbox, choosing: false, preview: false, expected: false),
        GateCase(body: .detail, choosing: false, preview: false, expected: false),
        GateCase(body: .wide, choosing: false, preview: false, expected: false),
        GateCase(body: .setup, choosing: false, preview: false, expected: false),
        GateCase(body: .pairing(details: false), choosing: false, preview: true, expected: false),
        GateCase(body: .setup, choosing: true, preview: true, expected: false),
    ]
    for entry in inactive {
        await ServerDiscovery.browseBonjour(
            body: entry.body, choosingSetupServer: entry.choosing, preview: entry.preview,
            stream: {
                starts.withLock { $0 += 1 }
                return AsyncStream { $0.finish() }
            },
            onUpdate: { _ in updates.withLock { $0 += 1 } }
        )
    }
    #expect(starts.withLock { $0 } == 0)
    #expect(updates.withLock { $0 } == 0)
}

@Test func bonjourBrowseStartsCancelsAndReopens() async throws {
    let probe = BrowseProbe()
    var updates = probe.updated.makeAsyncIterator()
    var terminations = probe.terminated.makeAsyncIterator()
    let firstURL = try #require(URL(string: "https://first.example.invalid"))
    let secondURL = try #require(URL(string: "https://second.example.invalid"))

    let first = probe.start(body: .setup, choosing: true)
    _ = await updates.next()
    probe.browse([])
    probe.browse([firstURL])
    _ = await updates.next()
    probe.browse([firstURL])
    probe.browse([secondURL])
    _ = await updates.next()
    let afterFirst = probe.state.withLock { $0 }
    #expect(afterFirst.starts == 1)
    #expect(afterFirst.terminations == 0)
    #expect(afterFirst.received == [[], [firstURL], [secondURL]])

    first.cancel()
    _ = await terminations.next()
    await first.value
    #expect(probe.state.withLock { $0.terminations } == 1)

    let second = probe.start(body: .pairing(details: false), choosing: false)
    _ = await updates.next()
    probe.browse([secondURL])
    _ = await updates.next()
    let afterSecond = probe.state.withLock { $0 }
    #expect(afterSecond.starts == 2)
    #expect(afterSecond.terminations == 1)
    #expect(afterSecond.received == [[], [firstURL], [secondURL], [], [secondURL]])

    second.cancel()
    _ = await terminations.next()
    await second.value
    #expect(probe.state.withLock { $0.terminations } == 2)
}

@Test
func bonjourBrowseStopsWhileUpdateIsSuspended() async throws {
    let url = try #require(URL(string: "https://suspended.example.invalid"))
    let release = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
    let (suspended, signalSuspended) = AsyncStream<Void>.makeStream()
    let browse = Task {
        await ServerDiscovery.browseBonjour(
            body: .setup, choosingSetupServer: true, preview: false,
            stream: {
                AsyncStream { continuation in
                    continuation.onTermination = { _ in
                        release.withLock { held in
                            defer { held = nil }
                            return held
                        }?.resume()
                    }
                    continuation.yield([url])
                }
            },
            onUpdate: { endpoints in
                guard !endpoints.isEmpty else { return }
                await withCheckedContinuation { continuation in
                    release.withLock { $0 = continuation }
                    signalSuspended.yield()
                }
            }
        )
    }
    var updates = suspended.makeAsyncIterator()
    _ = await updates.next()
    browse.cancel()
    await browse.value
}

@Test
func bonjourBrowseStopsWhileDrainingFinishedStream() async throws {
    let url = try #require(URL(string: "https://finished.example.invalid"))
    let (hold, holding) = AsyncStream<Void>.makeStream()
    let (suspended, signalSuspended) = AsyncStream<Void>.makeStream()
    let browse = Task {
        await ServerDiscovery.browseBonjour(
            body: .setup, choosingSetupServer: true, preview: false,
            stream: {
                AsyncStream { continuation in
                    continuation.yield([url])
                    continuation.finish()
                }
            },
            onUpdate: { endpoints in
                guard !endpoints.isEmpty else { return }
                signalSuspended.yield()
                for await _ in hold {}
            }
        )
    }
    var updates = suspended.makeAsyncIterator()
    _ = await updates.next()
    browse.cancel()
    await browse.value
    holding.finish()
}
