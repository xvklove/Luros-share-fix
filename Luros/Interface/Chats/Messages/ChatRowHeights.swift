import Foundation
import MarkdownView

/// The height a message's markdown document takes at a width, kept for as
/// long as its text and width hold.
///
/// Sizing may run before mounting a row, and the displayed document may
/// trail the stream. Share parsed snapshots, and store a visible height only
/// under the snapshot actually drawn.
@MainActor
enum ChatRowHeights {
    private struct Measurement {
        let text: String
        let width: CGFloat
        let height: CGFloat
    }

    private static var heights: [UUID: Measurement] = [:]
    /// Past this many the table starts again: it holds a screen's worth of
    /// rows and the few being measured for the next one.
    private static let capacity = 192

    private struct Document {
        let text: String
        let theme: MarkdownTheme
        let content: MarkdownContent
    }

    private static var documents: [UUID: Document] = [:]
    private static var documentOrder: [UUID] = []

    static func document(id: UUID, text: String, theme: MarkdownTheme) -> MarkdownContent {
        if let cached = documents[id], cached.text == text, cached.theme == theme {
            return cached.content
        }
        let content = MarkdownContent(markdown: text, theme: theme)
        if documents[id] == nil {
            if documentOrder.count >= 12 { documents[documentOrder.removeFirst()] = nil }
            documentOrder.append(id)
        }
        documents[id] = Document(text: text, theme: theme, content: content)
        return content
    }

    static func height(id: UUID, text: String, width: CGFloat) -> CGFloat? {
        guard let entry = heights[id], entry.width == width, entry.text == text else { return nil }
        return entry.height
    }

    static func store(_ height: CGFloat, id: UUID, text: String, width: CGFloat) {
        guard height.isFinite, height >= 0 else { return }
        if heights[id] == nil, heights.count >= capacity {
            heights.removeAll(keepingCapacity: true)
        }
        heights[id] = Measurement(text: text, width: width, height: height)
    }

    /// The conversation on screen changed: none of it holds.
    static func forget() {
        heights.removeAll(keepingCapacity: true)
        documents.removeAll(keepingCapacity: true)
        documentOrder.removeAll(keepingCapacity: true)
    }
}