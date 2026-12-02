import Foundation
import Testing
@testable import GatoCore

@Suite("Sanitizer, CSP and link safety")
struct ReaderSecurityTests {
    static let hostile = """
    <html><head>
      <meta http-equiv="refresh" content="0;url=https://evil.example">
      <base href="https://evil.example/">
      <link rel="stylesheet" href="https://evil.example/x.css">
      <style>body{color:#123}</style>
      <script>alert('head')</script>
    </head>
    <body onload="steal()">
      <script>alert(1)</script>
      <iframe src="https://evil.example"></iframe>
      <object data="x.swf"></object>
      <embed src="x.swf">
      <form action="https://evil.example/login"><input name="password"><button>Entrar</button></form>
      <meta http-equiv="refresh" content="0;url=https://evil.example">
      <svg><script>alert(2)</script></svg>
      <p onclick="steal()" style="color:red" id="x">Hola <b onmouseover="x()">mundo</b></p>
      <a href="javascript:alert(1)">uno</a>
      <a href=" JaVa&#x09;Script:alert(1)">dos</a>
      <a href="data:text/html;base64,PHNjcmlwdD4=">tres</a>
      <a href="https://banco.example/login" target="_blank">https://mibanco.com</a>
      <a href="mailto:ana@example.com">correo</a>
      <img src="cid:logo@gato" alt="logo">
      <img src="data:image/png;base64,iVBORw0KGgo=" alt="inline">
      <img src="data:text/html;base64,PHNjcmlwdD4=" alt="bad">
      <img src="https://cdn.example/foto.jpg" alt="foto">
      <img src="https://track.example/open.gif" width="1" height="1">
      <img src="https://track.example/open2.gif" style="width:1px;height:1px">
      <custom-tag>texto conservado</custom-tag>
    </body></html>
    """

    @Test func stripsDangerousElements() {
        let s = HTMLSanitizer.sanitize(Self.hostile)
        let all = (s.headStyles + s.body).lowercased()
        for needle in ["<script", "<iframe", "<object", "<embed", "<form", "<input", "<button", "<base", "<meta",
                       "<link", "<svg", "alert(", "http-equiv", "refresh"] {
            #expect(!all.contains(needle), "found \(needle)")
        }
        #expect(s.headStyles.contains("body{color:#123}"))
        #expect(s.body.contains("Hola"))
        #expect(s.body.contains("texto conservado"))
        #expect(!all.contains("custom-tag"))
    }

    @Test func stripsEventHandlersAndBadURLs() {
        let s = HTMLSanitizer.sanitize(Self.hostile)
        let body = s.body.lowercased()
        #expect(!body.contains("onclick"))
        #expect(!body.contains("onmouseover"))
        #expect(!body.contains("onload"))
        #expect(!body.contains("javascript:"))
        #expect(!body.contains("data:text/html"))
        #expect(!body.contains("target="))
        #expect(!body.contains("id=\"x\""))
        #expect(body.contains("style=\"color:red\""))
        #expect(body.contains("href=\"https://banco.example/login\""))
        #expect(body.contains("href=\"mailto:ana@example.com\""))
        #expect(body.contains("src=\"cid:logo@gato\""))
        #expect(body.contains("src=\"data:image/png;base64"))
    }

    @Test func remoteImagesAndTrackers() {
        let s = HTMLSanitizer.sanitize(Self.hostile)
        #expect(s.hasRemoteImages)
        #expect(s.removedTrackers == 2)
        #expect(!s.body.contains("track.example"))
        #expect(s.body.contains("cdn.example/foto.jpg")) // kept, but blocked by CSP until "Mostrar"
        #expect(!HTMLSanitizer.sanitize("<p>hola</p><img src=\"cid:a\">").hasRemoteImages)
        #expect(HTMLSanitizer.sanitize("<div style=\"background:url(https://x.example/a.png)\">x</div>").hasRemoteImages)
    }

    @Test func linkTextMap() {
        let s = HTMLSanitizer.sanitize(Self.hostile)
        #expect(s.links["https://banco.example/login"] == "https://mibanco.com")
    }

    @Test func cspInjection() {
        let s = HTMLSanitizer.sanitize(Self.hostile)
        let blocked = ReaderDocument.build(s, allowRemoteImages: false)
        let csp = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; img-src cid: data:; font-src data:\">"
        #expect(blocked.contains(csp))
        // The CSP is the first thing in <head>, before any content from the message.
        let head = blocked.range(of: "<head>")!.upperBound
        let cspPos = blocked.range(of: csp)!.lowerBound
        #expect(blocked[head..<cspPos].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(blocked.components(separatedBy: "Content-Security-Policy").count == 2)
        #expect(blocked.range(of: "body{color:#123}")!.lowerBound > cspPos)

        let allowed = ReaderDocument.build(s, allowRemoteImages: true)
        #expect(allowed.contains("img-src cid: data: https:;"))
        #expect(!blocked.contains("https:;"))
        #expect(ReaderDocument.contentSecurityPolicy(allowRemoteImages: false)
                == "default-src 'none'; style-src 'unsafe-inline'; img-src cid: data:; font-src data:")
    }

    @Test func plainTextBodyIsEscapedAndLinked() {
        let (doc, _) = ReaderDocument.build(html: nil, text: "Hola <script>x</script>\nhttps://gato.example/a?b=1",
                                            allowRemoteImages: false)
        #expect(!doc.contains("<script>"))
        #expect(doc.contains("&lt;script&gt;"))
        #expect(doc.contains("<a href=\"https://gato.example/a?b=1\">"))
    }

    @Test func linkSafety() {
        let mismatch = LinkSafety.inspect(url: URL(string: "https://banco.example/login")!, linkText: "https://mibanco.com")
        #expect(mismatch.warnings.contains(.textShowsDifferentDomain(shown: "mibanco.com", actual: "banco.example")))
        #expect(mismatch.isSuspicious)

        let same = LinkSafety.inspect(url: URL(string: "https://www.github.com/x")!, linkText: "github.com")
        #expect(same.warnings.isEmpty)
        let sub = LinkSafety.inspect(url: URL(string: "https://mail.github.com/x")!, linkText: "github.com")
        #expect(sub.warnings.isEmpty)
        let plainText = LinkSafety.inspect(url: URL(string: "https://x.example")!, linkText: "Ver factura")
        #expect(plainText.warnings.isEmpty)

        let puny = LinkSafety.inspect(url: URL(string: "https://xn--pple-43d.com/")!, linkText: "Apple")
        #expect(puny.warnings.contains(.punycode(host: "xn--pple-43d.com")))

        let creds = LinkSafety.inspect(url: URL(string: "https://paypal.com@evil.example/")!, linkText: nil)
        #expect(creds.warnings.contains(.embeddedCredentials))
    }
}
