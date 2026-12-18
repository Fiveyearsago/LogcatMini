import SwiftUI
import AppKit
import WebKit
import JavaScriptCore

enum ReportRenderer {
    private static let parser: String = {
        let bundle = Bundle.main.url(forResource:"LogcatMini_LogcatMini",withExtension:"bundle")
            .flatMap { Bundle(url:$0) } ?? Bundle.module
        guard let url = bundle.url(forResource: "marked.min", withExtension: "js", subdirectory: "Analysis") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }()

    static func html(_ text: String, dark: Bool, scale: Int) -> String {
        let ctx = JSContext()
        ctx?.evaluateScript(parser)
        ctx?.evaluateScript(#"""
        function render(source) {
          const renderer = new marked.Renderer();
          const escape = v => v.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;").replace(/"/g,"&quot;");
          renderer.html = t => escape(t.text);
          renderer.image = t => {
            const src=t.href.trim();
            if (/^(?:[a-z][a-z0-9+.-]*:|[\/\\])/i.test(src)) return escape(t.text || "外部图片已阻止");
            return '<img loading="lazy" src="'+escape(src)+'" alt="'+escape(t.text)+'">';
          };
          renderer.link = function(t) {
            const text=this.parser.parseInline(t.tokens);
            if (/^(?!https?:)[a-z][a-z0-9+.-]*:/i.test(t.href)||t.href.startsWith("//")) return text;
            return '<a href="'+escape(t.href)+'">'+text+'</a>';
          };
          let index=0;
          renderer.heading = function(t) {
            const id="section-"+index++;
            return '<h'+t.depth+' id="'+id+'">'+this.parser.parseInline(t.tokens)+'</h'+t.depth+'>';
          };
          renderer.code = t => {
            const language=(t.lang||"").toLowerCase();
            const code=escape(t.text).replace(/(--[^\n]*|\/\/[^\n]*|^#[^\n]*|'[^'\n]*'|&quot;.*?&quot;|\b(?:select|from|as|where|between|case|when|then|end|with|by|group|having|order|and|or|limit|join|on|distinct|count|sum|avg|true|false|null|let|const|val|var|func|return|class|def|if|else|import|for|in)\b)/gim,
              v=>'<span class="'+(/^(--|\/\/|#)/.test(v)?"comment":/^['&]/.test(v)?"literal":"keyword")+'">'+v+'</span>');
            return '<pre><small>'+escape(language)+'</small><code>'+code+'</code></pre>';
          };
          return marked.parse(source,{gfm:true,renderer:renderer});
        }
        """#)
        let rendered = ctx?.objectForKeyedSubscript("render")?.call(withArguments: [text])
        let fallback = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let body = rendered?.isString == true ? rendered!.toString()! : "<pre>" + fallback + "</pre>"
        return """
        <!doctype html><html lang="zh"><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src lm-doc:; base-uri 'none'; form-action 'none'">
        <style>
        :root{color-scheme:\(dark ? "dark" : "light");--fg:\(dark ? "#e0e5ed" : "#1f2935");--paper:\(dark ? "#1c2129" : "#fff");--muted:\(dark ? "#aebdce" : "#56677b");--line:\(dark ? "#39434f" : "#dce3ea");--tint:\(dark ? "#262e38" : "#f3f6f9");--blue:\(dark ? "#8ac4ff" : "#155ca8");--green:\(dark ? "#92dbb6" : "#126f53")}
        body{margin:0;background:var(--paper);color:var(--fg);font:\(scale)px/1.8 -apple-system,"PingFang SC",sans-serif;overflow-wrap:anywhere}
        article{padding:12px 5% 56px;max-width:1150px;margin:auto}
        h1,h2,h3,h4{line-height:1.45;letter-spacing:-.02em;scroll-margin-top:14px} h1{font-size:1.52em} h2{font-size:1.3em;margin:1.6em 0 .6em;padding-bottom:6px;border-bottom:1px solid var(--line)}h3{font-size:1.14em}
        p,li{margin:.5em 0}ol,ul{padding-left:1.65em}li::marker,a,.keyword{color:var(--blue)}
        a{text-decoration:none}a:hover{text-decoration:underline}blockquote{background:var(--tint);border-left:3px solid var(--blue);padding:4px 15px;margin:12px 0}
        table{display:block;overflow-x:auto;width:100%;border-collapse:collapse;font-size:.92em;line-height:1.6;font-variant-numeric:tabular-nums}
        th,td{padding:8px 11px;border:1px solid var(--line);min-width:4em;max-width:36em;width:max-content;white-space:normal;word-break:normal;overflow-wrap:normal}
        th{background:var(--tint);font-weight:600;white-space:nowrap}tr:hover{background:var(--tint)}
        code,pre{font-family:ui-monospace,Menlo,monospace;font-size:.92em;background:var(--tint);border-radius:5px} code{padding:2px 4px}pre{overflow:auto;padding:12px 15px;line-height:1.65}pre code{font-size:inherit;padding:0}pre small{display:block;float:right;color:var(--muted)}.literal{color:var(--green)}.comment{color:var(--muted)}
        img{max-width:100%;max-height:640px;object-fit:contain;border-radius:6px}hr{border:0;border-top:1px solid var(--line)}
        </style><article>\(body)</article></html>
        """
    }
}

struct AnalysisMarkdown: NSViewRepresentable {
    let root, file: URL
    let content: String
    let dark: Bool
    let size: Int
    let anchor: Int?
    let find: String
    let findID: Int
    let open: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(context.coordinator, forURLScheme: "lm-doc")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsMagnification = true
        web.setValue(false, forKey: "drawsBackground")
        return web
    }
    func updateNSView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if c.rendered != content || c.file != file || c.dark != dark || c.size != size {
            c.rendered = content; c.file = file; c.dark = dark; c.size = size; c.loaded = false
            c.generation = UUID()
            let token = c.generation
            let directory = (ProjectFiles.relative(file, to:root) as NSString).deletingLastPathComponent
            let base = URL(string:"lm-doc://project/")!.appendingPathComponent(directory,isDirectory:true)
            let source = content, isDark = dark, pointSize = size
            Task { @MainActor [weak c,weak web] in
                let html = await Task.detached { ReportRenderer.html(source, dark: isDark, scale: pointSize) }.value
                guard let c, token == c.generation else { return }
                web?.loadHTMLString(html, baseURL: base)
            }
        } else if c.loaded { c.position(web) }
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        var parent: AnalysisMarkdown
        var generation = UUID(), rendered = "", dark = false, loaded = false, size = 0, lastSearch = -1
        var file: URL?, lastAnchor: Int?
        init(_ value: AnalysisMarkdown) { parent = value }
        func position(_ web: WKWebView) {
            if parent.anchor != lastAnchor {
                lastAnchor = parent.anchor
                if let anchor = lastAnchor {
                    web.evaluateJavaScript("document.getElementById('section-\(anchor)')?.scrollIntoView()")
                }
            }
            if lastSearch != parent.findID {
                lastSearch = parent.findID
                web.find(parent.find, configuration: WKFindConfiguration()) { _ in }
            }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true; lastAnchor = nil; lastSearch = -1; position(webView)
        }
        func resolve(_ url: URL) -> URL? {
            guard url.scheme == "lm-doc", url.host == "project" else { return nil }
            let result = parent.root.appendingPathComponent(url.path).standardizedFileURL
            return ProjectFiles.inside(result, root: parent.root) ? result : nil
        }
        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            let media = ["png":"image/png","jpg":"image/jpeg","jpeg":"image/jpeg","gif":"image/gif","webp":"image/webp"]
            guard let url = task.request.url, let local = resolve(url), let mime = media[local.pathExtension.lowercased()],
                  let bytes = try? ProjectFiles.read(local, limit: 12 * 1_048_576) else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
            task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: bytes.count, textEncodingName: nil))
            task.didReceive(bytes); task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if action.navigationType == .linkActivated {
                if ["http","https"].contains(url.scheme) { NSWorkspace.shared.open(url) }
                else if let local = resolve(url) {
                    if let fragment = url.fragment {
                        let safe = (try? JSONEncoder().encode(fragment)).flatMap { String(data: $0, encoding: .utf8) } ?? "''"
                        webView.evaluateJavaScript("Array.from(document.querySelectorAll('h1,h2,h3,h4,h5,h6')).find(x=>x.id===\(safe)||x.textContent.trim().toLowerCase().replace(/\\s+/g,'-')===decodeURIComponent(\(safe)))?.scrollIntoView()")
                    } else { parent.open(local) }
                }
                decisionHandler(.cancel)
            } else { decisionHandler(["about","lm-doc"].contains(url.scheme) && action.targetFrame?.isMainFrame == true ? .allow : .cancel) }
        }
    }
}
