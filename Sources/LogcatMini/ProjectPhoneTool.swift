import SwiftUI

enum ProjectPhoneTool: String, Identifiable {
    case adjustPage, cloudConfig, cloudCommand, resetDialog

    static let shortcuts: [Self] = [.adjustPage, .cloudConfig, .cloudCommand, .resetDialog]
    var id: String { rawValue }

    var title: String {
        switch self {
        case .adjustPage: return "模拟广告收入 · Adjust 测试"
        case .cloudConfig: return "Cloud Config"
        case .cloudCommand: return "Cloud Command"
        case .resetDialog: return "重置 Beyla ID（新用户）"
        }
    }

    var symbol: String {
        switch self {
        case .adjustPage: return "chart.bar"
        case .cloudConfig: return "cloud"
        case .cloudCommand: return "terminal"
        case .resetDialog: return "person.crop.circle.badge.plus"
        }
    }

    var detail: String {
        switch self {
        case .adjustPage: return "登记会写入当前环境。UA 可能发往 Adjust 正式项目，包括已有批次的待发事件。请核对批次和金额后操作。"
        case .cloudConfig: return "选择配置分组，查看、搜索或编辑本机配置。覆盖更新可能替换已有配置。"
        case .cloudCommand: return "查看和复制手机缓存的命令。强制更新会请求服务器，清空会删除本地缓存。"
        case .resetDialog: return "在手机画面确认后，应用会退出。重新启动将启用新身份并清理部分本地游戏与任务状态。取消会保留原身份。"
        }
    }
}

struct ProjectPhonePanel: View {
    let tool: ProjectPhoneTool
    let target: ProjectTarget
    let model: LogViewModel
    @ObservedObject var mirror: DeviceMirrorController
    let palette: ThemePalette
    let reconnect: () -> Void
    let done: () -> Void
    @State private var owner = UUID()
    @State private var text = ""
    @State private var sendFailed = false

    private var connected: Bool { mirror.serial == target.serial && mirror.isStreaming }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Button(action: done) { Label("返回项目验证", systemImage: "chevron.left") }
                    .buttonStyle(LogActionStyle(palette: palette))
                Divider()
                Label(tool.title, systemImage: tool.symbol).font(.headline)
                Text(tool.detail).foregroundColor(tool == .resetDialog || tool == .adjustPage ? palette.warning : palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text("直接点击右侧手机画面操作。返回项目验证只收起投屏，手机页面会保留。")
                    .font(.callout).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("手机返回") { mirror.key(4) }.disabled(!connected)
                    Button("重连投屏", action: reconnect)
                        .disabled(mirror.state == .connecting || connected)
                }.buttonStyle(LogActionStyle(palette: palette))
                HStack {
                    TextField("输入到手机当前光标", text: $text).textFieldStyle(.roundedBorder).onSubmit(send)
                    Button("发送", action: send).disabled(text.isEmpty)
                }.disabled(!connected)
                if sendFailed { Text("内容过长，请缩短后重试。").foregroundColor(palette.warning) }
            }.padding(18).frame(width: 270).background(palette.panel)
            Divider()
            ZStack {
                Color.black
                if connected {
                    MirrorSurface(mirror: mirror, acceptsAPK: false)
                } else if case .failed(let reason) = mirror.state {
                    Text(reason).foregroundColor(.white).padding()
                } else {
                    ProgressView("正在连接手机画面…").colorScheme(.dark)
                }
            }.clipped()
        }
        .onAppear { model.showProjectMirror(owner, target: target) }
        .onDisappear { model.hideProjectMirror(owner) }
    }

    private func send() {
        guard connected, !text.isEmpty else { return }
        sendFailed = !mirror.sendText(text)
        if !sendFailed { text = "" }
    }
}
