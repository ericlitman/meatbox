import Foundation

struct SurfaceReview {
    let surface: UUID
    let requestId: RequestId
}

public extension NotificationController {
    func setActiveReview(_ requestId: RequestId?, surface: UUID) async {
        guard activeAccountId != nil else { return }
        reviews.removeAll { $0.surface == surface }
        if let requestId {
            reviews.append(SurfaceReview(surface: surface, requestId: requestId))
        }
        await assertReview()
    }

    func readerDismissed(surface: UUID) async {
        await setActiveReview(nil, surface: surface)
    }

    func suspendReview() async {
        reviewSuspended = true
        await assertReview()
    }

    func resumeReview() async {
        reviewSuspended = false
        await assertReview()
    }

    private func assertReview() async {
        guard activeAccountId != nil else { return }
        let requestId = reviewSuspended ? nil : reviews.last?.requestId
        renewal?.cancel()
        renewal = requestId.map { renew($0) }
        await sendLease(requestId)
    }

    private func renew(_ requestId: RequestId) -> Task<Void, Never> {
        let interval = leaseRenewal
        return Task { [weak self] in
            while await (try? Task.sleep(for: interval)) != nil {
                guard let self, !Task.isCancelled else { return }
                await sendLease(requestId)
            }
        }
    }
}

extension NotificationController {
    func sendLease(_ requestId: RequestId?) async {
        guard activeAccountId != nil else { return }
        state.review = requestId.map { ActiveReview(requestId: $0,
                                                    expiresAt: Date().addingTimeInterval(120)) }
        await serialize {
            guard self.activeAccountId != nil else { return }
            try? await self.transport.setActiveReview(requestId, ttlSeconds: 120)
        }
    }
}
