import Foundation

/// Builds the final HTML loaded into the secure reader: CSP first, then our base styles,
/// then the sanitized message.
public enum ReaderDocument {
    /// `default-src 'none'; style-src 'unsafe-inline'; img-src cid: data:; font-src data:`,
    /// with `https:` added to img-src only after the user taps "Mostrar".
    public static func contentSecurityPolicy(allowRemoteImages: Bool) -> String {
        let img = allowRemoteImages ? "cid: data: https:" : "cid: data:"
        return "default-src 'none'; style-src 'unsafe-inline'; img-src \(img); font-src data:"
    }

    public static let baseStyle = """
    html{-webkit-text-size-adjust:100%;}
    body{margin:0;padding:0 18px 24px;font:15px/1.5 -apple-system,system-ui,sans-serif;color:#15171C;background:#FFFFFF;overflow-wrap:anywhere;}
    img{max-width:100% !important;height:auto !important;}
    table{max-width:100% !important;}
    table[width],td[width],th[width]{width:auto !important;}
    td,th{word-break:break-word;}
    a{color:#4F46E5;}
    blockquote{margin:8px 0;padding-left:12px;border-left:3px solid #E3E4E8;color:#62666F;}
    pre,.gato-plain{white-space:pre-wrap;font:inherit;margin:0;}
    """

    public static func build(_ sanitized: SanitizedHTML, allowRemoteImages: Bool) -> String {
        let csp = contentSecurityPolicy(allowRemoteImages: allowRemoteImages)
        return """
        <!DOCTYPE html>
        <html><head>
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light">
        <meta name="referrer" content="no-referrer">
        <style>\(baseStyle)</style>
        \(sanitized.headStyles)</head>
        <body>\(sanitized.body)</body></html>
        """
    }

    /// Convenience: sanitize HTML (or wrap plain text) and build the document.
    public static func build(html: String?, text: String?, allowRemoteImages: Bool) -> (document: String, sanitized: SanitizedHTML) {
        let source = html ?? HTMLSanitizer.html(fromPlainText: text ?? "")
        let sanitized = HTMLSanitizer.sanitize(source)
        return (build(sanitized, allowRemoteImages: allowRemoteImages), sanitized)
    }
}

/// Inspection of a tapped link before it is opened outside the app.
public struct LinkInspection: Sendable, Equatable {
    public enum Warning: Sendable, Equatable {
        /// The link text shows a URL/domain different from the real destination.
        case textShowsDifferentDomain(shown: String, actual: String)
        /// The host has IDNA (xn--) labels or non-ASCII characters: possible homograph.
        case punycode(host: String)
        /// `user@host` style URL that hides the real host.
        case embeddedCredentials
        /// Not http(s): mailto, tel.
        case nonWebScheme(String)
    }

    public var url: URL
    public var host: String?
    public var warnings: [Warning]

    public var isSuspicious: Bool {
        warnings.contains { if case .nonWebScheme = $0 { false } else { true } }
    }
}

public enum LinkSafety {
    /// Does this link text look like a URL or a bare domain?
    public static func looksLikeURL(_ text: String) -> Bool {
        host(fromDisplayedText: text) != nil
    }

    static func host(fromDisplayedText text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") {
            return URL(string: t)?.host?.lowercased()
        }
        let candidate = t.split(separator: "/").first.map(String.init) ?? t
        let labels = candidate.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2, tld.allSatisfy(\.isLetter),
              !candidate.contains("@") else { return nil }
        return candidate
    }

    static func stripWWW(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public static func inspect(url: URL, linkText: String?) -> LinkInspection {
        var warnings: [LinkInspection.Warning] = []
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host(percentEncoded: false)?.lowercased()
        if scheme != "http" && scheme != "https" { warnings.append(.nonWebScheme(scheme)) }
        if url.user != nil { warnings.append(.embeddedCredentials) }
        if let host {
            let hasIDN = host.split(separator: ".").contains { $0.hasPrefix("xn--") }
            let nonASCII = host.unicodeScalars.contains { !$0.isASCII }
            if hasIDN || nonASCII { warnings.append(.punycode(host: host)) }
            if let text = linkText, let shown = self.host(fromDisplayedText: text) {
                let a = stripWWW(shown), b = stripWWW(host)
                if a != b && !b.hasSuffix("." + a) {
                    warnings.append(.textShowsDifferentDomain(shown: shown, actual: host))
                }
            }
        }
        return LinkInspection(url: url, host: host, warnings: warnings)
    }
}
