import MeatboxCore
import SwiftUI

struct ConversationLink: View {
    let request: DecisionRequest
    var prepare: () -> Bool = { true }
    var opened: () -> Void = {}
    @Environment(\.openURL) private var openURL
    @State private var failed: URL?

    var body: some View {
        if let url = InboxActionController.openSource(for: request) {
            Button {
                guard prepare() else { return }
                openURL(url) { accepted in
                    if accepted {
                        opened()
                    } else {
                        failed = url
                    }
                }
            } label: {
                Label("Talk it through", systemImage: "arrow.up.right")
            }.buttonStyle(.borderless)
            if failed == url {
                Button("Copy conversation link") { copy(url) }
            }
        }
    }
}

private func copy(_ url: URL) {
    #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    #else
        UIPasteboard.general.url = url
    #endif
}

struct ReceiptContent<EvidenceView: View>: View {
    let request: DecisionRequest
    let store: InboxStore
    let transport: HTTPInboxTransport?
    let files: AttachmentStore?
    let conversation: ConversationLink
    let change: () -> Void
    let replace: (RequestId) -> Void
    @ViewBuilder let evidence: (DecisionRequest, Attachment) -> EvidenceView
    @State private var revision: DecisionRequest?
    @State private var replacement: RequestId?
    @State private var lookupFailed = false
    @State private var saved: [RecoveredDraft] = []
    @State private var attempt = 0
    @State private var failure = false

    private struct LoadKey: Equatable {
        let attempt: Int
        let cursor: UInt64?
        let conflict: String?
        let request: DecisionRequest
    }

    private var detail: RequestDetailPresentation {
        RequestDetailPresentation(request, cache: store.cache, revision: revision)
    }

    var body: some View {
        let detail = detail
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    identity(detail)
                    summary(detail)
                    conversation
                    screenshots(detail)
                    if let original = detail.original {
                        let hasEvidence = !original.evidence.attachments.isEmpty
                        if hasEvidence, !detail.options.isEmpty {
                            HStack(spacing: 16) {
                                Button("Evidence") { proxy.scrollTo("evidence", anchor: .top) }
                                Button("Options") { proxy.scrollTo("options", anchor: .top) }
                            }.buttonStyle(.borderless)
                        }
                        history(detail)
                        options(detail)
                        attachments(original)
                    } else {
                        history(detail)
                    }
                    actions(detail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .textSelection(.enabled)
            }
        }
        .task(id: LoadKey(attempt: attempt, cursor: store.cache.cursor,
                          conflict: detail.conflict, request: request)) { await load(detail) }
    }

    @ViewBuilder private func identity(_ detail: RequestDetailPresentation) -> some View {
        Text(request.presentation.projectDisplay).font(.headline)
        Text("Received \(request.revision.receivedAt.date.formatted())")
            .font(.subheadline).foregroundStyle(.secondary)
        if detail.status != detail.delivery, detail.status != .unavailable {
            if detail.status.section == .answeredAndClosed {
                let time = detail.status == .expired ? request.revision.expiresAt ?? request
                    .revision.updatedAt
                    : request.revision.updatedAt
                Text("\(detail.status.rawValue) · \(time.date.formatted())")
            } else {
                Text(detail.status.rawValue)
            }
        }
        if let original = detail.original {
            Text(original.presentation.question).font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if let disclosure = detail.disclosure {
                Label(disclosure, systemImage: "info.circle")
            }
            lines(detail.overview)
            if let context = detail.context {
                Text(context).foregroundStyle(.secondary)
            }
            if let waits = detail.whatWaits {
                LabeledContent("Waiting on", value: waits)
            }
        } else {
            Text("Original options unavailable")
            Button("Retry") { attempt += 1 }
        }
    }

    private func summary(_ detail: RequestDetailPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(detail.heading).font(.headline).accessibilityAddTraits(.isHeader)
            lines(detail.facts)
            if let record = detail.record, let delivery = detail.delivery {
                Text("Saved \(record.answeredAt.date.formatted())").foregroundStyle(.secondary)
                Text(delivery.rawValue.replacingOccurrences(of: "Saved · ", with: ""))
            }
            if let conflict = detail.conflict {
                NotSentNotice(code: conflict)
            }
            ForEach(saved) { item in
                DisclosureGroup("Saved draft · Revision \(item.draft.baseRevision)") {
                    lines((item.request ?? request).recoveryLines(item.draft))
                }
            }
            if !detail.localFacts.isEmpty {
                Label("On this device", systemImage: "clock").font(.headline)
                lines(detail.localFacts)
            }
            if detail.status.needsRefresh || detail.delivery?.needsRefresh == true {
                Button("Refresh") {
                    Task {
                        do {
                            try await store.refresh()
                            failure = false
                        } catch { failure = true }
                    }
                }
                if failure {
                    Text("Couldn’t refresh. Try again when online.")
                }
            }
        }
    }

    @ViewBuilder private func screenshots(_ detail: RequestDetailPresentation) -> some View {
        if case let .buildCheck(value) = detail.record?.submission.answer {
            let ids = value.checks.flatMap(\.attachmentIds)
            ForEach(ids.indices, id: \.self) { index in
                if let digest = try? ContentDigest(ids[index].stringValue) {
                    ReceiptScreenshot(
                        digest: digest,
                        drafts: store.engine.drafts,
                        transport: transport
                    )
                    .id(digest)
                }
            }
        }
    }

    private func lines(_ lines: [String]) -> some View {
        ForEach(lines.indices, id: \.self) { index in Text(verbatim: lines[index]) }
    }

    private func history(_ detail: RequestDetailPresentation) -> some View {
        ForEach(detail.history.indices, id: \.self) { index in
            let item = detail.history[index]
            if item.reply != nil || detail.status != .reply {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.question.text).fontWeight(.medium)
                    if let reply = item.reply {
                        Text(reply.text)
                    }
                }
            }
        }
    }

    @ViewBuilder private func options(_ detail: RequestDetailPresentation) -> some View {
        if !detail.options.isEmpty {
            Text("Options").font(.headline).accessibilityAddTraits(.isHeader).id("options")
            ForEach(detail.options.indices, id: \.self) { index in
                let option = detail.options[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text(option.label).fontWeight(.semibold)
                    if option.selected {
                        Label(detail.record == nil ? "Selected on this device" : "Your choice",
                              systemImage: "checkmark")
                    }
                    Text(option.effect)
                    if let estimate = option.estimate {
                        Text(estimate).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func attachments(_ original: DecisionRequest) -> some View {
        let samples = original.receiptSamples
        if !original.evidence.attachments.isEmpty {
            Text("Evidence").font(.headline).accessibilityAddTraits(.isHeader).id("evidence")
        }
        ForEach(samples.indices, id: \.self) { index in
            let sample = samples[index]
            Text(sample.label).font(.headline)
            ReviewSample(item: sample.item, sample: original.sample(for: sample.item),
                         title: sample.label, store: files, session: nil, writable: false)
        }
        if !original.blinded {
            let ids = Set(samples.map(\.item.attachmentId))
            let items = original.evidence.attachments.filter { !ids.contains($0.id) }
            ForEach(items, id: \.contentKey) { item in
                if case let .choice(spec) = original.interaction {
                    ForEach(spec.choices.filter { $0.attachmentIds.contains(item.id) }, id: \.id) {
                        Text($0.label).font(.headline)
                    }
                }
                evidence(original, item).id(item.contentKey)
            }
        }
    }

    @ViewBuilder private func actions(_ detail: RequestDetailPresentation) -> some View {
        Divider()
        if detail.canChange {
            Button("Change answer", action: change).buttonStyle(.borderless)
        }
        if detail.status == .replaced, store.cache.requests[request.identity.requestId] == request {
            if lookupFailed {
                Button("Retry replacement") { attempt += 1 }
            } else if let replacement, store.cache.requests[replacement] != nil {
                Button("View replacement") { replace(replacement) }
            }
        }
        if let url = try? InboxActionController.copyLink(for: request) {
            Button("Copy request link") { copy(url) }.buttonStyle(.borderless)
        }
        ProjectMuteButton(store: store, project: request.identity.projectId)
    }

    private func load(_ detail: RequestDetailPresentation) async {
        if detail.original == nil {
            let result = try? await detail.loadOriginal(for: request, drafts: store.engine.drafts,
                                                        transport: transport)
            if !Task.isCancelled {
                revision = result
            }
        }
        saved = self.detail.savedDrafts(for: request, drafts: store.engine.drafts)
        guard detail.status == .replaced else { return }
        guard let transport else {
            replacement = nil
            lookupFailed = true
            return
        }
        do {
            let result = try await NotificationRouteResolver.replacement(
                for: request, cache: store.cache, transport: transport
            )
            if !Task.isCancelled {
                replacement = result?.identity.requestId
                lookupFailed = result == nil
            }
        } catch {
            if !Task.isCancelled {
                replacement = nil
                lookupFailed = true
            }
        }
    }
}

private struct ReceiptScreenshot: View {
    let digest: ContentDigest
    let drafts: DraftFileStore
    let transport: HTTPInboxTransport?
    @State private var image: Image?
    @State private var attempt = 0
    @State private var failed = false
    @State private var expanded = false

    var body: some View {
        Group {
            if let image {
                Button {
                    expanded.toggle()
                } label: {
                    image.resizable().scaledToFit()
                }
                .accessibilityLabel("Inspect screenshot")
                .sheet(isPresented: $expanded) {
                    ScrollView([.horizontal, .vertical]) { image }
                    Button("Done") { expanded = false }.padding()
                }
            } else if failed {
                Button("Retry screenshot") { attempt += 1 }
            } else {
                ProgressView("Loading screenshot")
            }
        }
        .task(id: attempt) {
            failed = false
            let local = try? drafts.screenshot(digest)
            let data: Data? = if let local {
                local
            } else if let transport, transport.accountId == drafts.account.accountId {
                try? await transport.submittedScreenshot(digest)
            } else {
                nil
            }
            guard !Task.isCancelled else { return }
            #if os(macOS)
                image = data.flatMap { NSImage(data: $0) }.map { Image(nsImage: $0) }
            #else
                image = data.flatMap { UIImage(data: $0) }.map { Image(uiImage: $0) }
            #endif
            failed = image == nil
        }
    }
}
