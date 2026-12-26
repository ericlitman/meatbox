#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    struct ProjectSelectionTests {
        private func item(
            _ title: String, _ key: String, pinned: Bool = false, archived: Bool = false
        ) -> JSONValue {
            .object(["title": .string(title), "workspaceRoot": .string("work"),
                     "pinnedAt": pinned ? .string("2026-01-01") : .null,
                     "archivedAt": archived ? .string("2026-01-01") : .null,
                     "repositoryIdentity": .object(["canonicalKey": .string(key)])])
        }

        @Test(arguments: [false, true], ["scope", "all", "pinned", "clear"])
        func unavailableChoices(included: Bool, action: String) throws {
            let local = ["a": item("Atlas", "a", pinned: true), "b": item("Blue", "b")]
            let remote = ["other": item("Other", "offline"), "new": item("New", "new")]
            let saved: T3Selection = included ? .selected(["repo:offline", "repo:a"])
                : .all(excluding: ["repo:offline", "repo:b"])
            var selection = try ProjectSelection(inventory: ["home": local], rule: saved)
            switch action {
            case "all": selection.selectAll()
            case "pinned": selection.pinnedOnly()
            case "clear": selection.clear()
            default: break
            }
            #expect(selection.rule.includes("repo:offline") == included)
            let original = selection.scope
            selection.scope = original == .all ? .selected : .all
            let installed = selection.rule.instances(remote, host: "office")
            #expect(installed.includes("other") == included)
            #expect(installed.includes("new") == (selection.scope == .all))
            var reopened = try ProjectSelection(
                inventory: ["home": local], rule: selection.rule, knownIDs: selection.knownIDs
            )
            reopened.scope = original
            let reconnected = reopened.rule.instances(remote, host: "office")
            #expect(reconnected.includes("other") == included)
            #expect(reconnected.includes("new") == (original == .all))
            #expect(reopened.count == (action == "clear" ? 0 : action == "all" ? 2 : 1))
        }

        @Test(arguments: ["scope", "clear", "all", "pinned", "excluded"])
        func scopeAndFilters(action: String) throws {
            let local = ["a": item("Atlas", "a"), "b": item("Blue", "b"),
                         "fork": item("Atlas", "fork"), "old": item("Old", "old", archived: true)]
            let remote = ["other": item("Blue", "b", pinned: true)]
            var selection = try ProjectSelection(inventory: ["home": local, "office": remote])
            #expect(selection.projects.map(\.id) == ["repo:b", "repo:a", "repo:fork"])
            #expect(selection.archived == ["Old"])
            #expect(selection.summary == "All 3 projects · Future projects included")
            selection.toggle(selection.projects[0])
            #expect(selection.visible(query: " BLU ", pinned: true).map(\.name) == ["Blue"])
            #expect(selection.summary == "2 of 3 projects · 1 excluded")
            switch action {
            case "scope":
                selection.scope = .selected
                #expect(selection.summary == "2 projects · Selected only")
                selection.scope = .all
            case "clear": selection.clear()
            case "all":
                selection.clear()
                selection.selectAll()
            case "pinned": selection.pinnedOnly()
            default: break
            }
            let instances = selection.rule.instances(local, host: "home")
            let linked = selection.rule.instances(remote, host: "office")
            let blue = action == "pinned" || action == "all"
            let atlas = action != "clear" && action != "pinned"
            #expect(instances.includes("b") == blue)
            #expect(linked.includes("other") == blue)
            #expect(instances.includes("a") == atlas)
            #expect(instances.includes("fork") == atlas)
            #expect(selection.count == (blue ? 1 : 0) + (atlas ? 2 : 0))
            #expect(instances.includes("future") == (action == "scope" || action == "excluded"))
        }

        @Test(arguments: [false, true])
        func gainedCanonicalKey(selected: Bool) throws {
            let bare = ["a": JSONValue.object(["title": .string("Atlas"),
                                               "workspaceRoot": .string("work")])]
            let keyed = ["a": item("Atlas", "a")]
            var before = try ProjectSelection(inventory: ["home": bare])
            if selected {
                before.clear()
            }
            before.toggle(before.projects[0])
            #expect(before.rule.instances(keyed, host: "home").includes("a") == selected)
            var after = try ProjectSelection(inventory: ["home": keyed], rule: before.rule,
                                             knownIDs: before.knownIDs)
            #expect(after.checked(after.projects[0]) == selected)
            after.scope = selected ? .all : .selected
            #expect(after.rule.instances(keyed, host: "home").includes("a") == selected)
            after.scope = selected ? .selected : .all
            after.toggle(after.projects[0])
            #expect(after.checked(after.projects[0]) == !selected)
            #expect(after.rule.instances(keyed, host: "home").includes("a") == !selected)
        }

        @Test(arguments: [
            ("all", false, false, true), ("all", true, false, true),
            ("selected", false, false, false), ("selected", true, false, false),
            ("offline", false, false, true), ("selected", false, true, true),
            ("visible", true, false, true),
        ])
        func canInstall(rule: String, visible: Bool, installed: Bool, expected: Bool) throws {
            let saved: T3Selection = switch rule {
            case "all": .all(excluding: [])
            case "offline": .selected(["repo:offline"])
            case "visible": .selected(["repo:a"])
            default: .selected([])
            }
            let inventory = visible ? ["home": ["a": item("Atlas", "a")]] : [:]
            let selection = try ProjectSelection(inventory: inventory, rule: saved,
                                                 installed: installed)
            #expect(selection.canInstall == expected)
        }

        @Test(arguments: [
            ("/Users/a/work", "github.com/a/work", "github.com/a/work"),
            ("/home/b/work", "github.com/a/work", "github.com/a/work"),
            ("/Users/a/.t3/scratch", nil, "t3-no-project"),
            ("/home/a/.t3/scratch", nil, "t3-no-project"),
            ("/home/a/.t3/scratch/", nil, "t3-no-project"),
            ("/Users/a/.t3/scratch/sub", nil, nil),
            ("/Users/a/notes", nil, nil),
        ])
        func sharedKey(root: String, repository: String?, expected: String?) {
            let item = JSONValue.object([
                "title": .string("No project"), "workspaceRoot": .string(root),
                "repositoryIdentity": repository
                    .map { .object(["canonicalKey": .string($0)]) } ?? .null,
            ])
            #expect(T3ProjectSync.sharedKey(item) == expected)
        }
    }
#endif
