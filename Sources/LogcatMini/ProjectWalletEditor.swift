import SwiftUI

struct ProjectWalletEditor: View {
    let wallet: ProjectSnapshot.Wallet
    let palette: ThemePalette
    let action: (String, String) -> Void
    @State private var draft = ""

    var body: some View {
        let amount = ProjectSnapshot.Wallet.normalized(draft)
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("修改测试余额", systemImage: "wallet.pass").font(.headline)
                Spacer()
                Button("读取缓存") { action("inspectBalance", "") }.buttonStyle(.borderless)
            }
            HStack {
                Text("本地显示  " + (wallet.local ?? "未覆盖"))
                Spacer()
                Text("服务端缓存  " + (wallet.cached ?? (wallet.inspected ? "暂无" : "未读取")))
            }.font(.callout).foregroundColor(palette.muted).monospacedDigit().textSelection(.enabled)
            HStack(spacing: 8) {
                TextField("输入金币数量", text: $draft).textFieldStyle(.roundedBorder)
                    .onSubmit { if let amount, amount != wallet.local { action("setBalance", amount) } }
                Button("应用") { if let amount { action("setBalance", amount) } }
                    .buttonStyle(LogActionStyle(palette: palette, primary: true))
                    .disabled(amount == nil || amount == wallet.local)
                Button("恢复服务端显示") { action("clearBalance", "") }
                    .buttonStyle(LogActionStyle(palette: palette)).disabled(wallet.local == nil)
            }
            if !draft.isEmpty && amount == nil {
                Text("请输入非负数，整数最多 18 位，小数最多 8 位。").font(.caption).foregroundColor(palette.warning)
            }
        }
    }
}
