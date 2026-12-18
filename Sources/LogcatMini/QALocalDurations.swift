import Foundation
import LogcatCore

struct QALocalDurations: Decodable {
    enum Kind: String, Decodable, CaseIterable { case game, connect, home }
    struct Tier: Decodable, Identifiable {
        let code, state: String
        let kind: Kind
        let server, target: Int
        let local: Int?
        var id: String { code }
        var valid: Bool {
            guard (0...86400).contains(server), local.map({ (0...86400).contains($0) }) ?? true else { return false }
            switch kind {
            case .game: return code == "GAME_TIME" && (1...3600).contains(target)
            case .connect: return [1800, 3600, 5400].contains(target) && code == "WIFI_CONNECT_\(target / 60)_MIN"
            case .home: return [1800, 3600, 5400].contains(target) && code == "HOME_CHARGE_\(target / 60)_MIN_REWARD"
            }
        }
        var sample: QAReport.Check.DurationGap? {
            local.map { .init(name: code, seconds: $0, target: target) }
        }
    }
    enum Edit: Equatable {
        case save(Kind, Int), reset(Kind?), fill, check
        func value(in snapshot: QALocalDurations) throws -> String {
            switch self {
            case .fill: return "fill"
            case .check: return "check"
            case .reset(nil): return "reset"
            case .reset(let kind?): if snapshot.kinds.contains(kind) { return "reset:" + kind.rawValue }
            case .save(let kind, let seconds):
                if snapshot.kinds.contains(kind), (0...86400).contains(seconds) { return "save:\(kind.rawValue):\(seconds)" }
            }
            throw ADBError.failed("请检查时长类型，并输入 0 至 86400 之间的整数秒。")
        }
    }

    let version, uid: Int
    let product, packageID, day, revision: String
    let wifi, test: Bool
    let rows: [Tier]
    var kinds: [Kind] { Kind.allCases.filter { kind in rows.contains { $0.kind == kind } } }
    var saved: [Tier] { rows.filter { $0.local != nil } }
    func label(_ kind: Kind) -> String {
        switch kind {
        case .game: return "游戏时长"
        case .connect: return wifi ? "Wi-Fi 连接时长" : "充电时长"
        case .home: return "旧首页奖励时长"
        }
    }
    static func parse(_ data: Data, target: ProjectTarget, product: String) throws -> Self {
        guard let model = try? JSONDecoder().decode(Self.self, from: data), model.version == 1,
              model.packageID == target.packageID, model.uid == target.uid, model.product == product,
              UUID(uuidString: model.revision) != nil,
              model.day.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#, options: .regularExpression) != nil,
              (1...7).contains(model.rows.count), model.rows.allSatisfy(\.valid),
              Set(model.rows.map(\.code)).count == model.rows.count,
              Dictionary(grouping: model.rows, by: \.kind).values.allSatisfy({ Set($0.map(\.local)).count == 1 })
        else { throw ADBError.failed("本地时长或应用身份不匹配，请刷新或安装新版 Debug 包。") }
        return model
    }
}
