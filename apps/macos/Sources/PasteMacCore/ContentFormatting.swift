import AppKit
import PasteCoreBridge

/// Keep only the four supported styles. Never render arbitrary clipboard HTML
/// or replace the plain-text representation with a different RTF body.
enum TextFormat: String, CaseIterable {
    case bold, italic, underline, strikethrough

    var label: String {
        switch self {
        case .bold: "粗体 ⌘B"
        case .italic: "斜体 ⌘I"
        case .underline: "下划线 ⌘U"
        case .strikethrough: "删除线"
        }
    }

    typealias Attributes = [NSAttributedString.Key: Any]

    static func styles(_ attributes: Attributes) -> Set<Self> {
        let traits = (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
        var result = Set<Self>()
        if traits.contains(.bold) { result.insert(.bold) }
        if traits.contains(.italic) { result.insert(.italic) }
        if (attributes[.underlineStyle] as? Int ?? 0) != 0 { result.insert(.underline) }
        if (attributes[.strikethroughStyle] as? Int ?? 0) != 0 { result.insert(.strikethrough) }
        return result
    }

    static func attributes(_ styles: Set<Self>, size: CGFloat = 13.5) -> Attributes {
        var font = NSFont.systemFont(ofSize: size, weight: styles.contains(.bold) ? .bold : .regular)
        if styles.contains(.italic) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        var result: Attributes = [.font: font]
        if styles.contains(.underline) { result[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if styles.contains(.strikethrough) { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return result
    }

    static func normalized(_ source: NSAttributedString, size: CGFloat = 13.5,
                           toggle: TextFormat? = nil, enabled: Bool = false) -> NSAttributedString {
        let result = NSMutableAttributedString(string: source.string)
        source.enumerateAttributes(in: NSRange(location: 0, length: source.length)) { attributes, range, _ in
            var selected = styles(attributes)
            if let toggle {
                if enabled { selected.insert(toggle) } else { selected.remove(toggle) }
            }
            result.setAttributes(Self.attributes(selected, size: size), range: range)
        }
        return result
    }

    static func decode(_ text: String, rich: RichPayload?, size: CGFloat = 13.5) -> NSAttributedString {
        guard let rich, rich.format == .rtf, let decoded = readRTF(rich.data, matching: text) else {
            return NSAttributedString(string: text, attributes: attributes([], size: size))
        }
        return normalized(decoded, size: size)
    }

    // AppKit encodes these paragraph endings as a single LF. Reinsert the
    // original units in order so later UTF-16 offsets already include each CRLF.
    private static let paragraphEnd = try! NSRegularExpression(pattern: "\r\n?|\u{2029}")

    private static func readRTF(_ data: Data, matching text: String) -> NSAttributedString? {
        guard let decoded = NSAttributedString(rtf: data, documentAttributes: nil) else { return nil }
        if decoded.string.utf16.elementsEqual(text.utf16) { return decoded }
        let original = text as NSString
        let range = NSRange(location: 0, length: original.length)
        let folded = paragraphEnd.stringByReplacingMatches(in: text, range: range, withTemplate: "\n")
        guard decoded.string.utf16.elementsEqual(folded.utf16) else { return nil }
        let restored = NSMutableAttributedString(attributedString: decoded)
        for match in paragraphEnd.matches(in: text, range: range) {
            let newline = NSRange(location: match.range.location, length: 1)
            restored.replaceCharacters(in: newline, with: original.substring(with: match.range))
        }
        return restored
    }

    enum EncodingError: Error { case lossy }

    static func payload(_ content: NSAttributedString) throws -> RichPayload? {
        guard !content.string.utf16.contains(0) else { throw EncodingError.lossy }
        let range = NSRange(location: 0, length: content.length)
        var styled = false
        content.enumerateAttributes(in: range) { attributes, _, stop in
            styled = !styles(attributes).isEmpty
            stop.pointee = ObjCBool(styled)
        }
        guard styled else { return nil }
        let data = try content.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        guard readRTF(data, matching: content.string) != nil else { throw EncodingError.lossy }
        return RichPayload(format: .rtf, data: data)
    }
}
