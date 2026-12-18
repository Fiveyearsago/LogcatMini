import Foundation

// Read identifiers from the selected project rather than bundling a private warehouse name.
struct AnalysisEventTables {
    let history: String
    let hourly: String

    init(_ documents: [AnalysisDocument] = []) {
        func name(for column: String, example: String) -> String {
            let names = Set(documents.filter {
                $0.section == .tables && $0.attributes["date_column"] == column &&
                $0.source.range(of: #"^[a-zA-Z_][a-zA-Z0-9_]*(\.[a-zA-Z_][a-zA-Z0-9_]*){0,2}\z"#, options:.regularExpression) != nil
            }.map(\.source))
            guard names.count == 1, let name = names.first else { return example }
            return name
        }
        history = name(for:"server_date_ymd",example:"warehouse.events")
        hourly = name(for:"dt",example:"warehouse.events_hour")
    }
}

enum AnalysisUserScope: String, CaseIterable {
    case all = "", new = "1", returning = "0"

    var title: String {
        switch self {
        case .all: return "全部用户"
        case .new: return "新用户"
        case .returning: return "老用户"
        }
    }

    static let key = "is_new_user"
    static let placeholder = "${is_new_user}"
    static let explanation = "按包名、Beyla ID 和服务日判断。新用户仅统计当日首次启动及之后的行为。老用户指当天未观测到首启的用户，首启漏报可能影响结果。"

    // Opt in only for the two event sources with the project's date and package template.
    // Fixed SQL, previously expanded queries, unrelated tables and quoted examples stay intact.
    struct Source {
        let table: String
        let day: String
        let packages: String
        let range: NSRange
    }

    static func source(in sql:String, tables:AnalysisEventTables) -> Source? {
        guard sql.utf8.count <= 262144, sql.contains("${start_ymd}"), sql.contains("${end_ymd}"),
              !sql.contains(placeholder) else { return nil }
        let tokens = AnalysisSQL.tokens(sql).filter { $0.kind != .space && $0.kind != .comment }
        let text = sql as NSString
        var found: Source?
        for i in tokens.indices where tokens[i].upper == "FROM" {
            var j = i+1
            guard j < tokens.count, tokens[j].kind == .word else { continue }
            var parts = [tokens[j].text]
            while j+2 < tokens.count, tokens[j+1].text == ".", tokens[j+2].kind == .word {
                parts.append(tokens[j+2].text)
                j += 2
            }
            let table = parts.joined(separator:".")
            let day: String
            switch table.lowercased() {
            case tables.history.lowercased(): day = "server_date_ymd"
            case tables.hourly.lowercased(): day = "dt"
            default: continue
            }
            let range = NSUnionRange(tokens[i+1].range,tokens[j].range)
            let pattern = ["where",day,"between","'${start_ymd}'","and","'${end_ymd}'","and","app_id"]
            guard found == nil, j+pattern.count+2 < tokens.count,
                  tokens[(j+1)...(j+pattern.count)].map({ $0.text.lowercased() }) == pattern else { return nil }
            j += pattern.count
            let packageStart = j
            if tokens[j+1].text == "=", tokens[j+2].text == "'${app_id}'" {
                j += 2
            } else if tokens[j+1].upper == "IN", tokens[j+2].text == "(" {
                // The task funnel includes an explicit list of packages.
                j += 3
                while j+1 < tokens.count {
                    guard tokens[j].kind == .quoted, tokens[j].text.hasPrefix("'") else { return nil }
                    if tokens[j+1].text == ")" { j += 1; break }
                    guard tokens[j+1].text == "," else { return nil }
                    j += 2
                }
                guard j < tokens.count, tokens[j].text == ")" else { return nil }
            } else { return nil }
            let packages = text.substring(with:NSUnionRange(tokens[packageStart].range,tokens[j].range))
            found = Source(table:table,day:day,packages:packages,range:range)
        }
        return found
    }

    func applying(to sql:String, tables:AnalysisEventTables = .init()) -> String {
        guard self != .all, let source = Self.source(in:sql,tables:tables) else { return sql }
        let table = source.table, day = source.day
        let join = self == .new ? "INNER JOIN" : "LEFT JOIN"
        let predicate = self == .new ? "ev.event_time >= first_day.first_time" : "first_day.beyla_id IS NULL"
        // Compute the first launch before applying the target event filter. One row per user/day
        // avoids inflating event counts on duplicate delivery and allows upgrades during that day.
        let replacement = """
        (
          SELECT ev.*
          FROM \(table) ev
          \(join) (
            SELECT \(day), app_id, beyla_id, MIN(event_time) AS first_time
            FROM \(table)
            WHERE \(day) BETWEEN '${start_ymd}' AND '${end_ymd}'
              AND \(source.packages)
              AND trim(beyla_id) <> ''
              AND event_name = 'UF_PortalInfo' AND event_params['times'] = '1'
            GROUP BY \(day), app_id, beyla_id
          ) first_day
            ON ev.\(day) = first_day.\(day)
           AND ev.app_id = first_day.app_id AND ev.beyla_id = first_day.beyla_id
          WHERE ev.\(day) BETWEEN '${start_ymd}' AND '${end_ymd}'
            AND trim(ev.beyla_id) <> ''
            AND \(predicate)
        ) lm_user_events
        """
        return (sql as NSString).replacingCharacters(in:source.range,with:replacement)
    }
}
