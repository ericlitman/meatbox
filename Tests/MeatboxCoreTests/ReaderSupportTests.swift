import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

@Test func appLinkFollowsContractValidation() throws {
    let row = try fixture("build-check.json", as: [JSONValue].self)[0]
    guard case var .object(interaction) = row["request"]?["interaction"] else {
        throw ContractError.invalid("interaction")
    }
    let links = [
        ("https://testflight.apple.com/join/a", true), ("ITMS-BETA://beta.apple.com/a", true),
        ("https://user:pass@example.org", false), ("https://a@b@example.org", false),
        ("http://example.org", false), ("ftp://example.org", false),
        ("https://example.org:", false), ("https://", false),
    ]
    for (link, valid) in links {
        interaction["appLinkUrl"] = .string(link)
        let spec = try JSONDecoder().decode(BuildCheckSpec.self,
                                            from: JSONEncoder().encode(interaction))
        #expect(spec.appLink?.absoluteString == (valid ? link : nil), "\(link)")
    }
}

@Test func textPreviewStopsAtUTF8Boundary() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(component: "note.txt")
    let text = "ab\u{1F600}e\u{301}"
    try Data(text.utf8).write(to: file)
    for limit in 0 ... text.utf8.count + 1 {
        let preview = try #require(try TextPreview(contentsOf: file, byteLimit: limit))
        #expect(preview.truncated == (limit < text.utf8.count))
        #expect(text.utf8.starts(with: preview.text.utf8))
        #expect(preview.text.utf8.count > limit - 4)
    }
    try Data([0x61, 0xFF, 0x62]).write(to: file)
    #expect(try TextPreview(contentsOf: file) == nil)
}

@Test func textPreviewAcceptsExtremeLimits() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(component: "note.txt")
    try Data("abc".utf8).write(to: file)
    let whole = try #require(try TextPreview(contentsOf: file, byteLimit: .max))
    #expect(whole.text == "abc" && !whole.truncated)
    for limit in [-1, Int.min] {
        #expect(throws: InboxError.invalidMedia) { try TextPreview(
            contentsOf: file,
            byteLimit: limit
        ) }
    }
}

func note(_ key: String, _ digest: ContentDigest, _ text: String) -> ItemDraft {
    ItemDraft(itemId: key, attachmentDigest: digest, note: text, pins: [], viewport: nil,
              playheadMs: nil, ratingDraft: nil)
}

@Test func rateRecoveryMatchesItemAndDigest() throws {
    let request = try mixedRequests()[6]
    guard case let .rate(spec) = request.interaction else { throw ContractError.invalid("rate") }
    let (first, replaced, broken) = (spec.items[0], spec.items[1], spec.items[2])
    let whole = request.revision.contentDigest
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = [
        note("rating:\(first.id)", first.attachmentDigest, "#\(spec.scale[0].id)"),
        note("rating:\(replaced.id)", first.attachmentDigest, "#\(spec.scale[1].id)"),
        note("rating:\(broken.id)", broken.attachmentDigest, "broken"),
        note("reason:\(broken.id)", broken.attachmentDigest, "Clipped audio"),
        note("earlyStop", whole, "yes"),
        note("feedback", whole, "Too quiet overall"),
    ]
    #expect(request.recoveryLines(saved) == [
        "Sample 1 · \(spec.scale[0].label)",
        "Sample 3 · Broken · Clipped audio",
        "Stopped early · Too quiet overall",
    ])
}

@Test func rankRecoveryShowsPositionsOnlyForTheSameRevision() throws {
    let request = try mixedRequests()[5]
    guard case let .rank(spec) = request.interaction else { throw ContractError.invalid("rank") }
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let whole = request.revision.contentDigest
    let (ordered, broken) = (spec.sets[0], spec.sets[1])
    let order = try JSONValue(encoding: ordered.variants.reversed().map(\.id)).canonicalJSON()
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = [
        note("rank:\(ordered.id)", whole, order),
        note("broken:\(broken.id)", whole, "yes"),
        note("reason:\(broken.id)", whole, "Silent clip"),
        note("feedback", whole, "Stopped at set 2"),
    ]
    let samples = ordered.variants.indices.reversed().map { "Sample \($0 + 1)" }
    #expect(request.recoveryLines(saved) == [
        "Set 1 · \(samples.joined(separator: ", "))",
        "Set 2 · Broken · Silent clip",
        "Feedback · Stopped at set 2",
    ])
    #expect(newer.recoveryLines(saved) == [
        "Previous set 1 · Ranked in revision 1",
        "Previous set 2 · Broken · Silent clip",
        "Feedback · Stopped at set 2",
    ])
    let open = try altered(newer, field: "interaction", key: "blind", value: .bool(false))
    #expect(open.recoveryLines(saved) == [
        "Previous set \(ordered.id) · "
            + ordered.variants.reversed().map(\.id).joined(separator: ", "),
        "Previous set \(broken.id) · Broken · Silent clip",
        "Feedback · Stopped at set 2",
    ])
    saved.items = [
        note("tie:\(ordered.id)", whole, "yes"),
        note("broken:removed", whole, "yes"),
        note("reason:removed", whole, "Old clip"),
    ]
    #expect(request.recoveryLines(saved) == ["Set 1 · No preference"])
    #expect(newer.recoveryLines(saved) == [
        "Previous set 1 · No preference", "Previous set 2 · Broken · Old clip",
    ])
}

@Test func rankRecoveryCompletesTheAutomaticallyPlacedSample() throws {
    let request = try mixedRequests()[5]
    guard case let .rank(spec) = request.interaction else { throw ContractError.invalid("rank") }
    let variants = spec.sets[0].variants + spec.sets[1].variants.prefix(1)
    let set = try JSONValue.object([
        "id": .string(spec.sets[0].id),
        "variants": JSONValue(encoding: variants),
    ])
    let widened = try altered(request, field: "interaction", key: "sets", value: .array([set]))
    let whole = request.revision.contentDigest
    let picks = try JSONValue(encoding: [variants[0].id, variants[2].id]).canonicalJSON()
    var saved = DraftDocument(request: widened, updatedAt: request.revision.updatedAt)
    saved.items = [note("rank:\(spec.sets[0].id)", whole, picks)]
    #expect(widened.recoveryLines(saved) == ["Set 1 · Sample 1, Sample 2, Sample 3"])
}

@Test func olderRecoveryNamesSavedIdsInsteadOfCurrentLabels() throws {
    let requests = try mixedRequests()
    let (choice, subset, check) = (requests[0], requests[4], requests[7])
    guard case let .choice(choices) = choice.interaction,
          case let .subset(items) = subset.interaction,
          case let .buildCheck(checks) = check.interaction
    else { throw ContractError.invalid("interaction") }
    func newer(_ request: DecisionRequest) throws -> DecisionRequest {
        try altered(request, field: "revision", key: "revision", value: .number(2))
    }
    var picked = DraftDocument(request: choice, updatedAt: choice.revision.updatedAt)
    picked.selectedChoiceId = choices.choices[0].id
    #expect(try newer(choice).recoveryLines(picked) == ["Choice · \(choices.choices[0].id)"])
    var scoped = DraftDocument(request: subset, updatedAt: subset.revision.updatedAt)
    scoped.scopeExtensions = [items.items[0].id]
    #expect(try newer(subset).recoveryLines(scoped) == ["Recheck · \(items.items[0].id)"])
    let whole = check.revision.contentDigest
    let id = checks.checks[0].id
    var tested = DraftDocument(request: check, updatedAt: check.revision.updatedAt)
    tested.items = [note("check:\(id)", whole, "fail"), note("note:\(id)", whole, "Crashes")]
    #expect(check.recoveryLines(tested) == ["\(checks.checks[0].label) · Fail · Crashes"])
    #expect(try newer(check).recoveryLines(tested) == ["\(id) · Fail · Crashes"])
}

@Test func rateRecoveryKeepsUnlistedAndOlderScores() throws {
    let request = try mixedRequests()[6]
    guard case let .rate(spec) = request.interaction else { throw ContractError.invalid("rate") }
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let (first, second) = (spec.items[0], spec.items[1])
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = [
        note("rating:\(first.id)", first.attachmentDigest, "#\(spec.scale[0].id)"),
        note("rating:\(second.id)", second.attachmentDigest, "#retired"),
    ]
    #expect(request.recoveryLines(saved) == [
        "Sample 1 · \(spec.scale[0].label)", "Sample 2 · Score · retired",
    ])
    #expect(newer.recoveryLines(saved) == [
        "Sample 1 · Score · \(spec.scale[0].id)", "Sample 2 · Score · retired",
    ])
}

@Test func subsetRecoveryNamesSavedItems() throws {
    let request = try mixedRequests()[4]
    guard case let .subset(spec) = request.interaction else {
        throw ContractError.invalid("subset")
    }
    let item = spec.items[0]
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.scopeExtensions = [item.id, "removed"]
    #expect(request.recoveryLines(saved) == [
        "Recheck · \(item.paths.joined(separator: ", "))", "Recheck · removed",
    ])
}

@Test func recoverySummarizesWithoutRawKeys() throws {
    let request = try mixedRequests()[7]
    guard case let .buildCheck(spec) = request.interaction else {
        throw ContractError.invalid("build check")
    }
    let whole = request.revision.contentDigest
    let check = spec.checks[0]
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.generalNote = "Private"
    saved.askBackDraft = "Which build?"
    saved.items = [
        note("observedBuild", whole, "42"),
        note("check:\(check.id)", whole, "fail"),
        note("note:\(check.id)", whole, "Crashes on launch"),
        note("disposition", whole, "needsChanges"),
        note(DraftDocument.askBackAnchors, whole, "[]"),
    ]
    let lines = request.recoveryLines(saved)
    #expect(lines == [
        "Note · Private", "Question · Which build?", "Build tested · 42",
        "\(check.label) · Fail · Crashes on launch", "Verdict · Needs changes",
    ])
}

@Test func olderRevisionsKeepConflictBranches() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.generalNote = "server"
    var branch = draft
    branch.generalNote = "mine"
    try store.receive(RemoteDraft(draftVersion: 1, draft: draft,
                                  conflictBranches: [DraftBranch(branchId: "b1", draft: branch)]))
    let older = try store.older(id, than: 2)
    #expect(older.map(\.draft.baseRevision) == [1])
    #expect(older.first?.conflictBranches.map(\.branchId) == ["b1"])
    #expect(older.first?.conflictBranches.first?.draft.generalNote == "mine")
}

@Test func typedExportsCountTowardAttachmentBudget() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let bodies = ["one!", "two!"]
    let digests = bodies.map { SHA256.hash(data: Data($0.utf8)).hex }
    let server = try RoutingServer { line in
        guard let index = digests.firstIndex(where: { line.contains($0) }) else { return nil }
        return "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n"
            + "X-Meatbox-Account-Id: synthetic\r\n\r\n\(bodies[index])"
    }
    let transport = try await server.transport(root: root)
    let attachments = try AttachmentStore(transport: transport, byteLimit: 4)
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let exports = account.directory.appending(path: "exports")
    var opened: [URL] = []
    for (index, digest) in digests.enumerated() {
        let attachment = try JSONDecoder().decode(Attachment.self, from: JSONEncoder().encode(
            JSONValue.object([
                "id": .string("note\(index)"), "mediaType": .string("text/plain"),
                "label": .string("Note \(index)"), "accessibleDescription": .string("Note"),
                "blindSafe": .bool(true),
                "availability": .object([
                    "kind": .string("present"), "digest": .string("sha256:" + digest),
                    "byteSize": .number(4),
                ]),
            ])
        ))
        try await opened.append(attachments.typedFile(for: attachment, label: "Note \(index)"))
    }
    #expect(!FileManager.default.fileExists(atPath: exports.appending(component: digests[0]).path))
    #expect(try String(contentsOf: opened[1], encoding: .utf8) == "two!")
    let stored = try [account.directory.appending(path: "blobs"), exports].flatMap { folder in
        try FileManager.default.subpathsOfDirectory(atPath: folder.path)
            .compactMap { path -> Int? in
                let attributes = try FileManager.default
                    .attributesOfItem(atPath: folder.appending(path: path).path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
                return attributes[.systemFileNumber] as? Int
            }
    }
    #expect(Set(stored).count * 4 <= 4)
}

@Test func copiedExportStaysWithinAttachmentBudget() async throws {
    let body = "one!"
    let digest = SHA256.hash(data: Data(body.utf8)).hex
    let attachment = try JSONDecoder().decode(Attachment.self, from: JSONEncoder().encode(
        JSONValue.object([
            "id": .string("note"), "mediaType": .string("text/plain"),
            "label": .string("Note"), "accessibleDescription": .string("Note"),
            "blindSafe": .bool(true),
            "availability": .object([
                "kind": .string("present"), "digest": .string("sha256:" + digest),
                "byteSize": .number(4),
            ]),
        ])
    ))
    for limit: UInt64 in [4, 8] {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try RoutingServer { line in
            guard line.contains(digest) else { return nil }
            return "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n"
                + "X-Meatbox-Account-Id: synthetic\r\n\r\n\(body)"
        }
        let transport = try await server.transport(root: root)
        let attachments = try AttachmentStore(transport: transport, byteLimit: limit) { _, _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        if limit < 8 {
            await #expect(throws: InboxError.invalidMedia) {
                try await attachments.typedFile(for: attachment, label: "Note")
            }
        } else {
            let export = try await attachments.typedFile(for: attachment, label: "Note")
            #expect(try String(contentsOf: export, encoding: .utf8) == body)
        }
        let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
        let folders = [account.directory.appending(path: "blobs"),
                       account.directory.appending(path: "exports")]
        let sizes = try folders.flatMap { folder in
            try ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [])
                .compactMap { path -> UInt64? in
                    let attributes = try FileManager.default
                        .attributesOfItem(atPath: folder.appending(path: path).path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular
                    else { return nil }
                    return (attributes[.size] as? NSNumber)?.uint64Value
                }
        }
        #expect(sizes.reduce(0, +) <= limit, "limit \(limit)")
        #expect(sizes.count == (limit < 8 ? 1 : 2), "limit \(limit)")
    }
}

private func textAttachment(_ body: String) throws -> MeatboxCore.Attachment {
    let digest = SHA256.hash(data: Data(body.utf8)).hex
    return try JSONDecoder().decode(Attachment.self, from: JSONEncoder().encode(
        JSONValue.object([
            "id": .string("note\(body.utf8.count)"), "mediaType": .string("text/plain"),
            "label": .string("Note"), "accessibleDescription": .string("Note"),
            "blindSafe": .bool(true),
            "availability": .object([
                "kind": .string("present"), "digest": .string("sha256:" + digest),
                "byteSize": .number(Decimal(body.utf8.count)),
            ]),
        ])
    ))
}

@Test func infeasibleExportKeepsCachedFiles() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let bodies = ["ab", "cdefgh"]
    let server = try RoutingServer { line in
        bodies.first { line.contains(SHA256.hash(data: Data($0.utf8)).hex) }.map {
            "HTTP/1.1 200 OK\r\nContent-Length: \($0.utf8.count)\r\n"
                + "X-Meatbox-Account-Id: synthetic\r\n\r\n\($0)"
        }
    }
    let transport = try await server.transport(root: root)
    let attachments = try AttachmentStore(transport: transport, byteLimit: 8) { _, _ in
        throw CocoaError(.fileWriteNoPermission)
    }
    let (small, large) = try (textAttachment(bodies[0]), textAttachment(bodies[1]))
    guard case let .present(media) = small.availability else { throw InboxError.invalidMedia }
    let cached = try await attachments.file(for: media)
    await #expect(throws: InboxError.invalidMedia) {
        try await attachments.typedFile(for: large, label: "Note")
    }
    #expect(try String(contentsOf: cached, encoding: .utf8) == bodies[0])
}
