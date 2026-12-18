import AppKit
import SwiftUI

struct QAConfigurationView: View {
    let root: URL
    let product: QAProduct
    let palette: ThemePalette
    @State private var data: QAConfiguration?
    @State private var reviewed = Set<String>()
    @State private var search = ""
    @State private var filter = 0
    @State private var section = ""
    @State private var compare: QAConfiguration.Entry?
    @State private var reset = false
    @State private var loaded = false
    @State private var refreshID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("配置核对").font(.title2.bold())
                Text(data?.displayName ?? product.name).font(.headline).foregroundColor(palette.accent)
                Spacer()
                if let data {
                    Button { copy(data.entries.map { $0.section + "  ·  " + $0.summary }.joined(separator: "\n")) } label: {
                        Label("复制清单", systemImage: "doc.on.doc")
                    }.help("复制本产品配置，密钥和 Token 仅复制指纹")
                    Menu {
                        Button("重置本包核对进度…") { reset = true }.disabled(reviewed.isEmpty)
                        Button("在 Finder 中查看产品目录") {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root.appendingPathComponent("products/" + product.id).path)
                        }
                    } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                }
                Button { refreshID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("重新读取本地配置")
            }
            if let data {
                Text(data.packageID).font(.callout.monospaced()).textSelection(.enabled)
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("已核对 \(reviewed.count) / \(data.entries.count)").font(.callout.weight(.medium)).monospacedDigit()
                        Spacer()
                        Text(data.usesOverride ? "本地工程 · SDK 参数使用环境变量覆盖" : "本地工程 · 产品默认配置")
                            .font(.caption).foregroundColor(palette.muted)
                    }
                    ProgressView(value: Double(reviewed.count), total: Double(max(1, data.entries.count)))
                }
                HStack(spacing: 8) {
                    Picker("筛选", selection: $filter) {
                        Text("全部").tag(0)
                        Text("待核对 \(data.entries.count - reviewed.count)").tag(1)
                        Text("需关注 \(data.issues)").tag(2)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Picker("类别", selection: $section) {
                        Text("全部分类").tag("")
                        ForEach(data.sections, id: \.self) { Text($0).tag($0) }
                    }.labelsHidden().frame(maxWidth: 153)
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").foregroundColor(palette.muted)
                        TextField("搜索配置", text: $search).textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                        }
                    }.padding(6).frame(minWidth: 68, maxWidth: .infinity).background(palette.field, in: RoundedRectangle(cornerRadius: 7))
                }
                list(data)
                Text("勾选记录保存在本机，配置变化后需重新核对。密钥和 Token 可在本机比对。此页不检查已安装包、Jenkins 覆盖或平台后台。")
                    .font(.caption).foregroundColor(palette.muted).fixedSize(horizontal: false, vertical: true)
            } else if loaded {
                Label("无法读取当前产品的 product.json，请检查产品 ID、文件格式和工程路径。", systemImage: "exclamationmark.triangle")
                    .foregroundColor(palette.warning)
                Spacer()
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: refreshID) {
            let result = await Task.detached(priority: .userInitiated) { [root, product] in
                QAConfiguration.read(root: root, product: product)
            }.value
            guard !Task.isCancelled else { return }
            data = result
            reviewed = result?.reviewed() ?? []
            compare = nil
            loaded = true
        }
        .alert("重置当前产品的核对进度？", isPresented: $reset) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { reviewed.removeAll(); data?.save(reviewed) }
        }
        .sheet(item: $compare) { entry in QACompareSheet(entry: entry, palette: palette) }
    }

    private func list(_ data: QAConfiguration) -> some View {
        let visible = data.entries.filter { entry in
            (filter == 0 || (filter == 1 ? !reviewed.contains(entry.reviewKey) : entry.issue != nil)) &&
                (section.isEmpty || entry.section == section) &&
                (search.isEmpty || [entry.section, entry.summary, entry.source].joined(separator: " ").localizedCaseInsensitiveContains(search))
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if visible.isEmpty {
                    Text(filter == 1 && reviewed.count == data.entries.count ? "本包已全部核对" : "没有匹配的配置项")
                        .foregroundColor(palette.muted).padding(18)
                }
                ForEach(data.sections, id: \.self) { title in
                    let entries = visible.filter { $0.section == title }
                    if !entries.isEmpty {
                        Section {
                            ForEach(entries) { entry in
                                entryRow(entry, data)
                                Divider().padding(.leading, 38)
                            }
                        } header: {
                            HStack {
                                Text(title).font(.headline)
                                Spacer()
                                Text("\(entries.filter { reviewed.contains($0.reviewKey) }.count) / \(entries.count)")
                                    .font(.caption.monospacedDigit()).foregroundColor(palette.muted)
                            }.padding(.horizontal, 12).padding(.vertical, 8).background(palette.chip)
                        }
                    }
                }
            }
        }.background(palette.field).clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.line, lineWidth: 0.7))
            .id(section + String(filter) + search)
    }

    private func entryRow(_ entry: QAConfiguration.Entry, _ data: QAConfiguration) -> some View {
        HStack(alignment: .center, spacing: 9) {
            Toggle("标记已核对", isOn: Binding(get: { reviewed.contains(entry.reviewKey) }, set: { value in
                if value { reviewed.insert(entry.reviewKey) } else { reviewed.remove(entry.reviewKey) }
                data.save(reviewed)
            })).toggleStyle(.checkbox).labelsHidden().help("标记已人工核对")
            Text(entry.label).font(.callout).frame(width: 145, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.value).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let issue = entry.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundColor(palette.warning).font(.caption)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if entry.sensitive {
                Button("比对") { compare = entry }.controlSize(.small).help("输入预期值，在本机比对完整指纹")
            }
            Button { copy(entry.value) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless).help(entry.sensitive ? "复制指纹" : "复制配置值")
        }.padding(.horizontal, 12).padding(.vertical, 9).help(entry.source)
            .contextMenu {
                Button("复制配置项") { copy(entry.summary) }
                Button("复制配置来源") { copy(entry.source) }
            }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private struct QACompareSheet: View {
    let entry: QAConfiguration.Entry
    let palette: ThemePalette
    @State private var input = ""
    @State private var result: Bool?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(entry.label).font(.title3.bold())
            Text(entry.source).font(.caption).foregroundColor(palette.muted).textSelection(.enabled)
            SecureField("粘贴预期值", text: $input).textFieldStyle(.roundedBorder)
            Text("按原文逐字节比对，包含空格。输入仅在本机使用，比对后即清空。").font(.caption).foregroundColor(palette.muted)
            HStack {
                if let result, input.isEmpty {
                    Label(result ? "一致" : "不一致", systemImage: result ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(result ? palette.accent : palette.error)
                }
                Spacer()
                Button("关闭") { input = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button("比对") { result = entry.matches(input); input = "" }
                    .disabled(input.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 420).foregroundColor(palette.text).background(palette.canvas)
    }
}
