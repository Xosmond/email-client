import Foundation
import SwiftSoup

/// Output of the sanitizer.
public struct SanitizedHTML: Sendable, Equatable {
    /// `<style>` blocks from the original `<head>`, re-serialized.
    public var headStyles: String
    /// Inner HTML of the sanitized `<body>`.
    public var body: String
    /// Whether the message references images on the network (blocked by default).
    public var hasRemoteImages: Bool
    /// 1×1 / hidden remote images removed regardless of the remote-image setting.
    public var removedTrackers: Int
    /// href → visible link text, used to warn when the text shows a different URL.
    public var links: [String: String]
}

/// Allowlist HTML sanitizer for mail bodies (SwiftSoup).
///
/// Defense in depth: the reader also disables JavaScript, cancels every navigation and applies a
/// strict CSP. The sanitizer removes active content and anything that would load or navigate.
public enum HTMLSanitizer {
    /// Removed together with everything inside them.
    static let droppedTags: Set<String> = [
        "script", "iframe", "frame", "frameset", "object", "embed", "applet", "param", "form", "input",
        "button", "select", "option", "optgroup", "textarea", "base", "meta", "link", "title", "svg", "math",
        "template", "noscript", "video", "audio", "source", "track", "canvas", "portal", "dialog", "xml",
        "head", // handled separately; its <style> blocks are extracted first
    ]

    /// Kept. Anything not here and not dropped is unwrapped (its children stay).
    static let allowedTags: Set<String> = [
        "a", "abbr", "address", "article", "aside", "b", "bdi", "bdo", "big", "blockquote", "br", "caption",
        "center", "cite", "code", "col", "colgroup", "dd", "del", "details", "dfn", "div", "dl", "dt", "em",
        "figcaption", "figure", "font", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "i", "img",
        "ins", "kbd", "li", "main", "mark", "nav", "ol", "p", "pre", "q", "rp", "rt", "ruby", "s", "samp",
        "section", "small", "span", "strike", "strong", "style", "sub", "summary", "sup", "table", "tbody",
        "td", "tfoot", "th", "thead", "time", "tr", "tt", "u", "ul", "var", "wbr", "html", "body", "label",
        "picture", "legend", "fieldset", "map", "area",
    ]

    static let allowedAttributes: Set<String> = [
        "align", "alt", "bgcolor", "border", "cellpadding", "cellspacing", "class", "color", "colspan", "dir",
        "face", "height", "href", "hspace", "lang", "rowspan", "size", "src", "style", "summary", "title",
        "valign", "vspace", "width", "start", "type", "reversed", "abbr", "scope", "headers", "nowrap",
        "background", "datetime", "cite", "span", "frame", "rules",
    ]

    static let allowedLinkSchemes: Set<String> = ["http", "https", "mailto", "tel"]
    static let allowedDataImageTypes = ["data:image/png", "data:image/jpeg", "data:image/jpg", "data:image/gif",
                                        "data:image/webp"]

    public static func sanitize(_ html: String) -> SanitizedHTML {
        guard let doc = try? SwiftSoup.parse(html) else {
            return SanitizedHTML(headStyles: "", body: escape(html), hasRemoteImages: false, removedTrackers: 0, links: [:])
        }
        var hasRemote = false
        var trackers = 0
        var links: [String: String] = [:]

        // 1. Keep only <style> from <head>.
        var headStyles = ""
        if let head = doc.head() {
            for style in (try? head.select("style").array()) ?? [] {
                if let css = try? style.html() {
                    if containsRemoteURL(css) { hasRemote = true }
                    headStyles += "<style>\(css)</style>\n"
                }
            }
            for child in head.children().array() { try? child.remove() }
        }

        guard let body = doc.body() else {
            return SanitizedHTML(headStyles: headStyles, body: "", hasRemoteImages: hasRemote, removedTrackers: 0, links: [:])
        }

        // 2. Drop dangerous elements with their content.
        for el in (try? body.getAllElements().array()) ?? [] where el !== body {
            if droppedTags.contains(el.tagName().lowercased()) { try? el.remove() }
        }

        // 3. Unwrap unknown elements, filter attributes.
        for el in (try? body.getAllElements().array()) ?? [] where el !== body {
            let tag = el.tagName().lowercased()
            guard el.parent() != nil else { continue } // already detached
            if !allowedTags.contains(tag) {
                _ = try? el.unwrap()
                continue
            }
            for attr in el.getAttributes()?.asList() ?? [] {
                let key = attr.getKey().lowercased()
                let value = attr.getValue()
                if key.hasPrefix("on") || !allowedAttributes.contains(key) {
                    _ = try? el.removeAttr(attr.getKey())
                    continue
                }
                switch key {
                case "href":
                    if tag == "a" || tag == "area", let safe = safeLink(value) {
                        _ = try? el.attr("href", safe)
                    } else {
                        _ = try? el.removeAttr(attr.getKey())
                    }
                case "src":
                    if tag != "img" { _ = try? el.removeAttr(attr.getKey()) }
                case "background":
                    let v = value.trimmingCharacters(in: .whitespaces).lowercased()
                    if isRemote(v) { hasRemote = true } else if !v.hasPrefix("cid:") { _ = try? el.removeAttr(attr.getKey()) }
                case "style":
                    if value.lowercased().contains("expression(") || value.lowercased().contains("javascript:") {
                        _ = try? el.removeAttr(attr.getKey())
                    } else if containsRemoteURL(value) {
                        hasRemote = true
                    }
                case "cite":
                    if !isRemote(value.lowercased()) { _ = try? el.removeAttr(attr.getKey()) }
                default:
                    break
                }
            }

            if tag == "img" {
                let src = ((try? el.attr("src")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = src.lowercased()
                if lower.hasPrefix("cid:") {
                    continue
                } else if allowedDataImageTypes.contains(where: { lower.hasPrefix($0) }) {
                    continue
                } else if isRemote(lower) {
                    if isTrackingPixel(el) {
                        trackers += 1
                        try? el.remove()
                    } else {
                        hasRemote = true
                        if lower.hasPrefix("//") { _ = try? el.attr("src", "https:" + src) }
                        if lower.hasPrefix("http:") { _ = try? el.attr("src", "https:" + src.dropFirst(5)) }
                    }
                } else {
                    try? el.remove()
                }
            }

            if tag == "a", let href = try? el.attr("href"), !href.isEmpty {
                let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if links[href] == nil || LinkSafety.looksLikeURL(text) { links[href] = text }
            }
        }

        let bodyHTML = (try? body.html()) ?? ""
        return SanitizedHTML(headStyles: headStyles, body: bodyHTML, hasRemoteImages: hasRemote,
                             removedTrackers: trackers, links: links)
    }

    /// Returns the href to keep, or nil to drop it. Control characters and whitespace are removed
    /// before the scheme check so `java\tscript:` cannot slip through.
    static func safeLink(_ raw: String) -> String? {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != " " })
        guard let colon = cleaned.firstIndex(of: ":") else { return nil } // relative or fragment: nowhere to go
        let scheme = cleaned[..<colon].lowercased()
        guard allowedLinkSchemes.contains(scheme) else { return nil }
        return cleaned
    }

    static func isRemote(_ lower: String) -> Bool {
        lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//")
    }

    static func containsRemoteURL(_ css: String) -> Bool {
        let compact = css.lowercased().replacingOccurrences(of: " ", with: "")
        return compact.contains("url(http") || compact.contains("url('http") || compact.contains("url(\"http")
            || compact.contains("url(//") || compact.contains("@import")
    }

    /// 1×1 (or 0×0) and hidden images: the classic open-tracking beacon.
    static func isTrackingPixel(_ el: Element) -> Bool {
        func tiny(_ v: String) -> Bool {
            let n = v.lowercased().replacingOccurrences(of: "px", with: "").trimmingCharacters(in: .whitespaces)
            return n == "0" || n == "1"
        }
        let w = (try? el.attr("width")) ?? ""
        let h = (try? el.attr("height")) ?? ""
        if tiny(w) || tiny(h) { return true }
        let style = ((try? el.attr("style")) ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        if style.contains("display:none") || style.contains("visibility:hidden") { return true }
        for prop in ["width:", "height:", "max-width:", "max-height:"] {
            if let r = style.range(of: prop) {
                let value = style[r.upperBound...].prefix { $0 != ";" }
                if tiny(String(value)) { return true }
            }
        }
        return false
    }

    public static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Plain-text body → safe HTML with clickable http(s) links.
    public static func html(fromPlainText text: String) -> String {
        let escaped = escape(text)
        let pattern = #"https?://[^\s<>"]+"#
        let linked: String
        if let regex = try? NSRegularExpression(pattern: pattern) {
            linked = regex.stringByReplacingMatches(in: escaped, range: NSRange(escaped.startIndex..., in: escaped),
                                                    withTemplate: "<a href=\"$0\">$0</a>")
        } else {
            linked = escaped
        }
        return "<div class=\"gato-plain\">\(linked)</div>"
    }

    /// Visible text of an HTML document (for previews and search).
    public static func plainText(fromHTML html: String) -> String {
        guard let doc = try? SwiftSoup.parse(html) else { return html }
        _ = try? doc.select("style, script, head, title").remove()
        return (try? doc.body()?.text()) ?? ""
    }
}
