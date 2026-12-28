import Foundation

/// One row of Beszel's `custom_stats` collection (henrygd/beszel#2562): a flat map of series key to value.
struct CustomStatsRecord: Codable {
    let id: String
    let system: String
    let stats: [String: Double]
    let created: String?
}

/// Why a session needs you, as agent-exporter labels it.
enum NeedsYouReason: String, CaseIterable {
    case permission, question, plan, input, form

    var text: String {
        switch self {
        case .permission: return "wants permission"
        case .question: return "asked a question"
        case .plan: return "wants a plan approved"
        case .input: return "needs your input"
        case .form: return "needs a form filled"
        }
    }
}

/// A session waiting on you in some way, named as agent-exporter named it.
struct NamedSession: Equatable, Identifiable {
    let name: String
    let seconds: Int
    var id: String { name }
}

struct WaitingSession: Equatable, Identifiable {
    let name: String
    let reason: NeedsYouReason
    let seconds: Int
    var id: String { reason.rawValue + "/" + name }
}

/// The agents the work graph tells apart, from the bottom of the stack up. The raw value is the
/// exporter's `agent` label. ChatGPT and Google are Claude Code chats that their models answer, through
/// a gateway. Everything else counts as other.
enum CodingAgent: String, CaseIterable {
    case claude, chatgpt, google, codex, opencode, pi, other

    var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .chatgpt: return "ChatGPT in Claude Code"
        case .google: return "Google in Claude Code"
        case .codex: return "Codex"
        case .opencode: return "OpenCode"
        case .pi: return "Pi"
        case .other: return "Other"
        }
    }

    var symbol: String {
        switch self {
        case .claude: return "sparkles"
        case .chatgpt: return "hurricane"
        case .google: return "diamond"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .opencode: return "terminal"
        case .pi: return "function"
        case .other: return "ellipsis"
        }
    }
}

/// How many sessions have been working lately, as a Unix load average: three averages that forget
/// the past over 1, 5 and 15 minutes. The hub's one-minute rows start it and live readings carry it on.
struct WorkLoad: Equatable {
    static let workingKey = "agent_sessions_working"
    /// A longer gap than this (sleep, a lost feed) is left for the hub's rows to fill.
    static let liveGap = 150.0
    private static let keptMinutes = 90  // more than the work graph shows

    private(set) var one: Double
    private(set) var five: Double
    private(set) var fifteen: Double
    /// The 15-minute load as each minute began (minutes since 1970). Never changed once written,
    /// so the graph's line scrolls and is not redrawn.
    private(set) var history: [Int: Double]
    private var last: Double

    /// Starts at the first count seen, at `time` in seconds since 1970.
    init(count: Double, at time: Double) {
        (one, five, fifteen, last) = (count, count, count, time)
        history = [Int(time) / 60: count]
    }

    /// Takes the count seen at `time`. One no newer than the last is ignored, so the hub's rows can
    /// be offered again and again.
    mutating func add(_ count: Double, at time: Double) {
        guard time > last else { return }
        let minutes = (time - last) / 60
        func moved(_ load: Double, over span: Double) -> Double { count + (load - count) * exp(-minutes / span) }
        (one, five, fifteen, last) = (moved(one, over: 1), moved(five, over: 5), moved(fifteen, over: 15), time)
        let minute = Int(time) / 60
        if history[minute] == nil {
            history[minute] = fifteen
            history = history.filter { $0.key > minute - Self.keptMinutes }
        }
    }

    mutating func addLive(_ count: Double, at time: Double) {
        if time - last <= Self.liveGap { add(count, at: time) }
    }

    /// "9.6 · 5.6 · 3.0"
    var text: String { String(format: "%.1f · %.1f · %.1f", one, five, fifteen) }

    private static let rowFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// Carries `load` through the hub's rows, given newest first as the hub sends them.
    static func extended(_ load: WorkLoad?, by rows: [CustomStatsRecord]) -> WorkLoad? {
        var load = load
        for row in rows.reversed() {
            guard let count = row.stats[workingKey],
                  let time = rowFormat.date(from: String((row.created ?? "").prefix(19)))?.timeIntervalSince1970 else { continue }
            if load == nil { load = WorkLoad(count: count, at: time) } else { load!.add(count, at: time) }
        }
        return load
    }
}

/// Coding-agent metrics written by agent-exporter and stored by Beszel as custom metrics.
/// Every session is in exactly one status, so the four counts add up to all sessions.
struct AgentStats: Equatable {
    var working = 0
    /// `working` split by agent, in CodingAgent's order.
    var workingByAgent: [Int] = []
    var needsYou = 0
    var yourTurn = 0
    var stale = 0
    var needsYouSessions: [WaitingSession] = []
    var yourTurnSessions: [NamedSession] = []
    var sessionBytes = 0.0
    var staleBytes = 0.0
    var runaway = 0
    var runawayLongest = 0
    var ollamaUp: Bool?
    var ollamaModels: Int?

    var total: Int { working + needsYou + yourTurn + stale }

    static let needsYouPrefix = "agent_needs_you_session_seconds_"
    static let yourTurnPrefix = "agent_your_turn_session_seconds_"

    /// Beszel turns every run of separators in a label value into "_"; show them as spaces.
    static func displayName(_ keyTail: Substring) -> String {
        keyTail.split(separator: "_").joined(separator: " ")
    }

    /// Working sessions in CodingAgent's order. Whatever the named agents leave of the total is
    /// other, which is all of it when the exporter is too old to send the split.
    static func workingByAgent(_ stats: [String: Double]) -> [Double] {
        let named = CodingAgent.allCases.dropLast().map { stats["agent_working_sessions_" + $0.rawValue] ?? 0 }
        return named + [max(0, (stats[WorkLoad.workingKey] ?? 0) - named.reduce(0, +))]
    }

    /// Returns nil when the record holds no agent-exporter series.
    static func parse(_ stats: [String: Double]) -> AgentStats? {
        guard stats.keys.contains(where: { $0.hasPrefix("agent_") }) else { return nil }
        var s = AgentStats()
        func int(_ key: String) -> Int { Int((stats[key] ?? 0).rounded()) }
        s.working = int(WorkLoad.workingKey)
        s.workingByAgent = workingByAgent(stats).map { Int($0.rounded()) }
        s.needsYou = int("agent_sessions_needs_you")
        s.yourTurn = int("agent_sessions_your_turn")
        s.stale = int("agent_sessions_stale")
        s.staleBytes = stats["agent_stale_memory_bytes"] ?? 0
        s.runaway = int("agent_runaway_processes")
        s.runawayLongest = int("agent_runaway_longest_seconds")
        for (key, value) in stats {
            if key.hasPrefix(needsYouPrefix) {
                // Beszel builds the key from the label values in label-name order: reason, then
                // session, joined by "_" with other separators turned into "_".
                let tail = key.dropFirst(needsYouPrefix.count)
                guard let cut = tail.firstIndex(of: "_"),
                      let reason = NeedsYouReason(rawValue: String(tail[..<cut])) else { continue }
                let name = displayName(tail[tail.index(after: cut)...])
                s.needsYouSessions.append(WaitingSession(name: name, reason: reason, seconds: Int(value.rounded())))
            } else if key.hasPrefix(yourTurnPrefix) {
                s.yourTurnSessions.append(NamedSession(name: displayName(key.dropFirst(yourTurnPrefix.count)),
                                                       seconds: Int(value.rounded())))
            } else if key.hasPrefix("agent_memory_bytes_") {
                s.sessionBytes += value
            }
        }
        s.needsYouSessions.sort { ($0.seconds, $1.name) > ($1.seconds, $0.name) }
        s.yourTurnSessions.sort { ($0.seconds, $1.name) > ($1.seconds, $0.name) }
        if let up = stats["ollama_up"] {
            s.ollamaUp = up >= 1
            s.ollamaModels = stats["ollama_models_loaded"].map { Int($0.rounded()) }
        }
        return s
    }

    static func duration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return String(format: "%dh %02dm", s / 3600, (s % 3600) / 60) }
        return "\(s / 86400)d \((s % 86400) / 3600)h"
    }

    static func bytes(_ value: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter.string(fromByteCount: Int64(value))
    }
}
