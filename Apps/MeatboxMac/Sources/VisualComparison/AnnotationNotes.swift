import MeatboxCore
import SwiftUI

struct NoteEditor: View {
    let review: VisualReview
    let displayed: [VisualFrame]
    @FocusState private var editing: VisualAnnotationStore.Editor?

    var body: some View {
        if let editor = review.annotations.editor, review.edits(displayed) {
            HStack {
                TextField(placeholder(editor), text: Binding(
                    get: { review.annotations.text(for: editor) },
                    set: { review.annotations.setNote($0) }
                ), axis: .vertical)
                    .returnAddsLine()
                    .textFieldStyle(.roundedBorder)
                    .disabled(!review.editable)
                    .focused($editing, equals: editor)
                    .onChange(of: review.noteRequests, initial: true) {
                        // SwiftUI on macOS drops focus requested in the update that adds the field.
                        DispatchQueue.main.async { editing = editor }
                    }
                Button("Done") { review.annotations.endNoteEdit() }
            }
            .id(editor)
        }
    }

    private func placeholder(_ editor: VisualAnnotationStore.Editor) -> String {
        switch editor {
        case .mark: "Describe the change"
        case .pin, .candidate: "Pin note"
        }
    }
}

struct MarkList: View {
    let review: VisualReview

    var body: some View {
        let marks = review.annotations.marks
        if review.isBeforeAfter, !marks.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(marks, id: \.number) { mark in
                    HStack {
                        Button { review.focus(mark: mark) } label: {
                            Label(title(mark), systemImage: "pencil")
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minHeight: Appearance.target)
                        }.buttonStyle(ReaderButton(link: true))
                        Button("Remove", role: .destructive) {
                            review.annotations.removeMark(mark.number)
                        }
                        .accessibilityLabel("Remove mark \(mark.number)")
                    }
                }
            }
            .disabled(!review.editable)
        }
    }

    private func title(_ mark: ImageMark) -> String {
        let note = mark.note.isBlank ? "Add note" : mark.note
        return "\(mark.number) · \(review.place(for: mark)) · \(note)"
    }
}

struct SendMarks: View {
    let review: VisualReview

    var body: some View {
        let marks = review.annotations.marks
        if review.isBeforeAfter, review.acceptsMarks, !marks.isEmpty {
            let ready = !marks.contains(where: \.note.isBlank)
            HStack {
                Button("Send \(marks.count) \(marks.count == 1 ? "change" : "changes")") {
                    review.tool = nil
                    review.annotations.endNoteEdit()
                    review.inspecting = false
                    review.outgoing = AskBackComposerModel(text: "", marks: marks)
                }
                .buttonStyle(ReaderButton(primary: true, height: Appearance.target))
                .disabled(!ready)
                if !ready {
                    Text("Add a note to each mark to send").font(Appearance.metadata)
                }
            }
            .disabled(!review.editable)
        }
    }
}
