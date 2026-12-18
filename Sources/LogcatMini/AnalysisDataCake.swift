import AppKit
import WebKit
import SwiftUI

/// Use DataCake's own authenticated query console. The app never requests browser cookies,
/// passwords or a network token. The integration can only address the query UI on its exact origin.
@MainActor final class AnalysisDataCake: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let console = URL(string: "https://www.datacake.cloud/data-analysis/query")!
    @Published private(set) var location = ""
    @Published var message = "登录由 DataCake 完成。首次使用请在下方打开查询页。"
    @Published var opened = false
    @Published var working = false
    private(set) var submitted: String?
    private(set) var web: WKWebView?
    private var downloads = [ObjectIdentifier: URL]()
    var completed: ((URL) -> Void)?
    var chooseDownload: (String) -> URL? = { filename in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.title = "保存 DataCake 导出文件"
        panel.message = "保存 CSV 或 TSV 后，LM 将自动打开查询结果。"
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func onConsole(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host?.lowercased() == console.host,
              url.port == nil || url.port == 443, url.user == nil, url.password == nil else { return false }
        return url.path == console.path || url.path == console.path + "/"
    }

    func start(store: WKWebsiteDataStore? = nil) {
        if web == nil {
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = store ?? .default()
            // The console leaves a bare macOS WebKit view blank before routing to sign-in.
            // Preserve WebKit's native UA and identify LM alongside its Safari compatibility token.
            cfg.applicationNameForUserAgent = "Safari/605.1.15 LogcatMini"
            cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
            let view = WKWebView(frame:.zero,configuration:cfg)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.allowsMagnification = true
            web = view
        }
        opened = true
        submitted = nil
        message = "正在打开 DataCake 查询页…"
        web?.load(URLRequest(url: Self.console))
    }

    func close() {
        downloads.removeAll()
        web?.stopLoading()
        web?.navigationDelegate = nil; web?.uiDelegate = nil
        web = nil; opened = false; submitted = nil; location = ""
        message = "查询页已关闭。网站登录状态由 WebKit 管理。"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        location = webView.url?.host ?? ""
        message = Self.onConsole(webView.url) ? "已打开查询页。请核对登录账号、工作空间与计算引擎。" : "请在页面完成登录后回到查询页。"
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { message = "加载失败 · " + error.localizedDescription }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, action.request.url?.scheme == "https" { webView.load(action.request) }
        return nil
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, ["https","about","blob"].contains(url.scheme) else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame == true { location = url.host ?? "" }
        decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let attachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField:"Content-Disposition")?.lowercased().contains("attachment") == true
        decisionHandler(attachment || !response.canShowMIMEType || ["text/csv","text/tab-separated-values"].contains(response.response.mimeType ?? "") ? .download : .allow)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let filename = (suggestedFilename as NSString).lastPathComponent
        let suffix = response.mimeType == "text/csv" ? ".csv" : (response.mimeType == "text/tab-separated-values" ? ".tsv" : "")
        let name = (filename as NSString).pathExtension.isEmpty ? filename + suffix : filename
        guard let url = chooseDownload(name) else { completionHandler(nil); return }
        downloads[ObjectIdentifier(download)] = url
        completionHandler(url)
    }
    func downloadDidFinish(_ download: WKDownload) {
        if let url = downloads.removeValue(forKey: ObjectIdentifier(download)) {
            message = "已导出 " + url.lastPathComponent
            if ["csv","tsv"].contains(url.pathExtension.lowercased()) { completed?(url) }
        }
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeValue(forKey: ObjectIdentifier(download))
        message = "导出失败 · " + error.localizedDescription
    }

    private func call(_ code: String, arguments: [String: Any] = [:]) async throws -> Any? {
        guard let web, Self.onConsole(web.url), !web.isLoading else { throw AnalysisIssue("请先登录并打开 DataCake 数据查询页。") }
        let guardOrigin = #"""
        if (location.origin !== 'https://www.datacake.cloud' || location.pathname.replace(/\/$/,'') !== '/data-analysis/query')
            throw Error('页面已切换');
        const visible = e => e && e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden';
        """#
        let answer = try await web.callAsyncJavaScript(guardOrigin + "\n" + code, arguments: arguments, in: nil, contentWorld: .page)
        guard self.web === web, Self.onConsole(web.url) else { throw AnalysisIssue("页面已改变，请重新核对。") }
        return answer
    }

    // DataCake bundles Monaco inside its Vue query component. The outer component and its
    // inner Monaco control both use .monaco-editor, but only the component owns the SQL draft.
    static let editorScript = #"""
    const shown = n => !!n && n.isConnected && visible(n) && !n.closest('[hidden],[aria-hidden="true"],[inert]');
    const allTabs = [...document.querySelectorAll('.query-tab')];
    const tabs = allTabs.filter(shown);
    if (allTabs.length && !tabs.length) return 'tab';
    if (tabs.length > 1) return 'multiple';
    const scope = tabs[0] || document;
    const shownNodes = selector => [...scope.querySelectorAll(selector)].filter(shown);
    const editors = new Map();
    let blocked = false;
    const addMonaco = (e, host, component) => {
        if (!e || !shown(host) || typeof e.getValue !== 'function') return;
        if (e.getRawOptions?.()?.readOnly || component?.readOnly) { blocked = true; return; }
        const dom = e.getDomNode?.();
        if (dom && (!host.contains(dom) || !shown(dom))) return;
        if (!component && typeof e.setValue !== 'function') return;
        editors.set(e, {
            alive: () => shown(host) && (!component || component.monacoEditor === e),
            selection: () => {
                const ranges = e.getSelections?.() ?? [e.getSelection?.()];
                return !ranges.length || ranges.some(r => r?.isEmpty?.() !== true);
            },
            read: () => e.getValue(),
            bound: () => component?.value,
            write: text => {
                if (component) component.setCode(text);
                else e.setValue(text);
                e.focus?.();
            }
        });
    };
    if (tabs.length) {
        const hosts = shownNodes('.monaco-editor.content');
        for (const host of hosts) {
            const vm = host.__vue__;
            if (vm?.readOnly || vm?.executeType === false) { blocked = true; continue; }
            if (vm?.$el !== host || typeof vm.setCode !== 'function' || !/sql/i.test(vm.language || '')) continue;
            addMonaco(vm.monacoEditor, host, vm);
        }
        // Never fall back to a search/filter box or a comparison pane inside the query tab.
        if (!editors.size && blocked) return 'readonly';
        if (!editors.size) return 'component';
    }
    if (!editors.size) {
        for (const e of window.monaco?.editor?.getEditors?.() || []) {
            const host = e.getDomNode?.();
            if (host && scope.contains(host)) addMonaco(e,host,null);
        }
        for (const n of shownNodes('.CodeMirror')) {
            const cm = n.CodeMirror;
            if (!cm || cm.getOption?.('readOnly')) continue;
            editors.set(cm,{alive:()=>shown(n),selection:()=>cm.somethingSelected(),read:()=>cm.getValue(),
                write:text=>{cm.setValue(text);cm.focus()}});
        }
        for (const n of shownNodes('.ace_editor')) {
            const ace = n.env?.editor;
            if (!ace || ace.getReadOnly?.()) continue;
            editors.set(ace,{alive:()=>shown(n),selection:()=>!ace.getSelection().isEmpty(),read:()=>ace.getValue(),
                write:text=>{ace.setValue(text,-1);ace.focus()}});
        }
        if (!editors.size && !shownNodes('.monaco-editor,.CodeMirror,.ace_editor').length) {
            for (const n of shownNodes('textarea[placeholder*="SQL" i],.sql-editor textarea')) {
                if (n.readOnly || n.disabled || n.closest('.monaco-editor,.ace_editor,.CodeMirror')) continue;
                editors.set(n,{alive:()=>shown(n),selection:()=>n.selectionStart!==n.selectionEnd,read:()=>n.value,
                    write:text=>{n.value=text;n.dispatchEvent(new Event('input',{bubbles:true}));n.focus()}});
            }
        }
    }
    if (!editors.size) return blocked ? 'readonly' : 'editor';
    if (editors.size !== 1) return 'multiple';
    const editor = editors.values().next().value;
    const normalize = s => s.replace(/\r\n?/g,'\n').trim();
    const matches = () => {
        if (!editor.alive() || normalize(editor.read()) !== normalize(sql)) return false;
        const bound = editor.bound?.();
        return bound === undefined || (typeof bound === 'string' && normalize(bound) === normalize(sql));
    };
    if (action === 'fill') {
        try {
            editor.write(sql);
            // Let Monaco's model-change listener and the surrounding Vue v-model settle.
            await new Promise(resolve => setTimeout(resolve,50));
            return matches() ? 'filled' : 'verify';
        } catch { return 'verify'; }
    }
    if (!matches()) return 'mismatch';
    if (editor.selection()) return 'selected';
    if (action === 'check') return 'match';
    if (action !== 'run') return 'editor';
    const buttons = shownNodes(tabs.length ? '.run-btn button.run' : 'button,[role=button]').filter(b =>
        !b.disabled && b.getAttribute('aria-disabled') !== 'true' &&
        /^(运行|执行|运行查询|执行查询|Run|Execute|Run query)$/i.test(b.innerText.trim()));
    if (buttons.length !== 1) return 'button';
    buttons[0].click();
    return 'requested';
    """#

    func apply(_ query: String, run: Bool) async throws {
        guard !working else { throw AnalysisIssue("正在处理上一项操作。") }
        let sql = try AnalysisSQL.checked(query)
        working = true
        if !run { submitted = nil }
        defer { working = false }
        let status = try await call(Self.editorScript, arguments:["action":run ? "run" : "fill", "sql":sql]) as? String
        switch status {
        case "filled": message = "已写入当前查询并核对全文，尚未执行。"
        case "tab": throw AnalysisIssue("请先切换到 DataCake 的「数据查询」标签。")
        case "readonly": throw AnalysisIssue("当前查询只读或正在对比，请切回可编辑的查询标签，或新建查询。")
        case "multiple": throw AnalysisIssue("同时检测到多个可编辑区域。请关闭对照或弹窗，只保留一个可见的查询区域。")
        case "component": throw AnalysisIssue("已找到 DataCake 的 SQL 区域，但编辑器尚不可用。请等查询标签加载完成后重试。")
        case "verify": throw AnalysisIssue("写入后未能核对网页草稿，请检查当前查询内容。未点击运行。")
        case "requested": message = "已点击运行。以 DataCake 的任务状态为准，完成后可读取结果。"; submitted = sql
        case "mismatch": throw AnalysisIssue("网页 SQL 与 LM 草稿不同，未执行。请先写入或在网页核对。")
        case "selected": throw AnalysisIssue("网页编辑器内有选中的片段，请先取消选择，避免只运行部分 SQL。")
        case "button": throw AnalysisIssue("未找到唯一的运行按钮。请在 DataCake 页面手动执行。")
        default: throw AnalysisIssue("尚未找到可编辑的 SQL 区域。请打开「数据查询」并等待加载，或从菜单复制 SQL。")
        }
    }

    static let gridScript = #"""
    const unique = nodes => [...nodes].filter(el=>visible(el)&&!el.closest('[aria-hidden="true"],[hidden],[inert]'));
    // On DataCake the sidebar, history and metadata tables are not query results.
    const query = document.querySelector('.query-tab,.query-result');
    const previews = unique(document.querySelectorAll('.query-result .resultTable,.query-result .config_table'));
    const roots = query ? previews : [document];
    const blocks = [];
    for(const root of roots){
      const selector='.el-table,.ant-table,.ant-table-wrapper,.vxe-table,.arco-table,.ivu-table,.semi-table-wrapper';
      const hosts=root.matches?.(selector)?[root]:unique(root.querySelectorAll(selector));
      const outer=hosts.filter(el=>!hosts.some(p=>p!==el&&p.contains(el)));
      blocks.push(...outer,...unique(root.querySelectorAll('table')).filter(t=>!outer.some(p=>p.contains(t))));
    }
    const grids=[];
    for(const block of blocks){
      const header = block.querySelector('.el-table__header-wrapper') || block;
      const body = block.querySelector('.el-table__body-wrapper') || block;
      const heads=unique(header.querySelectorAll('thead tr')).at(-1);
      if(!heads)continue;
      const headerCells = unique(heads.querySelectorAll('th:not(.gutter),td'));
      const start = block.matches('.resultTable.el-table') &&
          (headerCells[0]?.classList.contains('el-table-column--index') || /^(序号|行号|#|index|no\.?)$/i.test(headerCells[0]?.innerText.trim())) ? 1 : 0;
      const columns=headerCells.slice(start).map(c=>c.innerText.trim());
      if(!columns.length || columns.length>350)continue;
      const rows=[];let length=0;
      for(const tr of unique(body.querySelectorAll('tbody tr'))){
        const cells=unique(tr.querySelectorAll(':scope > td')).slice(start).map(c=>c.innerText);
        if(cells.length!==columns.length)continue;
        length+=cells.join('').length;
        if(length>3000000||rows.length>=5000||rows.length*columns.length>=990000)break;
        rows.push(cells);
      }
      if(rows.length)grids.push({columns,rows});
      if(grids.length===6)break;
    }
    return grids;
    """#
    func grids() async throws -> [AnalysisGrid] {
        let raw = try await call(Self.gridScript) as? [[String: Any]] ?? []
        let tables: [AnalysisGrid] = try raw.compactMap { item in
            guard let columns = item["columns"] as? [String], let rows = item["rows"] as? [[String]] else { return nil }
            return try AnalysisGrid(columns:columns, rows:rows, partial:true)
        }
        guard !tables.isEmpty else { throw AnalysisIssue("请在数据查询页展开已完成的结果表。也可在内嵌页下载 CSV，保存后将自动导入。") }
        return tables
    }
}

struct AnalysisConsoleView: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
