import SwiftUI
import cmark_gfm
import cmark_gfm_extensions

/// Parse one whole message so references, fences, and table escapes share their GFM context.
/// Only value types leave the parser. No HTML is executed and no image is fetched by parsing.
struct CompanionMarkdown {
    enum Block {
        case paragraph(AttributedString)
        case heading(Int, AttributedString)
        case quote([Block])
        case list([Item])
        case code(String, language: String?)
        case table([Column], [[AttributedString]])
        case image(String, URL)
        case divider
    }

    enum Column { case leading, center, trailing }
    enum Marker: Equatable { case bullet, number(Int), task(Bool), note(Int) }
    struct Item {
        let marker: Marker
        let blocks: [Block]
    }

    let blocks: [Block]
    let mentions: [Int]

    init(_ text: String, isUser: Bool = false, sources: [String] = [], places: [CompanionPlaceLinks.Name] = []) {
        let reader = Reader(isUser: isUser, sources: sources, places: places)
        let parsed = reader.parse(text)
        blocks = parsed.isEmpty && !text.isEmpty ? [.paragraph(AttributedString(text))] : parsed
        mentions = reader.mentions
    }
}

private extension CompanionMarkdown {
    typealias Node = UnsafeMutablePointer<cmark_node>

    final class Reader {
        let isUser: Bool
        let allowed: Set<String>
        let places: [CompanionPlaceLinks.Name]
        var mentions: [Int] = []
        private var seen = Set<String>()
        private var footnote = 0

        init(isUser: Bool, sources: [String], places: [CompanionPlaceLinks.Name]) {
            self.isUser = isUser
            allowed = Set(sources.compactMap { CompanionSourceLink.url(in: $0)?.absoluteString })
            self.places = isUser ? [] : places
        }

        func parse(_ text: String) -> [Block] {
            cmark_gfm_core_extensions_ensure_registered()
            guard let parser = cmark_parser_new(CMARK_OPT_FOOTNOTES) else { return [] }
            defer { cmark_parser_free(parser) }
            for name in ["table", "strikethrough", "tasklist", "autolink"] {
                if let syntax = cmark_find_syntax_extension(name) {
                    cmark_parser_attach_syntax_extension(parser, syntax)
                }
            }
            cmark_parser_feed(parser, text, text.utf8.count)
            guard let document = cmark_parser_finish(parser) else { return [] }
            defer { cmark_node_free(document) }
            return children(document).map(block)
        }

        private func children(_ parent: Node) -> [Node] {
            guard let first = cmark_node_first_child(parent) else { return [] }
            return Array(sequence(first: first, next: { cmark_node_next($0) }))
        }

        private func kind(_ node: Node) -> String { String(cString: cmark_node_get_type_string(node)) }
        private func literal(_ node: Node) -> String { cmark_node_get_literal(node).map(String.init(cString:)) ?? "" }

        private func block(_ node: Node) -> Block {
            if cmark_node_get_type(node) == CMARK_NODE_FOOTNOTE_DEFINITION {
                footnote += 1
                return .list([Item(marker: .note(footnote), blocks: children(node).map(block))])
            }
            switch kind(node) {
            case "heading":
                return .heading(Int(cmark_node_get_heading_level(node)), prose(node))
            case "block_quote":
                return .quote(children(node).map(block))
            case "thematic_break":
                return .divider
            case "code_block", "html_block":
                var code = literal(node)
                if code.last == "\n" { code.removeLast() }
                let info = cmark_node_get_fence_info(node).map(String.init(cString:))
                return .code(code, language: info?.split(whereSeparator: \.isWhitespace).first.map(String.init))
            case "list":
                let ordered = cmark_node_get_list_type(node) == CMARK_ORDERED_LIST
                let start = Int(cmark_node_get_list_start(node))
                return .list(children(node).enumerated().map { offset, item in
                    let marker: Marker = kind(item) == "tasklist"
                        ? .task(cmark_gfm_extensions_get_tasklist_item_checked(item))
                        : ordered ? .number(start + offset) : .bullet
                    return Item(marker: marker, blocks: children(item).map(block))
                })
            case "table":
                let alignments = cmark_gfm_extensions_get_table_alignments(node)
                let columns = (0..<Int(cmark_gfm_extensions_get_table_columns(node))).map { index -> Column in
                    switch alignments?[index] {
                    case Character("r").asciiValue: return .trailing
                    case Character("c").asciiValue: return .center
                    default: return .leading
                    }
                }
                return .table(columns, children(node).map { children($0).map(prose) })
            default:
                if let first = cmark_node_first_child(node), cmark_node_next(first) == nil,
                   kind(first) == "image", let url = destination(first), url.scheme?.lowercased() == "https" {
                    return .image(String(inlines(first).characters), url)
                }
                return .paragraph(prose(node))
            }
        }

        // User-authored web links are explicit. A model link needs an exact, separately
        // supplied source. Neither can author a place deep link or open an arbitrary scheme.
        private func destination(_ node: Node) -> URL? {
            guard let raw = cmark_node_get_url(node),
                  let url = CompanionSourceLink.webURL(String(cString: raw)),
                  isUser || allowed.contains(url.absoluteString) else { return nil }
            return url
        }

        private func prose(_ node: Node) -> AttributedString {
            var text = inlines(node)
            for index in CompanionPlaceLinks.apply(to: &text, names: places)
                where seen.insert(places[index].id).inserted {
                mentions.append(index)
            }
            return text
        }

        private func inlines(_ parent: Node, intent: InlinePresentationIntent = []) -> AttributedString {
            var result = AttributedString()
            for node in children(parent) {
                var value = AttributedString(literal(node))
                var style = intent
                switch kind(node) {
                case "strong": value = inlines(node, intent: intent.union(.stronglyEmphasized))
                case "emph": value = inlines(node, intent: intent.union(.emphasized))
                case "strikethrough": value = inlines(node, intent: intent.union(.strikethrough))
                case "softbreak", "linebreak": value = AttributedString("\n")
                case "html_inline":
                    if ["<br>", "<br/>", "<br />"].contains(literal(node).lowercased()) {
                        value = AttributedString("\n")
                    }
                case "code":
                    style.insert(.code)
                    value.font = .body.monospaced()
                    value.backgroundColor = CompanionHomeStyle.accent.opacity(0.10)
                case "image", "link":
                    value = inlines(node, intent: intent)
                    if kind(node) == "image" {
                        value = AttributedString("▧ ") + value
                    }
                    if let url = destination(node) {
                        value.link = url
                        value.underlineStyle = .single
                    }
                default:
                    if cmark_node_get_type(node) == CMARK_NODE_FOOTNOTE_REFERENCE {
                        value = AttributedString("[\(literal(node))]")
                        value.font = .caption.bold()
                    }
                }
                if !style.isEmpty && cmark_node_first_child(node) == nil { value.inlinePresentationIntent = style }
                result.append(value)
            }
            return result
        }
    }
}
