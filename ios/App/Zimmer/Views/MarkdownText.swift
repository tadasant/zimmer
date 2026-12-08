import SwiftUI
import ZimmerKit

/// A message's text as the web UI's transcript renders it (`ApplicationHelper#markdown`):
/// headings, paragraphs, lists that nest, quotes, tables, rules and fenced code, each block
/// drawn as a block. Inside them, emphasis, code spans and links are inline markdown. A code
/// block or a table wider than the screen scrolls sideways in its own box, so nothing in a
/// message can widen the page. A link, written as one or bare, opens on a tap — on the app's
/// own screen when it is a page of this Zimmer — and a long press on its paragraph offers Open
/// Link, Copy Link and Share.
///
/// A long press on a block copies that block alone (`BlockCopyMenu`): a drafted reply in a quote
/// or a code block goes to the pasteboard as its words, without the rest of the message. Inside
/// a list the unit is the item; inside a quote, the quote. In a transcript the same menu also
/// offers the whole message and Fork from Here (`MessageMenu`), which a press on a block would
/// otherwise hide.
struct MarkdownText: View {
    /// The text, already cut into blocks (`MarkdownBlock.blocks(of:)`).
    let blocks: [MarkdownBlock]
    /// Tool traffic's monospaced face, rather than the prose face.
    var monospaced = false
    var proseColor: Color = Theme.ink

    var body: some View {
        MarkdownBlocks(blocks: blocks, style: MarkdownStyle(monospaced: monospaced, color: proseColor))
            .opensZimmerLinksInApp()
    }
}

/// The face and ink of the prose in a message: a quote softens it, tool traffic is monospaced.
struct MarkdownStyle {
    var monospaced: Bool
    var color: Color
    /// How many lists deep, for the bullet: •, ◦, ▪.
    var listDepth = 0
    /// Whether each block here carries its own long-press menu. Only the message's own blocks
    /// and a list's items do: a block inside a quote or an item is copied with it.
    var blockMenus = true
    /// The copies the block this one is inside offers ("Copy Item", "Copy List"), for a menu
    /// that shadows its menu: a paragraph with links inside a list item.
    var enclosing: [BlockCopy] = []

    /// The style for the blocks inside a quote or a list item, whose menu is `copies`.
    func inside(_ copies: [BlockCopy], color: Color? = nil, listDepth: Int? = nil) -> MarkdownStyle {
        MarkdownStyle(monospaced: monospaced, color: color ?? self.color, listDepth: listDepth ?? self.listDepth,
                      blockMenus: false, enclosing: copies)
    }

    var font: Font { monospaced ? Theme.mono : .subheadline }
}

private struct MarkdownBlocks: View {
    let blocks: [MarkdownBlock]
    let style: MarkdownStyle
    var spacing: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, style: style)
                    .blockCopyMenu(style.blockMenus ? BlockCopy.of(block, depth: style.listDepth) : [])
            }
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let style: MarkdownStyle

    var body: some View {
        switch block {
        case let .heading(level, text):
            VStack(alignment: .leading, spacing: 4) {
                Text(MarkdownInline.transcript(text))
                    .font(Self.headingFont(level))
                    .foregroundStyle(level >= 4 ? Theme.inkSoft : Theme.ink)
                // The web rules off a first-level heading.
                if level == 1 { Rectangle().fill(Theme.rule).frame(height: 1) }
            }
            .padding(.top, level <= 2 ? 4 : 0)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("markdown.heading")
        case let .paragraph(text):
            let attributed = MarkdownInline.transcript(text)
            let links = attributed.runs.compactMap { $0.link }
            if !links.isEmpty {
                // A Text opens a link on a tap but offers nothing on a long press, so the
                // paragraph carries the link menu itself. Selection is off here: its long press
                // would take the gesture the menu needs, and the menu copies the text instead.
                Text(attributed)
                    .font(style.font)
                    .foregroundStyle(style.color)
                    .textSelection(.disabled)
                    .contextMenu { LinkMenu(links: links, text: String(attributed.characters), enclosing: style.enclosing) }
                    .accessibilityIdentifier("markdown.links")
            } else {
                Text(attributed)
                    .font(style.font)
                    .foregroundStyle(style.color)
                    .blockCopyMenu(style.blockMenus ? [BlockCopy(noun: block.copyNoun) { String(attributed.characters) }] : [])
            }
        case let .code(code, _):
            CodeBlock(code: code)
        case let .list(list):
            MarkdownListView(list: list, style: style)
        case let .quote(blocks):
            // The web's blockquote: a bar in the accent down the left, the words softened.
            MarkdownBlocks(blocks: blocks, style: style.inside(style.blockMenus ? BlockCopy.of(block, depth: style.listDepth) : style.enclosing,
                                                               color: Theme.inkSoft))
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.accent.opacity(0.7)).frame(width: 3)
                }
                .accessibilityIdentifier("markdown.quote")
        case let .table(table):
            MarkdownTableView(table: table)
        case .rule:
            Rectangle().fill(Theme.rule).frame(height: 1).padding(.vertical, 4)
        }
    }

    /// The web's `prose-sm` steps, a size down from a page's: the transcript is the smaller face.
    private static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.semibold)
        case 2: return .headline
        case 3: return .subheadline.weight(.semibold)
        default: return .footnote.weight(.semibold)
        }
    }
}

/// Each item's marker beside its blocks, so a wrapped line and a nested list hang under the
/// item's text rather than under its bullet.
private struct MarkdownListView: View {
    let list: MarkdownList
    let style: MarkdownStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: list.marker(at: index, depth: style.listDepth))
                        .font(style.font.monospacedDigit())
                        .foregroundStyle(Theme.inkSoft)
                        .frame(minWidth: list.ordered ? 18 : 10, alignment: .trailing)
                    MarkdownBlocks(blocks: item, style: style.inside(itemCopies(index), listDepth: style.listDepth + 1), spacing: 4)
                }
                // Only a list that is one of the message's own blocks gives its items a menu;
                // a list nested in an item is copied with that item.
                .blockCopyMenu(style.blockMenus ? itemCopies(index) : [])
            }
        }
        .accessibilityIdentifier("markdown.list")
    }

    /// What a long press on item `index` copies: the item, the list — or, for a list inside an
    /// item, what that item's menu copies.
    private func itemCopies(_ index: Int) -> [BlockCopy] {
        guard style.blockMenus else { return style.enclosing }
        return [
            BlockCopy(noun: "Item") { [list, depth = style.listDepth] in list.itemCopyText(at: index, inline: BlockCopy.plain, depth: depth) },
            BlockCopy(noun: "List") { [list, depth = style.listDepth] in list.copyText(inline: BlockCopy.plain, depth: depth) },
        ]
    }
}

/// A table as the web's `table-wrapper` draws one: a header on a well, rows ruled apart, in a
/// rounded box. Columns wider than the screen wrap; a table that still does not fit scrolls.
private struct MarkdownTableView: View {
    let table: MarkdownTable
    @State private var width: CGFloat = 0

    var body: some View {
        let columns = table.header.count
        let cells = Array((table.header + table.rows.flatMap { $0 }).enumerated())
        ScrollView(.horizontal, showsIndicators: false) {
            MarkdownTableLayout(columns: columns, available: width) {
                ForEach(cells, id: \.offset) { index, text in
                    cell(text, row: index / columns, column: index % columns)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.rule))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityIdentifier("markdown.table")
    }

    private func cell(_ text: String, row: Int, column: Int) -> some View {
        let header = row == 0
        let alignment = table.alignments.indices.contains(column) ? table.alignments[column] : .leading
        return Text(MarkdownInline.transcript(text))
            .font(header ? .caption.weight(.semibold) : .footnote)
            .foregroundStyle(header ? Theme.inkSoft : Theme.ink)
            .multilineTextAlignment(Self.textAlignment(alignment))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: Self.frameAlignment(alignment))
            .background(header ? Theme.well : Color.clear)
            .overlay(alignment: .bottom) {
                if row < table.rows.count { Rectangle().fill(Theme.rule).frame(height: 1) }
            }
    }

    private static func textAlignment(_ alignment: MarkdownTable.Alignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private static func frameAlignment(_ alignment: MarkdownTable.Alignment) -> Alignment {
        switch alignment {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }
}

/// Cells in rows of `columns`, each column as wide as `MarkdownTable.columnWidths` gives it
/// for the width the table is shown in, and each row as tall as its tallest cell there.
private struct MarkdownTableLayout: Layout {
    let columns: Int
    /// The width of the box the table scrolls in: a scroll view proposes no width of its own.
    let available: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (widths, heights) = measure(subviews)
        return CGSize(width: widths.reduce(0, +), height: heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (widths, heights) = measure(subviews)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            var x = bounds.minX
            for (column, width) in widths.enumerated() {
                let index = row * columns + column
                guard index < subviews.count else { break }
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: height))
                x += width
            }
            y += height
        }
    }

    private func measure(_ subviews: Subviews) -> (widths: [CGFloat], heights: [CGFloat]) {
        guard columns > 0 else { return ([], []) }
        var natural = Array(repeating: 0.0, count: columns)
        for (index, subview) in subviews.enumerated() {
            natural[index % columns] = max(natural[index % columns], Double(subview.sizeThatFits(.unspecified).width.rounded(.up)))
        }
        let widths = MarkdownTable.columnWidths(natural: natural, available: Double(available)).map { CGFloat($0) }
        let rows = (subviews.count + columns - 1) / columns
        let heights = (0..<rows).map { row in
            (0..<columns).reduce(CGFloat(0)) { tallest, column in
                let index = row * columns + column
                guard index < subviews.count else { return tallest }
                return max(tallest, subviews[index].sizeThatFits(ProposedViewSize(width: widths[column], height: nil)).height)
            }
        }
        return (widths, heights)
    }
}

extension MarkdownInline {
    /// A transcript block's inline markdown: code spans on a well, as the web's `inline-code`
    /// pill, and bare URLs made links, as the web's `autolink` makes them.
    static func transcript(_ text: String) -> AttributedString {
        var attributed = attributed(text)
        let codeSpans = attributed.runs
            .filter { $0.inlinePresentationIntent?.contains(.code) == true }
            .map(\.range)
        for range in codeSpans {
            attributed[range].swiftUI.backgroundColor = Theme.well
        }
        let plain = String(attributed.characters)
        for match in MarkdownAutolink.matches(in: plain) {
            let start = attributed.characters.index(attributed.startIndex, offsetBy: match.offset)
            let end = attributed.characters.index(start, offsetBy: match.length)
            // A link already, or a URL written as code, is left as it is.
            let untouched = attributed[start..<end].runs.allSatisfy {
                $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true
            }
            if untouched { attributed[start..<end].link = match.url }
        }
        return attributed
    }
}

/// The long-press menu of a paragraph with links: each link's Open, Copy and Share — under its
/// address when there is more than one — then the paragraph's words, what the block it is in
/// copies, and the message's own entries.
private struct LinkMenu: View {
    let links: [URL]
    let text: String
    var enclosing: [BlockCopy] = []
    @Environment(\.openURL) private var openURL

    var body: some View {
        // The same address twice in a paragraph is one entry.
        let distinct = links.reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
        ForEach(distinct, id: \.self) { url in
            if distinct.count > 1 {
                Section(url.host() ?? url.absoluteString) { actions(url) }
            } else {
                actions(url)
            }
        }
        Button("Copy Text", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = text
            Haptics.success()
        }
        BlockCopyMenu(copies: enclosing)
    }

    @ViewBuilder
    private func actions(_ url: URL) -> some View {
        Button("Open Link", systemImage: "safari") { openURL(url) }
        Button("Copy Link", systemImage: "link") {
            UIPasteboard.general.string = url.absoluteString
            Haptics.success()
        }
        ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
    }
}

/// A fenced code block as the web's `code_block_controller.js` draws one: the code in the
/// monospaced face on a well, scrolling sideways rather than wrapping, with a Copy button in
/// its corner that puts the code on the pasteboard and shows a check for a moment. The web
/// also colours the code by language (Rouge); here it is one colour.
struct CodeBlock: View {
    let code: String
    /// Bumped by each tap, so the check's reset follows the latest tap rather than the first.
    @State private var copies = 0
    @State private var copied = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(code)
                .font(Theme.mono)
                .foregroundStyle(Theme.ink)
                .padding(.leading, 10)
                // Room for the button at the end of the line, so the last characters can be
                // scrolled out from under it.
                .padding(.trailing, 40)
                .padding(.vertical, 8)
        }
        .background(Theme.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button {
                UIPasteboard.general.string = code
                copied = true
                copies += 1
                Haptics.success()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(copied ? Theme.success : Theme.inkSoft)
                    .frame(width: 30, height: 30)
                    .background(Theme.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentTransition(.symbolEffect(.replace))
            }
            .accessibilityLabel(copied ? "Copied" : "Copy code")
            .accessibilityIdentifier("code.copy")
        }
        // A new tap cancels the wait before it, so the check stays two seconds past the last.
        .task(id: copies) {
            guard copies > 0 else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// One thing a block's long press copies: "Copy Quote", and the words it puts on the pasteboard,
/// worked out at the tap rather than each time the message is drawn.
struct BlockCopy {
    let noun: String
    let text: () -> String

    /// A run of inline markdown as the words the screen shows: no `**`, a link's words.
    static func plain(_ markdown: String) -> String {
        String(MarkdownInline.transcript(markdown).characters)
    }

    /// What a long press on `block` copies: the block itself, or nothing for a rule. A list's
    /// menu is on each item (`MarkdownListView`), so the list gives none of its own.
    static func of(_ block: MarkdownBlock, depth: Int) -> [BlockCopy] {
        switch block {
        // A paragraph's menu is its own view's (`MarkdownBlockView`), which knows whether it
        // has links, and so whether the links' menu, with its Copy Text, is the one to show.
        case .rule, .list, .paragraph: return []
        default: return [BlockCopy(noun: block.copyNoun) { block.copyText(inline: plain, depth: depth) }]
        }
    }
}

/// The message a block is drawn in, set by the transcript, so a block's own long-press menu
/// still offers what the message's menu does: the whole message, and Fork from Here.
struct MessageMenu {
    let message: ConversationMessage
    /// What Fork from Here sets, for the page's confirmation. Nil for a message the server gave
    /// no transcript index, which cannot be forked from.
    let forking: Binding<ConversationMessage?>?
}

private struct MessageMenuKey: EnvironmentKey {
    // Computed: a stored static would have to be Sendable, and a Binding is not.
    static var defaultValue: MessageMenu? { nil }
}

extension EnvironmentValues {
    var messageMenu: MessageMenu? {
        get { self[MessageMenuKey.self] }
        set { self[MessageMenuKey.self] = newValue }
    }
}

extension View {
    /// A long-press menu that copies `copies`, or no menu when there is nothing to copy, so the
    /// press falls through to the message's own menu.
    @ViewBuilder
    func blockCopyMenu(_ copies: [BlockCopy]) -> some View {
        if copies.isEmpty {
            self
        } else {
            contextMenu { BlockCopyMenu(copies: copies) }
        }
    }
}

/// A block's long-press menu: Copy for the block (and the list it is in), then — in a
/// transcript — Copy Whole Message and Fork from Here, as the message's own menu has them.
struct BlockCopyMenu: View {
    let copies: [BlockCopy]
    @Environment(\.messageMenu) private var message

    var body: some View {
        ForEach(copies, id: \.noun) { copy in
            Button("Copy \(copy.noun)", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = copy.text()
                Haptics.success()
            }
        }
        if let message {
            Section {
                Button("Copy Whole Message", systemImage: "doc.on.doc.fill") {
                    UIPasteboard.general.string = message.message.content
                    Haptics.success()
                }
                if let forking = message.forking {
                    Button("Fork from Here", systemImage: "arrow.triangle.branch") {
                        forking.wrappedValue = message.message
                    }
                }
            }
        }
    }
}
