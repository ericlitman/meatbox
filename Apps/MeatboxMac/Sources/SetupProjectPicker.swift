import MeatboxCore
import SwiftUI

struct SetupProjectPicker: View {
    @Bindable var surface: MacSurface
    @Bindable var session: SetupSession
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme
    @FocusState private var search: Bool
    @FocusState private var focus: String?
    @State private var hover: String?

    private var visible: [ProjectSelection.Project] {
        session.selection.visible(query: session.query, pinned: session.pinned)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !surface.constrained {
                controls.setupHeight()
            }
            ScrollView {
                VStack(spacing: 2) {
                    if surface.constrained {
                        controls
                    }
                    if visible.isEmpty {
                        Text("No matching projects").font(Appearance.section).padding()
                        Button("Clear filters") { session.query = ""; session.pinned = false }
                            .buttonStyle(ReaderButton(link: true))
                    }
                    ForEach(visible) { project in
                        row(project)
                    }
                }
                .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 6)
            }
            .scrollPosition($surface.projectScroll)
            .background { Color.clear.preference(key: SetupHeight.self, value: 348) }
            .onChange(of: session.query) { surface.projectScroll.scrollTo(edge: .top) }
            .onChange(of: session.pinned) { surface.projectScroll.scrollTo(edge: .top) }
            .onChange(of: surface.findProject) { search = true }
            .onChange(of: surface.restoreProject) {
                guard let id = surface.restoreProject else { return }
                Task { @MainActor in
                    await Task.yield()
                    focus = id
                    surface.restoreProject = nil
                }
            }
            .onChange(of: focus) {
                surface.focusedProject = focus
                if let focus {
                    surface.projectScroll.scrollTo(id: focus)
                }
            }
            .onMoveCommand { direction in
                guard !search, direction == .down || direction == .up else { return }
                let rows = visible
                let index = rows.firstIndex { $0.id == focus }
                let next = index.map { $0 + (direction == .down ? 1 : -1) } ?? 0
                if rows.indices.contains(next) {
                    focus = rows[next].id
                }
            }
            footer.setupHeight()
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 3) {
                segment("All projects", .all)
                segment("Selected only", .selected)
            }
            .padding(3)
            .onMoveCommand { direction in
                if direction == .left {
                    session.selection.scope = .all
                } else if direction == .right {
                    session.selection.scope = .selected
                }
            }
            .background(palette.well, in: .rect(cornerRadius: 10))
            .accessibilityRepresentation {
                Picker("Project scope", selection: $session.selection.scope) {
                    Text("All projects").tag(ProjectSelection.Scope.all)
                    Text("Selected only").tag(ProjectSelection.Scope.selected)
                }
                .labelsHidden().pickerStyle(.radioGroup)
            }
            TextField("Filter projects…", text: $session.query)
                .focused($search)
                .setupField(icon: "magnifyingglass", focused: search)
                .onKeyPress(.downArrow) {
                    focus = visible.first?.id
                    return .handled
                }
            ViewThatFits(in: .horizontal) {
                HStack { filters; Spacer(); actions }
                VStack { filters; actions }
            }
            .buttonStyle(.plain).font(Appearance.metadata)
        }
        .padding(.horizontal, 18).padding(.top, 11).padding(.bottom, 6)
    }

    private func segment(_ label: String, _ scope: ProjectSelection.Scope) -> some View {
        let active = session.selection.scope == scope
        let dark = palette.coloredStatus ? 0x24242B : 0x34343C
        let chosen = scheme == .dark ? Color(sRGB: dark) : .white
        return Button { session.selection.scope = scope } label: {
            Text(label)
                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? palette.text : palette.detail)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(active ? chosen : .clear)
                        .shadow(color: .black.opacity(0.13), radius: 3, y: 1)
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var filters: some View {
        HStack(spacing: 4) {
            ForEach([false, true], id: \.self) { pinned in
                let active = session.pinned == pinned
                Button { session.pinned = pinned } label: {
                    Text(pinned ? "Pinned" : "All")
                        .foregroundStyle(active ? Color.meatbox : palette.detail)
                        .padding(.horizontal, 9).frame(height: 24)
                        .background(active ? palette.selection : .clear, in: Capsule())
                }.accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 14) {
            Button("Select all") { session.selection.selectAll() }
            Button("Pinned only") { session.selection.pinnedOnly() }
            Button("Clear") { session.selection.clear() }
        }.foregroundStyle(palette.detail)
    }

    private func row(_ project: ProjectSelection.Project) -> some View {
        let checked = session.selection.checked(project)
        let shape = RoundedRectangle(cornerRadius: 9)
        return Toggle(isOn: Binding(
            get: { checked },
            set: { _ in session.selection.toggle(project) }
        )) {
            HStack(spacing: 9) {
                ProjectBadge(mark: project.mark, compact: true)
                    .opacity(checked ? 1 : 0.55).accessibilityHidden(true)
                Text(project.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                if project.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 11))
                        .foregroundStyle(palette.metadata).accessibilityLabel("Pinned")
                }
                Spacer()
                if !checked, session.selection.scope == .all {
                    Text("Excluded").font(.system(size: 11)).foregroundStyle(palette.detail)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(palette.well, in: .rect(cornerRadius: 6))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .toggleStyle(ProjectCheckbox()).focusable().focused($focus, equals: project.id)
        .focusEffectDisabled()
        .onKeyPress(.space) {
            session.selection.toggle(project)
            return .handled
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(hover == project.id ? palette.hover : .clear, in: shape)
        .overlay {
            if focus == project.id {
                shape.strokeBorder(Color.meatbox, lineWidth: 2)
            }
        }
        .onHover { hover = $0 ? project.id : nil }
        .id(project.id)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            ReaderDivider()
            DisclosureGroup(isExpanded: $session.skipped) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("No project (scratch)", systemImage: "lock")
                        ForEach(session.selection.archived.indices, id: \.self) { index in
                            Label(session.selection.archived[index], systemImage: "archivebox")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(100, CGFloat(session.selection.archived.count + 1) * 24))
            } label: {
                HStack(spacing: 5) {
                    Text("Skipped").font(Appearance.section)
                    Text("· No project (scratch), \(session.selection.archived.count) archived")
                        .foregroundStyle(palette.metadata)
                }
            }
            .font(Appearance.metadata).padding(.horizontal, 18).padding(.vertical, 8)
            ReaderDivider()
            if let problem = session.problem {
                Text(problem).font(Appearance.metadata)
            }
            HStack {
                let labels = session.selection.summaryLabels
                let detail = Text(" · \(labels.detail)").font(.system(size: 12.5))
                    .foregroundColor(palette.metadata)
                Text("\(Text(labels.main).font(Appearance.section))\(detail)")
                Spacer()
                Button("Install", action: session.install)
                    .buttonStyle(ReaderButton(primary: true))
                    .disabled(session.selection.count == 0)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 11)
        }
    }
}

private struct ProjectCheckbox: ToggleStyle {
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 9) {
                let box = RoundedRectangle(cornerRadius: 4.5)
                box.fill(configuration.isOn ? Color.meatbox : .clear)
                    .overlay {
                        if configuration.isOn {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(scheme == .dark ? Color(sRGB: 0x1A1530) : .white)
                        } else {
                            box.strokeBorder(palette.metadata, lineWidth: 1.5)
                        }
                    }
                    .frame(width: 15, height: 15)
                    .accessibilityHidden(true)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.checkbox)
        }
    }
}
