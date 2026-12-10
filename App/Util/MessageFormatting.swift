import AppKit

/// Messenger's text formatting, which the sender types as markers in the text: *bold*, _italic_,
/// ~strikethrough~, `code` and ```code blocks```. Messenger keeps the markers in the message and
/// formats it when showing it, so Hermes does the same.
enum MessageFormatting {
    struct Style: OptionSet {
        let rawValue: Int
        static let bold = Style(rawValue: 1 << 0)
        static let italic = Style(rawValue: 1 << 1)
        static let strikethrough = Style(rawValue: 1 << 2)
        static let code = Style(rawValue: 1 << 3)
    }

    struct Span {
        /// The formatted text, without its markers.
        let range: NSRange
        let style: Style
    }

    /// The formatted parts of the text and the markers to hide, in UTF-16 offsets of the text.
    /// Nothing in `protected` (links, tagged names) is read as a marker, so a URL's underscores stay.
    static func parse(_ text: String, protected: [NSRange] = []) -> (spans: [Span], markers: [NSRange]) {
        let chars = Array(text.utf16)
        var spans: [Span] = []
        var markers: [NSRange] = []
        // Characters no later marker may use: protected ranges, markers, and code (which isn't
        // formatted further).
        var taken = [Bool](repeating: false, count: chars.count)
        for range in protected where range.location >= 0 && NSMaxRange(range) <= chars.count {
            for index in range.location..<NSMaxRange(range) { taken[index] = true }
        }

        func isFree(_ range: Range<Int>) -> Bool { !range.contains { taken[$0] } }
        func take(_ range: Range<Int>) { for index in range { taken[index] = true } }
        func add(open: Range<Int>, close: Range<Int>, style: Style, takesContent: Bool) {
            spans.append(Span(range: NSRange(location: open.upperBound, length: close.lowerBound - open.upperBound), style: style))
            markers.append(NSRange(location: open.lowerBound, length: open.count))
            markers.append(NSRange(location: close.lowerBound, length: close.count))
            take(open)
            take(close)
            if takesContent { take(open.upperBound..<close.lowerBound) }
        }

        // Code blocks first: they may span lines, and nothing inside them is formatted.
        let fence: [UInt16] = Array("```".utf16)
        let newline = UInt16(0x0A)
        func fenceAt(_ index: Int) -> Bool {
            index + 3 <= chars.count && Array(chars[index..<index + 3]) == fence
        }
        var index = 0
        while index < chars.count {
            guard fenceAt(index), isFree(index..<index + 3) else { index += 1; continue }
            var close = index + 4
            while close + 3 <= chars.count, !(fenceAt(close) && isFree(close..<close + 3)) { close += 1 }
            guard close + 3 <= chars.count else { break }
            // A line break right inside a fence belongs to it, so the block has no empty first or last line.
            var open = index..<index + 3
            var closing = close..<close + 3
            if chars[open.upperBound] == newline, open.upperBound + 1 < closing.lowerBound {
                open = open.lowerBound..<open.upperBound + 1
            }
            if chars[closing.lowerBound - 1] == newline, open.upperBound < closing.lowerBound - 1 {
                closing = closing.lowerBound - 1..<closing.upperBound
            }
            add(open: open, close: closing, style: .code, takesContent: true)
            index = closing.upperBound
        }

        // Then the one-character markers, each in its own pass so they can nest (*_this_*).
        for (marker, style) in [("`", Style.code), ("*", .bold), ("_", .italic), ("~", .strikethrough)] {
            let mark = marker.utf16.first!
            var index = 0
            while index < chars.count {
                guard chars[index] == mark, !taken[index], opens(chars, at: index, mark: mark) else {
                    index += 1
                    continue
                }
                // The nearest marker on the same line that can close it.
                var close = index + 2
                var found: Int?
                while close < chars.count, chars[close] != newline {
                    if chars[close] == mark, !taken[close], closes(chars, at: close, mark: mark) {
                        found = close
                        break
                    }
                    close += 1
                }
                guard let found, isFree(index + 1..<found) || style != .code else {
                    index += 1
                    continue
                }
                add(open: index..<index + 1, close: found..<found + 1, style: style, takesContent: style == .code)
                index = found + 1
            }
        }
        return (spans, markers.sorted { $0.location < $1.location })
    }

    /// The text as it reads formatted, without its markers: for one-line places like the chat
    /// list and notifications.
    static func plainText(_ text: String) -> String {
        let markers = parse(text, protected: links(in: text).map(\.range)).markers
        guard !markers.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for marker in markers.reversed() {
            result.deleteCharacters(in: marker)
        }
        return result as String
    }

    /// Formats `string` (whose links and tagged names are already set) and removes the markers.
    /// Code is set in the monospaced font on a faint `color` background.
    static func apply(to string: NSMutableAttributedString, color: NSColor, protected: [NSRange]) {
        let (spans, markers) = parse(string.string, protected: protected)
        guard !markers.isEmpty else { return }
        // Code first, so bold or italic code keeps the monospaced font.
        for span in spans.sorted(by: { $0.style.contains(.code) && !$1.style.contains(.code) }) {
            if span.style.contains(.code) {
                string.enumerateAttribute(.font, in: span.range) { value, range, _ in
                    let size = (value as? NSFont)?.pointSize ?? NSFont.systemFontSize
                    string.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), range: range)
                }
                string.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.12), range: span.range)
            }
            for (trait, flag) in [(NSFontTraitMask.boldFontMask, Style.bold), (.italicFontMask, .italic)] where span.style.contains(flag) {
                string.enumerateAttribute(.font, in: span.range) { value, range, _ in
                    guard let font = value as? NSFont else { return }
                    string.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: trait), range: range)
                }
            }
            if span.style.contains(.strikethrough) {
                string.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.range)
                string.addAttribute(.strikethroughColor, value: color, range: span.range)
            }
        }
        // From the end, so the earlier offsets still hold; the other attributes move with the text.
        for marker in markers.reversed() {
            string.deleteCharacters(in: marker)
        }
    }

    static func links(in text: String) -> [NSTextCheckingResult] {
        detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    // MARK: - Where a marker may stand

    /// An opening marker follows the start, a space or punctuation (not a letter: snake_case
    /// stays) and is followed by text (not a space: "* item" is a list, "2 * 3" a sum).
    private static func opens(_ chars: [UInt16], at index: Int, mark: UInt16) -> Bool {
        guard index + 1 < chars.count, !isSpace(chars[index + 1]), chars[index + 1] != mark else { return false }
        return index == 0 || (!isWordCharacter(chars[index - 1]) && chars[index - 1] != mark)
    }

    /// A closing marker follows text and is followed by the end, a space or punctuation.
    private static func closes(_ chars: [UInt16], at index: Int, mark: UInt16) -> Bool {
        guard !isSpace(chars[index - 1]), chars[index - 1] != mark else { return false }
        return index + 1 == chars.count || (!isWordCharacter(chars[index + 1]) && chars[index + 1] != mark)
    }

    private static func isSpace(_ char: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(char) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// Letters and digits; half of a surrogate pair (an emoji) is not.
    private static func isWordCharacter(_ char: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(char) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}
