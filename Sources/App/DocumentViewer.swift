import AppKit
import SwiftUI

// A text or Markdown file beside the terminals (the owner, 2026-11-12: "open a .md that Claude
// wrote, like comment.md, to check it and copy text"). It takes the inspector's column: read
// only, every word selectable and copyable (⌘A, ⌘C, ⌘F to find), Markdown drawn as headings,
// lists and code, the plain text one click away, and read again when the file changes.

/// The file shown beside the terminals.
struct OpenDocument: Equatable {
    var path: String
    /// nil while unreadable; `problem` says why.
    var text: String?
    var problem: String?
    /// What the file was when read (inode, size, change times): a different one is read again,
    /// also when a replacement kept the old modification time.
    var stamp: String?
    /// The file's own characters (Markdown is drawn otherwise).
    var raw = false
    /// Being read for the first time.
    var loading = false
    var isMarkdown: Bool { ["md", "markdown", "mdown", "mkd"].contains((path as NSString).pathExtension.lowercased()) }

    /// The most read: far more than any note or comment.
    static let limit = 2 << 20
    /// Above this, Markdown is shown as its plain text (drawing it would take seconds).
    static let drawnLimit = 512 << 10
    var tooLargeToDraw: Bool { (text?.utf8.count ?? 0) > Self.drawnLimit }

    /// Reads `path` as it is now.
    static func read(_ path: String, raw: Bool? = nil) -> OpenDocument {
        var doc = OpenDocument(path: path)
        doc.raw = raw ?? !doc.isMarkdown
        doc.stamp = stamp(path)
        var info = stat()
        if stat(path, &info) != 0 {
            doc.problem = "The file is not there (any more)."
        } else if (info.st_mode & S_IFMT) != S_IFREG {
            doc.problem = "This is not a file."
        } else if info.st_size > off_t(limit) {
            doc.problem = "Larger than 2 MB: open it in an editor."
        } else if let data = boundedFile(at: path, limit: limit) {
            if let text = String(data: data, encoding: .utf8) { doc.text = text } else { doc.problem = "Not a text file (not UTF-8)." }
        } else {
            doc.problem = "The file could not be read."
        }
        return doc
    }

    static func stamp(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }
}

/// Markdown as one attributed text, so a selection can run across headings, lists and code.
/// Blocks: ATX headings, fenced code, lists (with nesting by indent), quotes, rules, tables (as
/// written, in a fixed font); inline: what Foundation's Markdown parser knows (bold, italic,
/// code, links, strikethrough).
enum MarkdownRender {
    struct Style {
        var text: NSColor = .labelColor
        var muted: NSColor = .secondaryLabelColor
        var accent: NSColor = .linkColor
        var codeBackground: NSColor = .quaternaryLabelColor
        var size: CGFloat = 13
    }

    static func attributed(_ source: String, style: Style = Style()) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: style.size)
        let mono = NSFont.monospacedSystemFont(ofSize: style.size - 1, weight: .regular)
        func paragraph(indent: CGFloat = 0, first: CGFloat? = nil, after: CGFloat = 6) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 2
            p.paragraphSpacing = after
            p.headIndent = indent
            p.firstLineHeadIndent = first ?? indent
            // One stop for a list marker; tabs elsewhere (code) every 28 pt, not a line break each.
            p.tabStops = indent > 0 ? [NSTextTab(textAlignment: .left, location: indent)] : []
            p.defaultTabInterval = 28
            return p
        }
        func add(_ text: NSAttributedString, _ p: NSParagraphStyle) {
            let line = NSMutableAttributedString(attributedString: text)
            line.append(NSAttributedString(string: "\n"))
            line.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: line.length))
            out.append(line)
        }
        var code: [String]?
        for raw in source.components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if let lines = code {
                    add(NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: mono, .foregroundColor: style.text, .backgroundColor: style.codeBackground]),
                        paragraph(indent: 10, after: 10))
                    code = nil
                } else {
                    code = []
                }
                continue
            }
            if code != nil { code?.append(line); continue }
            if trimmed.isEmpty { continue }
            let hashes = trimmed.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), trimmed.dropFirst(hashes).first == " " {
                let sizes: [CGFloat] = [1.6, 1.35, 1.18, 1.05, 1, 1]
                let font = NSFont.systemFont(ofSize: (style.size * sizes[hashes - 1]).rounded(), weight: hashes <= 2 ? .bold : .semibold)
                add(inline(String(trimmed.dropFirst(hashes + 1)), font: font, color: style.text, style: style), paragraph(after: 8))
            } else if trimmed.count >= 3, Set(trimmed.replacingOccurrences(of: " ", with: "")).count == 1, "-*_".contains(trimmed.first!) {
                add(NSAttributedString(string: String(repeating: "─", count: 24), attributes: [.font: body, .foregroundColor: style.muted]), paragraph())
            } else if trimmed.hasPrefix(">") {
                add(inline(String(trimmed.drop { $0 == ">" || $0 == " " }), font: body, color: style.muted, style: style), paragraph(indent: 16, after: 6))
            } else if trimmed.hasPrefix("|") {
                add(NSAttributedString(string: trimmed, attributes: [.font: mono, .foregroundColor: style.text]), paragraph(after: 0))
            } else if let (marker, rest) = listItem(trimmed) {
                let depth = CGFloat((line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }) / 2)
                let indent = 18 + depth * 16
                let item = NSMutableAttributedString(string: marker + "\t", attributes: [.font: body, .foregroundColor: style.muted])
                item.append(inline(rest, font: body, color: style.text, style: style))
                add(item, paragraph(indent: indent, first: indent - 16, after: 3))
            } else {
                add(inline(trimmed, font: body, color: style.text, style: style), paragraph())
            }
        }
        if let lines = code { // an unclosed fence: the rest is code
            add(NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: mono, .foregroundColor: style.text, .backgroundColor: style.codeBackground]), paragraph(indent: 10))
        }
        return out
    }

    /// "- x", "* x", "+ x", "- [ ] x", "3. x" → its marker and the rest.
    static func listItem(_ line: String) -> (String, String)? {
        for bullet in ["- ", "* ", "+ "] where line.hasPrefix(bullet) {
            var rest = String(line.dropFirst(2))
            if rest.hasPrefix("[ ] ") { rest.removeFirst(4); return ("☐", rest) }
            if rest.lowercased().hasPrefix("[x] ") { rest.removeFirst(4); return ("☑", rest) }
            return ("•", rest)
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count < 4, line.dropFirst(digits.count).hasPrefix(". ") { return ("\(digits).", String(line.dropFirst(digits.count + 2))) }
        return nil
    }

    /// One line's inline Markdown in `font`.
    static func inline(_ text: String, font: NSFont, color: NSColor, style: Style) -> NSAttributedString {
        guard let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    runFont = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                    attributes[.backgroundColor] = style.codeBackground
                }
                // Through font descriptors (not NSFontManager), so this runs off the main thread too.
                var traits = runFont.fontDescriptor.symbolicTraits
                if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if intent.contains(.emphasized) { traits.insert(.italic) }
                if traits != runFont.fontDescriptor.symbolicTraits { runFont = NSFont(descriptor: runFont.fontDescriptor.withSymbolicTraits(traits), size: runFont.pointSize) ?? runFont }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            // Web and mail links only: a file:// or app link in a cloned repo's notes must not open (launch) anything.
            if let link = run.link, ["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") {
                attributes[.link] = link
                attributes[.foregroundColor] = style.accent
            }
            attributes[.font] = runFont
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return out
    }

    /// The parts that matter, checked on real Markdown. Empty = all good.
    static func selfCheck() -> [String] {
        var failed: [String] = []
        func expect(_ ok: Bool, _ what: String) { if !ok { failed.append(what) } }
        let text = attributed("# Title\n\nSome **bold** and `code`.\n\n- one\n  - nested\n1. first\n- [x] done\n\n```\nlet x = 1\n```\n> quoted\n---")
        let plain = text.string
        expect(plain == "Title\nSome bold and code.\n•\tone\n•\tnested\n1.\tfirst\n☑\tdone\nlet x = 1\nquoted\n" + String(repeating: "─", count: 24) + "\n",
               "the text a copy gets: \(plain.debugDescription)")
        func font(at part: String) -> NSFont? {
            let r = (plain as NSString).range(of: part)
            return r.location == NSNotFound ? nil : text.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont
        }
        expect((font(at: "Title")?.pointSize ?? 0) > 18, "a heading is bigger")
        expect(font(at: "bold")?.fontDescriptor.symbolicTraits.contains(.bold) == true, "**bold** is bold")
        expect(font(at: "let x = 1")?.isFixedPitch == true && font(at: "code.")?.isFixedPitch == true, "code is in a fixed font")
        let nested = text.attribute(.paragraphStyle, at: (plain as NSString).range(of: "nested").location, effectiveRange: nil) as? NSParagraphStyle
        let top = text.attribute(.paragraphStyle, at: (plain as NSString).range(of: "one").location, effectiveRange: nil) as? NSParagraphStyle
        expect((nested?.headIndent ?? 0) > (top?.headIndent ?? 0), "a nested item is indented further")
        expect(listItem("10. ten")?.0 == "10." && listItem("-x") == nil && listItem("2024. year") == nil, "list markers")
        let links = attributed("[web](https://example.com) [file](file:///tmp/x.command) [app](/Applications/X.app)")
        let linked = (0..<links.length).compactMap { links.attribute(.link, at: $0, effectiveRange: nil) as? URL }
        expect(Set(linked.map(\.absoluteString)) == ["https://example.com"], "only web links are links: \(Set(linked.map(\.absoluteString)))")
        let tabbed = attributed("```\na\tb\tc\n```")
        expect(((tabbed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.defaultTabInterval ?? 0) > 0, "tabs in code advance, not wrap")
        let unclosed = attributed("```\nnever closed").string
        expect(unclosed == "never closed\n", "an unclosed fence keeps its text")
        return failed
    }
}

/// The document view: name and folder, Rendered/Plain text, Copy, Reveal in Finder, Close.
struct DocumentView: View {
    let doc: OpenDocument
    let v: InspectorView

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: doc.isMarkdown ? "doc.richtext" : "doc.plaintext").font(.system(size: 16)).foregroundStyle(v.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: (doc.path as NSString).lastPathComponent).font(.system(size: 15, weight: .semibold)).foregroundStyle(v.text).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: ((doc.path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 11)).foregroundStyle(v.muted).lineLimit(1).truncationMode(.head)
                }
                .help(doc.path)
                Spacer(minLength: 6)
                if doc.isMarkdown && !doc.tooLargeToDraw && !doc.loading {
                    Picker("", selection: Binding(get: { doc.raw }, set: { _ in v.toggle("document.raw") })) {
                        Text("Rendered").tag(false)
                        Text("Plain").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                    .help("Rendered Markdown, or the file's own characters")
                }
                button("doc.on.doc", "Copy the whole file") {
                    guard let text = doc.text else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(doc.text == nil)
                button("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: doc.path)]) }
                button("xmark", "Close the file", action: v.closeDocument)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            v.hairline.frame(height: 1)
            if let text = doc.text {
                DocumentText(text: text, raw: doc.raw || doc.tooLargeToDraw, chrome: v.chrome)
            } else if doc.loading {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading…").font(.system(size: 12)).foregroundStyle(v.muted) }
                    .padding(.vertical, 40).frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.questionmark").font(.system(size: 26, weight: .light)).foregroundStyle(v.accent)
                    Text(verbatim: doc.problem ?? "The file could not be read.").font(.system(size: 13)).foregroundStyle(v.secondary).multilineTextAlignment(.center)
                }
                .padding(.vertical, 40).frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(v.card))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(v.hairline))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 10)
    }

    private func button(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(v.text).frame(width: 28, height: 24)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(v.hairline)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

/// The text itself: an AppKit text view, so one selection can cover the whole file, and ⌘F finds.
struct DocumentText: NSViewRepresentable {
    let text: String
    let raw: Bool
    let chrome: ChromeColors

    /// Touched on the main thread only; the drawing queue only carries it back there.
    final class Coordinator: @unchecked Sendable {
        var shown: (String, Bool, ChromeColors)?
        /// Moves on with every new text: a drawing that finishes after a newer one started is dropped.
        var generation = 0
        weak var view: NSTextView?
        var keep: [NSValue]?
        @MainActor func show(_ content: NSAttributedString) {
            guard let view else { return }
            view.textStorage?.setAttributedString(content)
            if let keep, (keep.last?.rangeValue.upperBound ?? 0) <= content.length { view.selectedRanges = keep }
        }
    }
    /// A drawn text on its way from the drawing queue to the main thread (nothing else holds it).
    final class Drawn: @unchecked Sendable { let value: NSAttributedString; init(_ value: NSAttributedString) { self.value = value } }
    /// Markdown is drawn here, off the main thread; the text view takes the result.
    static let drawing = DispatchQueue(label: "com.amaraa87.termspace.markdown", qos: .userInitiated)
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = NSSize(width: 10, height: 12)
        view.setAccessibilityLabel("File contents")
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        // Only when something changed, so a selection survives the app's regular redraws.
        if let shown = context.coordinator.shown, shown.0 == text, shown.1 == raw, shown.2 == chrome { return }
        // The selection stays only when the same characters are shown (a colour change), not across Rendered/Plain.
        let keep = context.coordinator.shown?.0 == text && context.coordinator.shown?.1 == raw ? view.selectedRanges : nil
        context.coordinator.shown = (text, raw, chrome)
        view.linkTextAttributes = [.foregroundColor: chrome.accent, .underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        view.selectedTextAttributes = [.backgroundColor: chrome.selection, .foregroundColor: chrome.selectionText]
        let coordinator = context.coordinator
        coordinator.generation += 1
        coordinator.view = view
        coordinator.keep = keep
        let generation = coordinator.generation
        if raw {
            coordinator.show(NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: chrome.text]))
            return
        }
        let style = MarkdownRender.Style(text: chrome.text, muted: chrome.secondary, accent: chrome.accent, codeBackground: chrome.chip)
        let source = text
        Self.drawing.async {
            let drawn = Drawn(MarkdownRender.attributed(source, style: style))
            DispatchQueue.main.async { MainActor.assumeIsolated { if coordinator.generation == generation { coordinator.show(drawn.value) } } }
        }
    }
}
