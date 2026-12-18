import Foundation
import CryptoKit

/// A read-only view of product inputs. Credential values never enter the presentation model.
struct QAConfiguration {
    typealias Object = [String: Any]
    struct Entry: Identifiable {
        let section, label, value, source: String
        let issue: String?
        fileprivate let digest: String?
        var sensitive: Bool { digest != nil }
        var id: String { section + "/" + label }
        var reviewKey: String {
            QAConfiguration.hash([id, source, digest ?? value, issue ?? ""].joined(separator: "\u{0}"))
        }
        var summary: String { [label, value, issue].compactMap { $0 }.joined(separator: "  ·  ") }
        func matches(_ input: String) -> Bool { digest == QAConfiguration.hash(input) }
    }

    let entries: [Entry]
    let scope: String
    let displayName: String
    let packageID: String
    let usesOverride: Bool
    var sections: [String] { entries.reduce(into: []) { if !$0.contains($1.section) { $0.append($1.section) } } }
    var issues: Int { entries.filter { $0.issue != nil }.count }

    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func reviewed(in defaults: UserDefaults = .standard) -> Set<String> {
        let saved = Set(defaults.stringArray(forKey: scope) ?? [])
        let current = saved.intersection(entries.map(\.reviewKey))
        // Once a change was observed, reverting the file must not revive an old approval.
        if current != saved { save(current, in: defaults) }
        return current
    }
    func save(_ reviewed: Set<String>, in defaults: UserDefaults = .standard) {
        defaults.set(Array(reviewed.intersection(entries.map(\.reviewKey))), forKey: scope)
    }

    static func read(root: URL, product: QAProduct,
                     environment: [String: String] = ProcessInfo.processInfo.environment) -> QAConfiguration? {
        let id = product.id
        guard id.range(of: #"\A[a-z][a-zA-Z0-9]*\z"#, options: .regularExpression) != nil else { return nil }
        let project = root.resolvingSymlinksInPath().standardizedFileURL
        func json(_ url: URL, external: Bool = false) -> Object? {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            guard external || resolved.path.hasPrefix(project.path + "/"),
                  let info = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  info.isRegularFile == true, let size = info.fileSize, size <= 2_000_000,
                  let data = try? Data(contentsOf: resolved) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? Object
        }
        func integer(_ raw: Any?) -> Int? {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !["d", "f"].contains(String(cString: n.objCType)) else { return nil }
            return Int(n.stringValue)
        }
        let specPath = "products/\(id)/product.json"
        let firebasePath = "app/src/\(id)/google-services.json"
        let credentialsPath = "products/\(id)/credentials.local.json"
        guard let spec = json(project.appendingPathComponent(specPath)), spec["productId"] as? String == id,
              integer(spec["schemaVersion"]) == 1 else { return nil }
        let variable = "PRODUCT_\(id.uppercased())_CREDENTIALS_FILE"
        let override = environment[variable].flatMap { $0.isEmpty ? nil : $0 }
        let sdkURL = override.map { URL(fileURLWithPath: $0, relativeTo: project.appendingPathComponent("app", isDirectory: true)) }
            ?? project.appendingPathComponent(credentialsPath)
        let sdkSource = override == nil ? credentialsPath : variable
        let sdk = (spec["credentialsFile"] as? String) == "credentials.local.json" ? json(sdkURL, external: override != nil) : nil
        let firebase = spec["firebaseFile"] as? String == firebasePath ? json(project.appendingPathComponent(firebasePath)) : nil
        var entries = [Entry]()
        func group(_ name: String) -> Object { spec[name] as? Object ?? [:] }
        func text(_ raw: Any?) -> String? {
            guard let s = raw as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return s
        }
        func boolean(_ raw: Any?) -> String? {
            guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return n.boolValue ? "开启" : "关闭"
        }
        func add(_ section: String, _ label: String, _ raw: Any?, _ source: String, problem: String? = nil,
                 secret: Bool = false, optional: Bool = false) {
            let value = text(raw)
            let digest = secret ? value.map(Self.hash) : nil
            let displayed = digest.map { "SHA-256 · " + $0.prefix(12) } ?? value ?? (optional ? "未设置（可选）" : "—")
            let issue = problem ?? (value == nil && !optional ? "缺失或格式错误" : nil)
            entries.append(Entry(section: section, label: label, value: displayed, source: source, issue: issue, digest: digest))
        }
        func field(_ section: String, _ label: String, _ groupName: String, _ key: String, problem: String? = nil) {
            add(section, label, group(groupName)[key], "\(specPath) · \(groupName).\(key)", problem: problem)
        }
        func key(_ section: String, _ label: String, _ name: String) {
            let missing = sdk == nil ? "参数文件缺失或无法读取" :
                (name == "admobApplicationId" && sdk?[name] as? String == "" ? "已留空，待补" : nil)
            add(section, label, sdk?[name], "\(sdkSource) · \(name)", problem: missing, secret: true)
        }

        let identity = group("identity")
        let package = text(identity["applicationId"])
        let ui = group("ui")
        let appName = ui["displayName"] == nil ? text(identity["appName"]) : text(ui["displayName"])
        let brand = "应用与版本"
        let validPackage = package?.range(of: #"\A[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+\z"#,
                                          options: .regularExpression) != nil
        add(brand, "包名", package, "\(specPath) · identity.applicationId",
            problem: !validPackage ? "包名格式错误" : package != product.package ? "与所选产品不一致，请重新载入工程" : nil)
        add(brand, "应用显示名", appName, specPath + (ui["displayName"] == nil ? " · identity.appName" : " · ui.displayName"))
        field(brand, "构建名称", "identity", "appName")
        add(brand, "产品 ID", id, "\(specPath) · productId")
        field(brand, "版本名", "identity", "versionName")
        let version = integer(identity["versionCode"])
        add(brand, "版本号", version.map(String.init), "\(specPath) · identity.versionCode",
            problem: (1...Int(Int32.max)).contains(version ?? 0) ? nil : "版本号须为 32 位正整数")
        let templates = ["charging": "chargeJoy", "wifi": "wifiJoy"]
        let expected = templates[text(group("tool")["type"]) ?? ""]
        field(brand, "工具类型", "tool", "type", problem: expected == nil ? "工具类型无效" : nil)
        field(brand, "界面模板", "ui", "template", problem: expected == text(ui["template"]) ? nil : "与工具类型不匹配")
        add(brand, "Large Heap", boolean(ui["largeHeap"]), "\(specPath) · ui.largeHeap",
            problem: boolean(ui["largeHeap"]) == "关闭" ? "项目要求开启" : nil)

        let hidden = ui["hiddenTaskCodes"] as? [String]
        add(brand, "隐藏任务", hidden.map { $0.isEmpty ? "无" : $0.joined(separator: "、") }, "\(specPath) · ui.hiddenTaskCodes")
        add(brand, "视频完成翻倍周期", boolean(group("rewards")["videoCompletesDoubleCycle"]),
            "\(specPath) · rewards.videoCompletesDoubleCycle")

        let info = firebase?["project_info"] as? Object
        let clients = (firebase?["client"] as? [Object]) ?? []
        func clientPackage(_ client: Object) -> String? {
            let info = client["client_info"] as? Object
            return (info?["android_client_info"] as? Object)?["package_name"] as? String
        }
        let matching = clients.filter { package != nil && clientPackage($0) == package }
        let client = matching.count == 1 ? matching.first : nil
        let names = clients.compactMap(clientPackage)
        let matchIssue = firebase == nil ? "文件缺失、路径不符或解析失败" :
            matching.isEmpty ? "找不到当前包名" : matching.count > 1 ? "包名重复注册" : nil
        add("Firebase", "Android 客户端", client.flatMap(clientPackage) ?? names.joined(separator: "、"),
            firebasePath + " · package_name", problem: matchIssue)
        add("Firebase", "项目 ID", info?["project_id"], firebasePath + " · project_id")
        add("Firebase", "项目编号 / Sender ID", info?["project_number"], firebasePath + " · project_number")
        add("Firebase", "应用 ID", (client?["client_info"] as? Object)?["mobilesdk_app_id"], firebasePath + " · mobilesdk_app_id")
        add("Firebase", "存储桶", info?["storage_bucket"], firebasePath + " · storage_bucket", optional: true)
        let apiKey = (client?["api_key"] as? [Object])?.compactMap { text($0["current_key"]) }.first
        add("Firebase", "API Key", apiKey, firebasePath + " · api_key.current_key", secret: true)

        let ads = "广告与中介"
        field(ads, "SDK 组合", "ads", "sdkProfile")
        field(ads, "TopOn App ID", "ads", "toponAppId")
        key(ads, "TopOn App Key", "toponAppKey")
        key(ads, "MAX SDK Key", "maxSdkKey")
        key(ads, "AdMob Application ID", "admobApplicationId")
        add(ads, "插屏替代激励视频", boolean(group("ads")["interstitialReplacesRewarded"]),
            "\(specPath) · ads.interstitialReplacesRewarded")
        let slots = group("ads")["placements"] as? Object
        for (name, label) in [("toponSplash", "TopOn 开屏"), ("toponInterstitial", "TopOn 插屏"),
                              ("toponRewarded", "TopOn 激励视频"), ("maxInterstitial", "MAX 插屏"),
                              ("maxRewarded", "MAX 激励视频"), ("maxSecondaryRewarded", "MAX 备用激励视频"),
                              ("maxAppOpen", "MAX 开屏（预留）")] {
            add("广告位", label, slots?[name], "\(specPath) · ads.placements.\(name)", optional: name == "maxAppOpen" && slots?[name] == nil)
        }
        let ua = "Adjust 与 UA"
        key(ua, "Adjust App Token", "adjustAppToken")
        let milestones = (group("attribution")["milestones"] as? [Object]) ?? []
        let tokens = sdk?["milestoneTokens"] as? Object
        let ordered = milestones.compactMap { integer($0["count"]) } == [3, 5, 8] && milestones.count == 3
        for n in [3, 5, 8] {
            let matches = milestones.filter { integer($0["count"]) == n }
            let event = matches.count == 1 ? text(matches.first?["eventName"]) : nil
            add(ua, "展示 \(n) 次 · 事件", event, "\(specPath) · attribution.milestones[\(n)].eventName",
                problem: matches.count != 1 ? "档位缺失或重复" : !ordered ? "请核对档位顺序和数量" : nil)
            add(ua, "展示 \(n) 次 · UA Token", tokens?[String(n)], "\(sdkSource) · milestoneTokens.\(n)", secret: true)
        }
        key("Beyla", "Beyla App Token", "beylaAppToken")
        field("Beyla", "渠道", "beyla", "channel")
        field("Beyla", "首页 Activity", "beyla", "homeActivity")
        let api = "接口与服务"
        let routes = group("api")
        let production = text(routes["production"]) ?? ""
        let test = text(routes["test"]) ?? ""
        func validRoute(_ raw: String, allowHTTP: Bool) -> Bool {
            guard let parts = URLComponents(string: raw), let host = parts.host, !host.isEmpty else { return false }
            return raw.hasPrefix("https://") || (allowHTTP && raw.hasPrefix("http://"))
        }
        field(api, "正式接口", "api", "production",
              problem: validRoute(production, allowHTTP: false) ? nil : "正式接口须使用有效的 HTTPS 地址")
        field(api, "测试接口", "api", "test", problem: !validRoute(test, allowHTTP: true) ? "测试接口地址无效" :
              test == production ? "与正式接口相同" : nil)
        field(api, "活动前缀", "api", "activityCodePrefix")
        field(api, "Portal", "api", "portal")
        field(api, "广告收入编码", "api", "adRevenueEncoding",
              problem: ["decimalString", "number"].contains(text(routes["adRevenueEncoding"]) ?? "") ? nil : "编码无效")
        add(api, "按语言回退国家", boolean(group("api")["languageCountryFallback"]), "\(specPath) · api.languageCountryFallback")
        add(api, "兼容无标记每日节点", boolean(group("api")["unmarkedDailyNodes"]), "\(specPath) · api.unmarkedDailyNodes")
        let delay = integer(group("services")["simulatedAdDelayMs"])
        add(api, "模拟广告延迟（毫秒）", delay.map(String.init), "\(specPath) · services.simulatedAdDelayMs",
            problem: (0...Int(Int32.max)).contains(delay ?? -1) ? nil : "延迟须为 32 位非负整数")
        field(api, "服务域名", "services", "domain")
        field(api, "应用目录", "services", "appRootDir")
        field(api, "云控调试环境", "services", "cloudDebugEnvironment",
              problem: ["production", "development"].contains(text(group("services")["cloudDebugEnvironment"]) ?? "") ? nil : "环境无效")
        field(api, "隐私政策", "legal", "privacyUrl")
        let scope = "lcqa.review." + hash([project.path, id, package ?? ""].joined(separator: "\u{0}"))
        return QAConfiguration(entries: entries, scope: scope, displayName: appName ?? id,
                               packageID: package ?? "包名缺失", usesOverride: override != nil)
    }
}
