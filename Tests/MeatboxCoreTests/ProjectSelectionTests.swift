#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    struct ProjectSelectionTests {
        private func item(
            _ title: String, _ key: String, pinned: Bool = false, path: String = "work",
            archived: Bool = false
        ) -> JSONValue {
            .object(["title": .string(title), "workspaceRoot": .string(path),
                     "pinnedAt": pinned ? .string("2026-01-01") : .null,
                     "archivedAt": archived ? .string("2026-01-01") : .null,
                     "repositoryIdentity": .object(["canonicalKey": .string(key)])])
        }

        @Test(arguments: ["scope", "clear", "all", "pinned", "excluded"])
        func scopeAndFilters(action: String) throws {
            let home = URL.temporaryDirectory
            let local = ["a": item("Atlas", "a"), "b": item("Blue", "b"),
                         "fork": item("Atlas", "fork"), "old": item("Old", "old", archived: true),
                         "scratch": item(
                             "Scratch",
                             "scratch",
                             path: home.appending(path: "scratch").path
                         )]
            let remote = ["other": item("Blue", "b", pinned: true)]
            var selection = try ProjectSelection(inventory: ["home": local, "office": remote],
                                                 local: "home", home: home)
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
    }
#endif
