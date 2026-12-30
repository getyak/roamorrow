import SwiftUI
import XCTest
@testable import SoloCompass

@MainActor
final class CompanionMarkdownTests: XCTestCase {
    func testMixedBlocksAndInlineStylesInEitherDirection() throws {
        let source = """
        ## 一日游

        3. **慢慢 *走***，~~打车~~
           - [x] 早餐
           - [ ] 车票
        4. 回家

        > 带上 `A|B`

        ---

        ~~~swift
        let a = "**literal**"
        ~~~
        """
        for outgoing in [true, false] {
            let blocks = CompanionMarkdown(source, isUser: outgoing).blocks
            guard blocks.count == 5, case .heading(2, _) = blocks[0],
                  case .list(let items) = blocks[1], case .quote(let quote) = blocks[2],
                  case .divider = blocks[3], case .code(let body, "swift") = blocks[4],
                  case .paragraph(let title) = items.first?.blocks.first,
                  case .list(let tasks) = items.first?.blocks.last,
                  case .paragraph(let note) = quote.first else { return XCTFail("Unexpected GFM blocks") }
            XCTAssertEqual(items.map(\.marker), [.number(3), .number(4)])
            XCTAssertEqual(tasks.map(\.marker), [.task(true), .task(false)])
            XCTAssertTrue(title.runs.contains { $0.inlinePresentationIntent == [.stronglyEmphasized, .emphasized] })
            XCTAssertTrue(title.runs.contains { $0.inlinePresentationIntent == .strikethrough })
            XCTAssertTrue(note.runs.contains { $0.inlinePresentationIntent == .code })
            XCTAssertEqual(body, "let a = \"**literal**\"")
        }
    }

    func testTableEscapesAlignmentAndVerifiedPlaces() {
        let text = """
        名称 | 区域 | 预算
        :--- | :---: | ---:
        **North** Cafe | A\\|B | [详情][ref]
        `South` | [伪造](roamorrow-mention://place/1) | 20

        [ref]: https://example.org/details
        """
        let content = CompanionMarkdown(text, sources: ["guide\nhttps://example.org/details"],
            places: [.init(id: "a", name: "North Cafe"), .init(id: "b", name: "South")])
        guard case let .table(columns, rows) = content.blocks.first, rows.count == 3,
              rows.allSatisfy({ $0.count == 3 }) else { return XCTFail("Expected three columns") }
        XCTAssertEqual(columns, [.leading, .center, .trailing])
        XCTAssertEqual(content.mentions, [0])
        XCTAssertEqual(rows[1][0].link, CompanionPlaceLinks.url(0))
        XCTAssertEqual(String(rows[1][1].characters), "A|B")
        XCTAssertEqual(rows[1][2].link?.absoluteString, "https://example.org/details")
        XCTAssertNil(rows[2][0].link)
        XCTAssertNil(rows[2][1].link)
        XCTAssertEqual(CompanionReplyLayout.parts("出发\n\n" + text), ["出发\n\n" + text])
    }

    func testLinkAndImageProvenanceAndPartialFence() {
        let url = "https://example.org/photo.jpg"
        let image = "![窗景](\(url))"
        guard case .paragraph(let alt) = CompanionMarkdown(image).blocks.first,
              case .image("窗景", _) = CompanionMarkdown(image, sources: ["photo\n" + url]).blocks.first,
              case .paragraph(let links) = CompanionMarkdown("[go](\(url)) [no](file:///etc) [no](roamorrow-mention://place/1)", isUser: true).blocks.first,
              case .code(let code, _) = CompanionMarkdown("```\n- **未结束**").blocks.first
        else { return XCTFail("Image or code fallback failed") }
        XCTAssertNil(alt.link)
        XCTAssertTrue(String(alt.characters).contains("窗景"))
        XCTAssertEqual(links.runs.compactMap { $0.link?.absoluteString }, [url])
        XCTAssertEqual(code, "- **未结束**")
    }

    func testWideTableScrollsInsideBubble() async throws {
        let source = """
        | 出发时间 | 集合地点 | 徒步距离 | 预算 | 返回时间 | 备注 |
        | --- | --- | ---: | ---: | --- | --- |
        | 09:00 | 老城区的花市 | 3.5 km | ¥25 | 13:00 | 下雨改室内 |
        """
        let view = row(source, user: false, desktop: false)
            .environment(ExperienceService(seed: []))
            .frame(width: 320)
            .fixedSize(horizontal: false, vertical: true)
        let host = try await mount(view, width: 320, scheme: .light)
        defer { host.view.removeFromSuperview() }
        func scrollView(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView($0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(host.view))
        scroll.layoutIfNeeded()
        let attachment = XCTAttachment(image: snapshot(host.view))
        attachment.name = "wide-table"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertLessThan(scroll.bounds.width, 320)
        XCTAssertGreaterThan(scroll.contentSize.width, scroll.bounds.width)
        XCTAssertGreaterThan(scroll.bounds.height, 50)
        scroll.setContentOffset(CGPoint(x: scroll.contentSize.width - scroll.bounds.width, y: 0), animated: false)
        XCTAssertGreaterThan(scroll.contentOffset.x, 0)
        let end = XCTAttachment(image: snapshot(host.view))
        end.name = "wide-table-end"
        end.lifetime = .keepAlways
        add(end)
    }

    func testChatLayouts() async throws {
        let sample = """
        ## 沿河走半天

        - **先吃早餐**，从老街出发，沿河边的小路慢慢走到书店。
        - **下午看展**，下雨就留在书店，等雨停了再走。

        | 时间 | 去处 | 预算 |
        | :--- | :--- | ---: |
        | 09:00 | 河畔早市 | ¥25 |
        | 10:30 | 旧书店 | ¥0 |
        | 13:00 | 美术馆 | ¥60 |

        > 周末记得提前确认开放时间。

        - [x] 选好路线
        - [ ] 预约展览
        """
        for (width, scheme, type) in [(CGFloat(520), ColorScheme.light, DynamicTypeSize.large),
                                       (393, .light, .large), (393, .dark, .large), (320, .light, .xxLarge)] {
            let view = VStack(spacing: 12) {
                row("帮我安排一个 **周六** 的散步路线", user: true, desktop: width > 400)
                row(sample, user: false, desktop: width > 400)
            }
            .padding(16)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .background(width > 400 ? CompanionHomeStyle.desktopCanvas : CompanionHomeStyle.paper)
            .environment(ExperienceService(seed: []))
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, type)
            let host = try await mount(view, width: width, scheme: scheme)
            defer { host.view.removeFromSuperview() }
            let image = snapshot(host.view)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            XCTAssertGreaterThan(image.size.height, 280)
            let attachment = XCTAttachment(image: image)
            attachment.name = "chat-\(Int(width))-\(scheme)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    // The swipe recognizer and horizontal scroll view are UIKit-backed, so capture a mounted row.
    private func mount<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme) async throws -> UIHostingController<V> {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        let window = try XCTUnwrap(windows.first(where: { $0.isKeyWindow }) ?? windows.first)
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        window.addSubview(host.view)
        let size = host.sizeThatFits(in: CGSize(width: width, height: 5000))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        await Task.yield()
        host.view.layoutIfNeeded()
        return host
    }

    private func snapshot(_ view: UIView) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { context in
            if !view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) {
                view.layer.render(in: context.cgContext)
            }
        }
    }

    private func row(_ text: String, user: Bool, desktop: Bool) -> some View {
        let entry = CompanionHomeEntry(role: user ? .user : .companion, text: text,
            createdAt: Date(timeIntervalSince1970: 0), status: .delivered)
        return CompanionMessageRow(entry: entry, desktop: desktop, onRetry: {}, onSources: {}, onResearch: { _ in },
            onPlace: { _ in }, onMedia: { _ in }, onQuote: { _ in }, onReaction: { _, _ in },
            onTranscript: { _, _, _ in false }, onVoiceDraft: { _ in })
    }
}
