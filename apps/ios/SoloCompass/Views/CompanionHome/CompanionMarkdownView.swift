import SwiftUI

/// Value-only inputs keep scrolling, reactions, and composer updates from re-parsing the reply.
struct CompanionFormattedMessageText: View, Equatable {
    let response: String
    let isUser: Bool
    var sources: [String] = []
    var places: [CompanionPlaceLinks.Name] = []

    var body: some View {
        let document = CompanionMarkdown(response, isUser: isUser, sources: sources, places: places)
        MessageBlocks(blocks: document.blocks)
            .font(.body)
            .lineSpacing(3)
            .tint(CompanionHomeStyle.accent)
            .multilineTextAlignment(.leading)
    }
}

private struct MessageBlocks: View {
    let blocks: [CompanionMarkdown.Block]
    @ScaledMetric private var gap: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index])
            }
        }
    }

    @ViewBuilder
    private func block(_ block: CompanionMarkdown.Block) -> some View {
        switch block {
        case let .paragraph(value):
            prose(value)
        case let .heading(level, value):
            prose(value)
                .font(heading(level))
                .accessibilityAddTraits(.isHeader)
        case let .quote(children):
            MessageBlocks(blocks: children)
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Capsule().fill(CompanionHomeStyle.accent.opacity(0.58)).frame(width: 3)
                }
        case let .list(items):
            Grid(alignment: .topLeading, horizontalSpacing: 8, verticalSpacing: gap * 0.65) {
                ForEach(items.indices, id: \.self) { index in
                    GridRow(alignment: .firstTextBaseline) {
                        marker(items[index].marker)
                            .foregroundStyle(CompanionHomeStyle.accent)
                            .gridColumnAlignment(.trailing)
                            .fixedSize()
                        MessageBlocks(blocks: items[index].blocks)
                    }
                }
            }
        case let .code(source, language):
            VStack(alignment: .leading, spacing: 6) {
                if let language {
                    Text(verbatim: language).font(.caption.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.accent)
                }
                Text(verbatim: source)
                    .font(.system(.footnote, design: .monospaced))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CompanionHomeStyle.ink.opacity(0.055), in: .rect(cornerRadius: 9))
        case let .table(columns, rows):
            MessageTable(columns: columns, rows: rows)
        case let .image(alt, url):
            MessageImage(alt: alt, url: url).id(url).companionMessageControl()
        case .divider:
            Divider().overlay(CompanionHomeStyle.line)
        }
    }

    @ViewBuilder
    private func prose(_ value: AttributedString) -> some View {
        let text = Text(value).fixedSize(horizontal: false, vertical: true)
        if value.runs.contains(where: { $0.link != nil }) {
            text.companionMessageControl()
        } else {
            text
        }
    }

    private func heading(_ level: Int) -> Font {
        switch level {
        case 1: .title2.bold()
        case 2: .title3.bold()
        case 3: .headline
        case 4: .body.weight(.semibold)
        case 5: .subheadline.bold()
        default: .footnote.bold()
        }
    }

    @ViewBuilder
    private func marker(_ marker: CompanionMarkdown.Marker) -> some View {
        switch marker {
        case .bullet: Text("•").bold().accessibilityHidden(true)
        case let .number(n): Text(verbatim: "\(n).").monospacedDigit().fontWeight(.medium)
        case let .note(n): Text(verbatim: "[\(n)]").font(.caption.bold())
        case let .task(checked):
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.callout)
                .accessibilityLabel(checked ? companionText("companion.markdown.checked", "已完成")
                                    : companionText("companion.markdown.unchecked", "待完成"))
        }
    }
}

private struct MessageTable: View {
    let columns: [CompanionMarkdown.Column]
    let rows: [[AttributedString]]
    @ScaledMetric(relativeTo: .subheadline) private var columnLimit: CGFloat = 185

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            // A pan on an overflowing table belongs to the table, never to swipe-to-quote.
            overflow.companionMessageControl()
        }
        .background(CompanionHomeStyle.ink.opacity(0.025))
        .clipShape(.rect(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(CompanionHomeStyle.line) }
    }

    @ViewBuilder
    private var overflow: some View {
        let scroll = ScrollView(.horizontal) { grid }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        if #available(iOS 26, macCatalyst 26, *) {
            scroll.scrollEdgeEffectHidden()
        } else {
            scroll
        }
    }

    private var grid: some View {
        Grid(horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(rows.indices, id: \.self) { row in
                GridRow(alignment: .top) {
                    ForEach(rows[row].indices, id: \.self) { column in
                        let alignment = alignment(at: column)
                        Text(rows[row][column])
                            .font(.subheadline.weight(row == 0 ? .semibold : .regular).monospacedDigit())
                            .lineSpacing(2)
                            .multilineTextAlignment(alignment)
                            .frame(maxWidth: columnLimit, alignment: Alignment(horizontal: horizontal(alignment), vertical: .top))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .gridColumnAlignment(horizontal(alignment))
                            .accessibilityAddTraits(row == 0 ? .isHeader : [])
                    }
                }
                .background {
                    Rectangle().fill(CompanionHomeStyle.accent.opacity(row == 0 ? 0.10 : row.isMultiple(of: 2) ? 0.035 : 0))
                }
                .overlay(alignment: .top) {
                    if row > 0 { CompanionHomeStyle.line.frame(height: 0.5) }
                }
            }
        }
        .companionMessageControl()
    }

    private func alignment(at column: Int) -> TextAlignment {
        guard columns.indices.contains(column) else { return .leading }
        switch columns[column] {
        case .center: return .center
        case .trailing: return .trailing
        case .leading: return .leading
        }
    }

    private func horizontal(_ alignment: TextAlignment) -> HorizontalAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

/// Loading a remote image reveals a network request to its host. Wait for a deliberate tap.
private struct MessageImage: View {
    let alt: String
    let url: URL
    @State private var requested = false

    var body: some View {
        if requested {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit().clipShape(.rect(cornerRadius: 9)).accessibilityLabel(alt)
                case .failure: Link(label, destination: url)
                default: ProgressView()
                }
            }
        } else {
            Button { requested = true } label: { Label(label, systemImage: "photo") }
                .buttonStyle(.plain)
        }
    }

    private var label: String { alt.isEmpty ? url.host ?? url.lastPathComponent : alt }
}
