import Foundation
import Darwin

// Host-only quota fetchers. They launch the user's installed `codex` and `claude` CLIs
// and read what those tools print. This file never reads tokens, credentials or the
// keychain and makes no network or model requests of its own. Nothing here logs,
// prints or stores emails, account ids or tokens. Login emails and plan names are read only
// from the Claude profile state file (oauthAccount.emailAddress / planDisplayName) and the
// Codex app-server's account/read answer; they are kept in memory for the UI and nothing else.

/// `description` is for the terminal (`--check`); the UI shows only the hint for `reason`.
struct FetchError: Error, CustomStringConvertible {
    let description: String
    let reason: FetchFailure
    init(_ description: String, reason: FetchFailure = .failed) {
        self.description = description
        self.reason = reason
    }
}

/// The failure category of any error a fetcher throws.
func fetchFailure(of error: Error) -> FetchFailure {
    (error as? FetchError)?.reason ?? .failed
}

var realHome: URL {
    let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    return URL(fileURLWithPath: home)
}

/// The app's data folder: ~/Library/Application Support/AILimits, or AI_LIMITS_DATA_DIR
/// (absolute or "~/...") for isolated test runs. The widget always reads the fixed folder.
/// nil when AI_LIMITS_DATA_DIR is set but is not such a path: the app then refuses to start
/// rather than silently using the real folder.
func appDataDirectory(environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = realHome) -> URL? {
    guard let custom = environment["AI_LIMITS_DATA_DIR"], !custom.isEmpty else {
        return home.appendingPathComponent("Library/Application Support/AILimits")
    }
    return expandedPath(custom, home: home).map { URL(fileURLWithPath: $0) }
}

/// AI_LIMITS_DATA_DIR is set: preferences and the login item are kept away from the real app too.
func appDataOverridden(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
    !(environment["AI_LIMITS_DATA_DIR"] ?? "").isEmpty
}

let dataDirectoryError = "error: AI_LIMITS_DATA_DIR must be an absolute path or start with ~/\n"

/// Resolved once per process. Launch.main checks the override before anything reads it.
let appDataFolder: URL = appDataDirectory() ?? { fputs(dataDirectoryError, stderr); exit(64) }()

/// Preferences domain for a test run: its own suite per data folder, so a run with
/// AI_LIMITS_DATA_DIR never changes the real app's settings (onboarding done, Hide Emails, panel).
func preferencesSuiteName(forDataFolder folder: URL) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in folder.standardizedFileURL.path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
    return "local.ai-limits.test-" + String(hash, radix: 16)
}

let appDefaults: UserDefaults = appDataOverridden()
    ? (UserDefaults(suiteName: preferencesSuiteName(forDataFolder: appDataFolder)) ?? .standard)
    : .standard

/// The floating panel's saved frame; a test run keeps its own.
let panelFrameName = appDataOverridden() ? "AILimitsPosition-test" : "AILimitsPosition"

/// Where the host publishes the widget snapshot (the data folder).
var hostSnapshotURL: URL { appDataFolder.appendingPathComponent("widget-snapshot.json") }

func iso8601(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

/// A plausible login email from a JSON value: one line, at most 254 characters, with "@"
/// between a local part and a domain. Anything else is dropped.
func sanitizedEmail(_ value: Any?) -> String? {
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          (3...254).contains(text.count),
          !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
          let at = text.lastIndex(of: "@"), at != text.startIndex, text.index(after: at) != text.endIndex
    else { return nil }
    return text
}

/// A short one-line plan name ("Claude Max"); nil for anything else.
func sanitizedPlanName(_ value: Any?) -> String? {
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          (1...40).contains(text.count),
          !text.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return text
}

private func finiteNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.isFinite else { return nil }
    return number.doubleValue
}

private func clampPercent(_ value: Double) -> Double { max(0, min(100, value)) }

private func readJSONObject(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Child process helpers

/// CLI path: accounts.json override, the usual install folders, then the login shell (Accounts.swift).
func resolveCLI(_ name: String) -> String? { CLILocator.shared.locate(name) }

/// The CLI's own folder goes first on PATH: node-based CLIs expect their node next to them. `network` fills in
/// the proxy settings that the app was not itself started with.
func childEnvironment(removingClaudeVariables: Bool, executable: String,
                      network: [String: String] = ShellNetworkSettings.shared.current()) -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    if removingClaudeVariables {
        environment = environment.filter { !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("ANTHROPIC") }
    }
    environment.merge(network) { own, _ in own }
    var path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
    let folder = (executable as NSString).deletingLastPathComponent
    path.removeAll { $0 == folder }
    path.insert(folder, at: 0)
    let required = [realHome.appendingPathComponent(".local/bin").path,
                    "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    for directory in required where !path.contains(directory) { path.append(directory) }
    environment["PATH"] = path.joined(separator: ":")
    return environment
}

/// Children started by the fetchers, so quitting the app does not leave them behind.
final class ChildProcesses: @unchecked Sendable {
    static let shared = ChildProcesses()
    private let lock = NSLock()
    private var signals: [pid_t: (group: Bool, signal: Int32)] = [:]

    /// `group`: signal its whole process group. `signal`: what makes it quit.
    func add(_ pid: pid_t, group: Bool, signal: Int32 = SIGTERM) { lock.lock(); signals[pid] = (group, signal); lock.unlock() }
    func remove(_ pid: pid_t) { lock.lock(); signals[pid] = nil; lock.unlock() }
    func terminateAll() {
        lock.lock(); let current = signals; lock.unlock()
        for (pid, child) in current { kill(child.group ? -pid : pid, child.signal) }
    }
}

private let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN); return () }()

/// Waits on `fd` until `deadline`. Returns nil on timeout, empty Data on EOF.
func readChunk(_ fd: Int32, until deadline: Date) -> Data? {
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { return nil }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, Int32(min(remaining, 0.25) * 1000) + 1)
        if ready < 0 { if errno == EINTR { continue }; return Data() }
        if ready == 0 { continue }
        let count = read(fd, &buffer, buffer.count)
        if count > 0 { return Data(buffer[0..<count]) }
        if count < 0, errno == EINTR || errno == EAGAIN { continue }
        return Data()
    }
}

// MARK: - Codex

/// Turns an `account/rateLimits/read` response line into Usage. Windows up to one day
/// are the session limit (primary); longer windows are the weekly limit (secondary).
func codexUsage(fromResponse data: Data, now: Date) throws -> Usage {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw FetchError("Codex: unreadable app-server response")
    }
    if let error = object["error"] { throw codexError(error) }
    guard let result = object["result"] as? [String: Any],
          let limits = result["rateLimits"] as? [String: Any] else {
        throw FetchError("Codex: response has no rateLimits", reason: .noPlanLimits)
    }
    var session: Quota?
    var weekly: Quota?
    for slot in ["primary", "secondary"] {
        guard let window = limits[slot] as? [String: Any], let used = finiteNumber(window["usedPercent"]) else { continue }
        var reset: String?
        if var seconds = finiteNumber(window["resetsAt"]) {
            if seconds > 100_000_000_000 { seconds /= 1000 }  // tolerate milliseconds
            reset = iso8601(Date(timeIntervalSince1970: seconds))
        } else if let text = window["resetsAt"] as? String, parsedDate(text) != nil {
            reset = text
        }
        let quota = Quota(usedPercent: clampPercent(used), resetsAt: reset)
        let isSession = finiteNumber(window["windowDurationMins"]).map { $0 <= 1440 } ?? (slot == "primary")
        if isSession { if session == nil { session = quota } } else if weekly == nil { weekly = quota }
    }
    guard session != nil || weekly != nil else { throw FetchError("Codex: no rate-limit windows reported", reason: .noPlanLimits) }
    return Usage(provider: "codex", updatedAt: iso8601(now), primary: session, secondary: weekly)
}

/// What an app-server error means, by the wording of codex 0.177. The text itself is never kept: it can
/// carry a URL and the server's answer, so only the code and the HTTP status go into the description.
func codexError(_ error: Any) -> FetchError {
    let fields = error as? [String: Any]
    let code = finiteNumber(fields?["code"]).map { String(format: "%.0f", $0) } ?? "without a code"
    let message = (fields?["message"] as? String ?? "").lowercased()
    if code == "-32600", message.contains("authentication required") {
        return message.contains("chatgpt authentication")
            ? FetchError("Codex: signed in with an API key, which has no plan limits", reason: .noPlanLimits)
            : FetchError("Codex: not signed in", reason: .notLoggedIn)
    }
    let status = message.range(of: #"failed: [1-5]\d\d\b"#, options: .regularExpression).map { String(message[$0].suffix(3)) }
    // The app-server lets an expired login through; it is the service that turns it down.
    if status == "401" { return FetchError("Codex: the login expired (HTTP 401)", reason: .notLoggedIn) }
    return FetchError("Codex: app-server error \(code)" + (status.map { " (HTTP \($0))" } ?? ""))
}

/// Host-only facts from the same response: window lengths (for pace) and the plan.
/// Never published to the widget; account ids and other fields are ignored.
struct CodexMeta: Equatable {
    var sessionWindow: TimeInterval?
    var weeklyWindow: TimeInterval?
    var plan: String?
    /// Remaining credit balance when the plan carries credits (not unlimited).
    var credits: Double?
}

func codexMeta(fromResponse data: Data) -> CodexMeta {
    var meta = CodexMeta()
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let limits = (object["result"] as? [String: Any])?["rateLimits"] as? [String: Any] else { return meta }
    for slot in ["primary", "secondary"] {
        guard let window = limits[slot] as? [String: Any], let minutes = finiteNumber(window["windowDurationMins"]),
              minutes > 0 else { continue }
        if minutes <= 1440 { meta.sessionWindow = meta.sessionWindow ?? minutes * 60 }
        else { meta.weeklyWindow = meta.weeklyWindow ?? minutes * 60 }
    }
    if let plan = limits["planType"] as? String { meta.plan = codexPlanName(plan) }
    if let credits = limits["credits"] as? [String: Any], credits["hasCredits"] as? Bool == true,
       credits["unlimited"] as? Bool != true {
        let balance = finiteNumber(credits["balance"]) ?? (credits["balance"] as? String).flatMap(Double.init)
        if let balance, balance.isFinite, balance > 0 { meta.credits = balance }
    }
    return meta
}

/// Display name of a Codex plan type: "pro" -> "Pro", "plus" -> "Plus", "team", "business",
/// "enterprise", "edu" title-cased, any other short word title-cased as it is. Only a short
/// plain word is shown; "unknown" and anything else give nil.
func codexPlanName(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    guard (1...24).contains(trimmed.count), trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
          trimmed.lowercased() != "unknown" else { return nil }
    let known = ["pro": "Pro", "plus": "Plus", "team": "Team", "business": "Business", "enterprise": "Enterprise", "edu": "Edu"]
    return known[trimmed.lowercased()] ?? trimmed.replacingOccurrences(of: "_", with: " ").capitalized
}

/// The login of a Codex home, from the app-server's account/read answer. Host-only, in memory.
struct CodexAccountInfo: Equatable, Sendable {
    var email: String?
    var plan: String?
}

/// Parses `{"id":3,"result":{"account":{"type":"chatgpt","email":"...","planType":"pro"},...}}`.
/// Only result.account.email and result.account.planType are read. nil when there is no
/// account, an error, or neither field (an API-key login carries no email or plan).
func codexAccount(fromResponse data: Data) -> CodexAccountInfo? {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          object["error"] == nil,
          let account = (object["result"] as? [String: Any])?["account"] as? [String: Any] else { return nil }
    let info = CodexAccountInfo(email: sanitizedEmail(account["email"]),
                                plan: (account["planType"] as? String).flatMap(codexPlanName))
    return info.email == nil && info.plan == nil ? nil : info
}

struct CodexReading {
    let usage: Usage
    let meta: CodexMeta
    /// From account/read in the same session; nil when that request failed or had no login.
    var account: CodexAccountInfo? = nil
}

/// Asks `codex app-server` for the current rate limits over newline-delimited JSON-RPC.
/// A configured home is passed as CODEX_HOME; otherwise the inherited environment decides.
func fetchCodexUsage(_ account: AccountConfig, timeout: TimeInterval = 20) throws -> CodexReading {
    _ = ignoreSigpipe
    guard let binary = resolveCLI("codex") else { throw FetchError("Codex: codex CLI not found", reason: .cliNotFound) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = ["app-server"]
    var environment = childEnvironment(removingClaudeVariables: false, executable: binary)
    if let home = account.directory { environment["CODEX_HOME"] = home }
    process.environment = environment
    process.currentDirectoryURL = realHome
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { throw FetchError("Codex: could not start codex app-server") }
    let pid = process.processIdentifier
    ChildProcesses.shared.add(pid, group: false)
    defer {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        let grace = Date().addingTimeInterval(2)
        while process.isRunning && Date() < grace { usleep(50_000) }
        if process.isRunning { kill(pid, SIGKILL) }
        process.waitUntilExit()
        ChildProcesses.shared.remove(pid)
    }
    let deadline = Date().addingTimeInterval(timeout)
    let reader = output.fileHandleForReading.fileDescriptor
    var buffer = Data()

    func send(_ line: String) throws {
        do { try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }
        catch { throw FetchError("Codex: app-server closed its input") }
    }
    func response(id: Int, until limit: Date? = nil) throws -> Data {
        let deadline = min(deadline, limit ?? deadline)
        while true {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   finiteNumber(object["id"]).map({ Int($0) }) == id {
                    return line
                }
            }
            guard let chunk = readChunk(reader, until: deadline) else { throw FetchError("Codex: app-server timed out") }
            if chunk.isEmpty { throw FetchError("Codex: app-server exited early") }
            buffer.append(chunk)
        }
    }

    try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ai-limits","title":"AI Limits","version":"1"}}}"#)
    let initialized = try response(id: 1)
    if let object = (try? JSONSerialization.jsonObject(with: initialized)) as? [String: Any], object["error"] != nil {
        throw FetchError("Codex: app-server rejected initialize")
    }
    try send(#"{"method":"initialized"}"#)
    try send(#"{"id":2,"method":"account/rateLimits/read"}"#)
    let line = try response(id: 2)
    let usage = try codexUsage(fromResponse: line, now: Date())
    // The login's email and plan, in the same session. Optional: a failure or a slow answer
    // never fails the limits that were already read.
    var account: CodexAccountInfo?
    if (try? send(#"{"id":3,"method":"account/read","params":{}}"#)) != nil,
       let answer = try? response(id: 3, until: Date().addingTimeInterval(5)) {
        account = codexAccount(fromResponse: answer)
    }
    return CodexReading(usage: usage, meta: codexMeta(fromResponse: line), account: account)
}

// MARK: - Claude: terminal text

/// Strips terminal escapes. Absolute cursor moves and CR/LF become line breaks;
/// horizontal cursor moves become a space so words stay apart. Whitespace is collapsed.
func terminalLines(_ raw: String) -> [String] {
    let scalars = Array(raw.unicodeScalars)
    var output = String.UnicodeScalarView()
    var atHome = false
    var pendingCR = false
    var index = 0
    while index < scalars.count {
        let scalar = scalars[index]
        if scalar == "\u{1B}" {
            guard index + 1 < scalars.count else { break }
            let next = scalars[index + 1]
            if next == "[" {
                var end = index + 2
                while end < scalars.count, !(0x40...0x7E).contains(scalars[end].value) { end += 1 }
                guard end < scalars.count else { break }
                let params = String(String.UnicodeScalarView(scalars[(index + 2)..<end]))
                switch scalars[end] {
                case "J" where params == "2" || (atHome && (params.isEmpty || params == "0")):
                    output = String.UnicodeScalarView()
                    pendingCR = false
                case "K" where params == "2" || (pendingCR && (params.isEmpty || params == "0")):
                    while let last = output.last, last != "\n" { output.removeLast() }
                    pendingCR = false
                case "H", "f":
                    atHome = ["", "1", ";", "1;1"].contains(params)
                    pendingCR = false
                    output.append("\n")
                case "C", "G": atHome = false; output.append(" ")
                default: break
                }
                index = end + 1
            } else if ["]", "P", "^", "_", "X"].contains(next) {
                var end = index + 2
                while end < scalars.count {
                    if scalars[end] == "\u{07}" { end += 1; break }
                    if scalars[end] == "\u{1B}", end + 1 < scalars.count, scalars[end + 1] == "\\" { end += 2; break }
                    end += 1
                }
                index = end
            } else {
                var end = index + 1
                while end < scalars.count, (0x20...0x2F).contains(scalars[end].value) { end += 1 }
                index = min(end + 1, scalars.count)
            }
            continue
        }
        atHome = false
        if pendingCR && scalar != "\n" { output.append("\n") }
        pendingCR = scalar == "\r"
        if pendingCR { index += 1; continue }
        if scalar == "\n" {
            output.append("\n")
        } else if scalar == "\t" {
            output.append(" ")
        } else if scalar.value >= 0x20, scalar.value != 0x7F, !(0x80...0x9F).contains(scalar.value) {
            output.append(scalar)
        }
        index += 1
    }
    return String(output).split(separator: "\n").map {
        $0.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }.filter { !$0.isEmpty }
}

func containsTrustPrompt(_ lines: [String]) -> Bool {
    let questions = ["doyoutrustthisfolder?", "doyoutrustthefilesinthisfolder?"]
    let prompts = questions + questions.map { "quicksafetycheck:" + $0 }
        + ["yes,itrustthisfolder", "1.yes,itrustthisfolder"]
    let border = CharacterSet(charactersIn: " │┃║╭╮╰╯─❯>")
    var candidates: [String] = []
    for line in lines {
        let part = line.trimmingCharacters(in: border).lowercased().filter { !$0.isWhitespace }
        guard !part.isEmpty else { continue }
        candidates = (candidates + [""]).map { $0 + part }.filter { candidate in
            prompts.contains { $0.hasPrefix(candidate) }
        }
        if candidates.contains(where: prompts.contains) { return true }
    }
    return false
}

/// Claude Code's first-run onboarding (theme choice) instead of /usage. Spaces may be lost
/// (cursor moves), so every gap is optional. It needs the heading plus both theme options, so
/// a sentence that merely quotes the heading or mentions /theme does not count, and a screen
/// with quota percentages (a real /usage reading) never does.
func containsClaudeSetupScreen(_ lines: [String]) -> Bool {
    let text = lines.joined(separator: " ")
    func has(_ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    guard has(#"choose\s*the\s*text\s*style\s*that\s*looks\s*best"#), has(#"dark\s*mode"#), has(#"light\s*mode"#) else { return false }
    return !has(#"\d+(?:\.\d+)?\s*%\s*used"#)
}

private func firstMatch(_ pattern: String, in text: String) -> [String?]? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
}

private let monthNumbers = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
                            "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]

/// "8:29am", "5am", "Nov 10 at 4:59am", "Nov 10, 4:59am", "Jan 1, 2027 at 5am" (whitespace optional)
/// in `zone`, relative to `now`. A bare time is its next occurrence; a date without a year is in the
/// current year, or in the next one when it would be more than a day in the past.
func parseClaudeReset(_ text: String, zone: TimeZone, now: Date) -> Date? {
    // Commas stay: without one "Dec 1, 11am" reads as December 11, 1am.
    let compact = text.lowercased().filter { !$0.isWhitespace }
    guard let parts = firstMatch(#"^(?:([a-z]{3})[a-z]*\.?(\d{1,2})(?:,(20\d{2}))?(?:,|at)?)?(\d{1,2})(?::(\d{2}))?(am|pm)?$"#, in: compact),
          let hourText = parts[4], var hour = Int(hourText) else { return nil }
    let minute = parts[5].flatMap { Int($0) } ?? 0
    if let meridiem = parts[6] {
        guard (1...12).contains(hour) else { return nil }
        if meridiem == "am" { hour = hour == 12 ? 0 : hour } else if hour < 12 { hour += 12 }
    } else if parts[5] == nil {
        return nil  // a bare number is not a time
    }
    guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    if let monthText = parts[1], let dayText = parts[2] {
        guard let month = monthNumbers[monthText], let day = Int(dayText), (1...31).contains(day) else { return nil }
        let namedYear = parts[3].flatMap { Int($0) }
        let year = namedYear ?? calendar.component(.year, from: now)
        guard let candidate = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))
        else { return nil }
        if namedYear == nil, candidate < now.addingTimeInterval(-86_400) {
            return calendar.date(from: DateComponents(year: year + 1, month: month, day: day, hour: hour, minute: minute))
        }
        return candidate
    }
    var components = calendar.dateComponents([.year, .month, .day], from: now)
    components.hour = hour
    components.minute = minute
    guard let today = calendar.date(from: components) else { return nil }
    return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
}

struct ClaudeUsageReading {
    let usage: Usage
    let models: [ModelQuota]
    /// All three main pieces are present: used to stop reading early.
    var isComplete: Bool { usage.primary != nil && usage.secondary?.resetsAt != nil }
}

/// What one forced repaint of the `/usage` screen shows.
enum ClaudeUsageScreen { case partial, refreshing, settled }

/// Until the server answers, `/usage` shows the numbers of an earlier reading (or none) and says so
/// below them: "Refreshing usage…" or "Loading usage data…". Only a whole frame proves that the line is
/// gone, so `.settled` also needs the key hint that ends the screen ("Esc to close") after the numbers.
func claudeUsageScreen(_ raw: String) -> ClaudeUsageScreen {
    let lines = terminalLines(raw)
    func last(_ pattern: String) -> Int? {
        lines.lastIndex { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
    }
    if last(#"refreshing\s*usage|loading\s*usage\s*data"#) != nil { return .refreshing }
    guard let numbers = last(#"%\s*used"#), let hint = last(#"esc\s*to\s*\w"#), hint > numbers else { return .partial }
    return .settled
}

/// Pure parser for the `/usage` screen: terminal text (escapes allowed) + now -> usage.
/// Percentages on the screen are USED percentages.
func parseClaudeUsage(_ raw: String, now: Date, readSeconds: TimeInterval = 0, warmup: String = "") throws -> ClaudeUsageReading {
    guard readSeconds < 12 else { throw FetchError("Claude: /usage read timed out", reason: .failed) }
    let lines = terminalLines(raw)
    // Only a prompt can survive from warmup, and only when there was no later content or erase.
    let promptLines = lines.isEmpty ? terminalLines(warmup + raw) : lines
    if containsTrustPrompt(promptLines) {
        throw FetchError("Claude: the probe folder is not trusted yet (open claude there once and confirm)", reason: .probeNotTrusted)
    }
    let border = CharacterSet(charactersIn: " │┃║╭╮╰╯─❯>")
    if promptLines.contains(where: {
        ["select login method", "select login method:", "not logged in · please run /login"]
            .contains($0.trimmingCharacters(in: border).lowercased())
    }) { throw FetchError("Claude: sign-in requested", reason: .notLoggedIn) }
    if containsClaudeSetupScreen(promptLines) {
        throw FetchError("Claude: first-run setup is not finished (theme choice)", reason: .setupRequired)
    }
    if lines.joined(separator: " ").range(of: #"showing\s*last[-‑ ]known\s*usage"#, options: [.regularExpression, .caseInsensitive]) != nil {
        throw FetchError("Claude: /usage showed a previous reading", reason: .usageUnavailable)
    }
    // Split into sections, each starting at a "Current session" / "Current week (X)" header.
    var sections: [(title: String?, body: String)] = []
    let header = try! NSRegularExpression(pattern: #"Current\s*(?:session|week\s*\(([^)]*)\))(?=\s*(?:$|[^\p{L}\s]))"#, options: [.caseInsensitive])
    for line in lines {
        let range = NSRange(line.startIndex..., in: line)
        let matches = header.matches(in: line, range: range)
        if matches.isEmpty {
            if !sections.isEmpty { sections[sections.count - 1].body += "\n" + line }
            continue
        }
        if let first = matches.first, let prefix = Range(NSRange(location: 0, length: first.range.location), in: line),
           !sections.isEmpty {
            sections[sections.count - 1].body += "\n" + line[prefix]
        }
        for (offset, match) in matches.enumerated() {
            let title = Range(match.range(at: 1), in: line).map { String(line[$0]).trimmingCharacters(in: .whitespaces) }
            let bodyStart = match.range.location + match.range.length
            let bodyEnd = offset + 1 < matches.count ? matches[offset + 1].range.location : range.length
            let body = Range(NSRange(location: bodyStart, length: bodyEnd - bodyStart), in: line).map { String(line[$0]) } ?? ""
            sections.append((title, body))
        }
    }
    var session: Quota?
    var week: Quota?
    var models: [ModelQuota] = []
    for section in sections {
        guard let percentText = firstMatch(#"^[\s\p{S}\p{Pd}\[\]│|:·]*(\d+(?:\.\d+)?)\s*%\s*used"#, in: section.body)?[1],
              let used = Double(percentText) else { continue }
        var resetsAt: String?
        if let resetText = firstMatch(#"Resets?\s*([^\n]*)"#, in: section.body)?[1] {
            var timeText = resetText
            var zone = TimeZone.current
            if let zoneParts = firstMatch(#"^(.*?)\(\s*([A-Za-z][A-Za-z0-9_+\-/ ]*?)\s*\)"#, in: resetText) {
                timeText = zoneParts[1] ?? ""
                // Any IANA name; a bare abbreviation ("PST") as a fallback; else the system zone.
                if let name = zoneParts[2]?.replacingOccurrences(of: " ", with: ""),
                   let named = TimeZone(identifier: name) ?? TimeZone(abbreviation: name) {
                    zone = named
                }
            }
            resetsAt = parseClaudeReset(timeText, zone: zone, now: now).map(iso8601)
        }
        let quota = Quota(usedPercent: clampPercent(used), resetsAt: resetsAt)
        guard let title = section.title else { session = quota; continue }
        if title.lowercased().filter({ !$0.isWhitespace }) == "allmodels" { week = quota; continue }
        guard !title.isEmpty else { continue }
        let id = "claude-weekly-scoped-" + title.lowercased().split(separator: " ").joined(separator: "-")
        let model = ModelQuota(id: id, title: title, quota: quota)
        // A later repaint of the same section is fresher.
        if let existing = models.firstIndex(where: { $0.id == id }) { models[existing] = model } else { models.append(model) }
    }
    guard session != nil || week != nil else {
        guard lines.contains(where: { $0.rangeOfCharacter(from: .letters) != nil }) else {
            throw FetchError("Claude: /usage did not produce readable fresh output in time", reason: .failed)
        }
        throw FetchError("Claude: /usage did not report quota percentages", reason: .usageUnavailable)
    }
    return ClaudeUsageReading(usage: Usage(provider: "claude", updatedAt: iso8601(now), primary: session, secondary: week),
                              models: models)
}

// MARK: - Claude: pseudo-terminal session

/// What the app takes from a Claude profile state file: oauthAccount.subscriptionCreatedAt,
/// emailAddress and planDisplayName. Everything else in the file is discarded. The email and
/// plan stay in memory only.
struct ClaudeProfile: Equatable, Sendable {
    var anchor: String?
    var email: String?
    var plan: String?
}

/// Pure parser for the state file's content. nil when the content is not a JSON object (a file
/// caught mid-write, say): the caller then keeps what it knew. A parsed file without
/// oauthAccount yields an empty profile (signed out).
func claudeProfile(fromStateData data: Data, now: Date = Date()) -> ClaudeProfile? {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    guard let oauth = object["oauthAccount"] as? [String: Any] else { return ClaudeProfile() }
    let anchor = (oauth["subscriptionCreatedAt"] as? String).flatMap { nextPayment(anchor: $0, now: now) != nil ? $0 : nil }
    return ClaudeProfile(anchor: anchor, email: sanitizedEmail(oauth["emailAddress"]),
                         plan: sanitizedPlanName(oauth["planDisplayName"]))
}

/// nil when the state file exists but cannot be read or parsed (keep the previous profile);
/// an empty profile when there is no state file at all.
func claudeProfile(_ account: AccountConfig) -> ClaudeProfile? {
    guard account.kind == .claude else { return ClaudeProfile() }
    let file = account.claudeStateFile
    guard FileManager.default.fileExists(atPath: file.path) else { return ClaudeProfile() }
    guard let data = try? Data(contentsOf: file) else { return nil }
    return claudeProfile(fromStateData: data)
}

/// Keeps the previous profile when the new read failed (nil).
func mergedClaudeProfile(previous: ClaudeProfile?, read: ClaudeProfile?) -> ClaudeProfile? {
    read ?? previous
}

func claudeSubscriptionAnchor(_ account: AccountConfig) -> String? { claudeProfile(account)?.anchor }

var billingURL: URL { appDataFolder.appendingPathComponent("billing.json") }

/// Manual payment anchors keyed by account id; malformed keys and entries are ignored.
func loadBillingOverrides() -> [String: String] {
    guard let billing = readJSONObject(billingURL) else { return [:] }
    var result: [String: String] = [:]
    for (id, value) in billing where isValidAccountID(id) {
        if let anchor = value as? String, nextPayment(anchor: anchor, now: Date()) != nil { result[id] = anchor }
    }
    return result
}

/// Where the Claude probe runs (AI_LIMITS_PROBE_DIR overrides it); not created here.
var claudeProbeFolderURL: URL {
    if let custom = ProcessInfo.processInfo.environment["AI_LIMITS_PROBE_DIR"], !custom.isEmpty {
        return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
    }
    return appDataFolder.appendingPathComponent("ClaudeProbe")
}

func claudeProbeDirectory() throws -> URL {
    let directory = claudeProbeFolderURL
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    catch { throw FetchError("Claude: cannot create the probe folder") }
    return directory
}

private let TIOCSWINSZ_REQUEST: UInt = 0x8008_7467  // _IOW('t', 103, struct winsize)

/// posix_spawn into a session of its own, with default signals and no descriptors but those in `actions`.
func spawnInOwnSession(_ executable: String, _ arguments: [String], environment: [String: String],
                       actions: inout posix_spawn_file_actions_t?) -> pid_t? {
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    var defaults = sigset_t()
    sigfillset(&defaults)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var mask = sigset_t()
    sigemptyset(&mask)
    posix_spawnattr_setsigmask(&attributes, &mask)
    let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
    posix_spawnattr_setflags(&attributes, Int16(flags))

    let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
    var child: pid_t = 0
    return posix_spawn(&child, executable, &actions, &attributes, argv, envp) == 0 ? child : nil
}

private final class PseudoTerminalChild {
    let master: Int32
    let pid: pid_t
    private var closed = false
    private var stopped = false

    init(executable: String, arguments: [String], environment: [String: String],
         directory: String, rows: UInt16, columns: UInt16) throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0 else { throw FetchError("Claude: no pseudo-terminal available") }
        guard grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master) else {
            close(master); throw FetchError("Claude: pseudo-terminal setup failed")
        }
        let slavePath = String(cString: name)
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ_REQUEST, &size)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)
        guard let child = spawnInOwnSession(executable, arguments, environment: environment, actions: &actions) else {
            close(master); throw FetchError("Claude: could not start claude")
        }
        self.master = master
        self.pid = child
        ChildProcesses.shared.add(child, group: true)
    }

    var hasClosed: Bool { closed }

    /// Reads for up to `seconds`; `done(collected, quietSeconds)` may end the read early.
    func read(for seconds: TimeInterval, done: (Data, TimeInterval) -> Bool) -> Data {
        var collected = Data()
        let deadline = Date().addingTimeInterval(seconds)
        var lastOutput = Date()
        while !closed && Date() < deadline {
            let slice = min(deadline, Date().addingTimeInterval(0.2))
            if let chunk = readChunk(master, until: slice) {
                if chunk.isEmpty { closed = true } else { collected.append(chunk); lastOutput = Date() }
            }
            if done(collected, Date().timeIntervalSince(lastOutput)) { break }
        }
        return collected
    }

    func resize(rows: UInt16, columns: UInt16) {
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ_REQUEST, &size)
        kill(pid, SIGWINCH)
    }

    /// SIGTERM to the child's process group, SIGKILL after a short grace, then reap. Runs once.
    /// The output is read to the end meanwhile: a CLI stuck on a full terminal cannot finish by itself, and
    /// killed in the middle of a settings write Claude Code leaves a .claude.json.tmp file behind.
    func stop() {
        guard !stopped else { return }
        stopped = true
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        var status: Int32 = 0
        var reaped = false
        let grace = Date().addingTimeInterval(3)
        while Date() < grace {
            if waitpid(pid, &status, WNOHANG) == pid { reaped = true; break }
            if closed { usleep(50_000) } else if readChunk(master, until: Date().addingTimeInterval(0.05))?.isEmpty == true { closed = true }
        }
        kill(target, SIGKILL)  // the child itself when the grace is over, or leftovers in its own group
        close(master)  // before the wait: unread output can hold up even a killed child
        if !reaped { _ = waitpid(pid, &status, 0) }
        ChildProcesses.shared.remove(pid)
    }
}

/// Runs `claude /usage` for one Claude account in a pseudo-terminal. The first paint may show
/// cached numbers, so only a full repaint, forced by a window resize, is parsed: the first one
/// after the CLI has finished refreshing, or one after ~10 s when the screen does not tell.
func fetchClaudeUsage(_ account: AccountConfig) throws -> ClaudeUsageReading {
    guard let binary = resolveCLI("claude") else { throw FetchError("Claude: claude CLI not found", reason: .cliNotFound) }
    let directory = try claudeProbeDirectory()
    return try readClaudeUsage(binary: binary, environment: claudeEnvironment(account, binary: binary), directory: directory)
}

/// CLAUDE_* variables are dropped, so the default login never inherits a CLAUDE_CONFIG_DIR.
func claudeEnvironment(_ account: AccountConfig, binary: String,
                       network: [String: String] = ShellNetworkSettings.shared.current()) -> [String: String] {
    var environment = childEnvironment(removingClaudeVariables: true, executable: binary, network: network)
    environment["TERM"] = "xterm-256color"
    // The session lasts a few seconds: the user's hooks, plugins and MCP servers would only be started
    // to be cut off. Sign-in and settings.json "env" work as usual; older versions ignore the variable.
    environment["CLAUDE_CODE_SAFE_MODE"] = "1"
    if let configDirectory = account.directory { environment["CLAUDE_CONFIG_DIR"] = configDirectory }
    return environment
}

/// The session itself; the limits are parameters for the self-test only.
func readClaudeUsage(binary: String, environment: [String: String], directory: URL,
                     warmupLimit: TimeInterval = 10, repaintLimit: TimeInterval = 5) throws -> ClaudeUsageReading {
    let child = try PseudoTerminalChild(executable: binary, arguments: ["/usage"], environment: environment,
                                        directory: directory.path, rows: 50, columns: 160)
    defer { child.stop() }

    // While this screen is open the CLI reads a week of the profile's logs, gigabytes of them, so it is
    // closed as soon as the refresh line has come and gone.
    let warmupStarted = Date()
    let warmupEnd = warmupStarted.addingTimeInterval(warmupLimit)
    var warmup = child.read(for: warmupLimit) { data, _ in claudeUsageScreen(String(decoding: data, as: UTF8.self)) == .refreshing }
    var started = Date()
    var fresh = Data()
    var settled = false
    var rows: UInt16 = 120  // tall enough for the whole screen; another size each time, or nothing is repainted
    while !settled, !child.hasClosed, Date() < warmupEnd {
        child.resize(rows: rows, columns: 170)
        rows = rows == 120 ? 121 : 120
        started = Date()
        fresh = child.read(for: min(1, warmupEnd.timeIntervalSinceNow)) { data, _ in
            claudeUsageScreen(String(decoding: data, as: UTF8.self)) != .partial
        }
        settled = claudeUsageScreen(String(decoding: fresh, as: UTF8.self)) == .settled
        warmup.append(fresh)
        if !settled { warmup.append(child.read(for: min(0.4, warmupEnd.timeIntervalSinceNow)) { _, _ in false }) }
    }
    let promptHistory = Date().timeIntervalSince(warmupStarted) < 12 ? String(decoding: warmup, as: UTF8.self) : ""
    if child.hasClosed && warmup.isEmpty { throw FetchError("Claude: claude exited without output") }

    if !settled {
        child.resize(rows: 60, columns: 170)
        started = Date()
        fresh = child.read(for: repaintLimit) { data, quiet in
            guard quiet >= 1.5, !data.isEmpty else { return false }
            return (try? parseClaudeUsage(String(decoding: data, as: UTF8.self), now: Date()))?.isComplete ?? false
        }
    }
    let now = Date()
    do {
        return try parseClaudeUsage(String(decoding: fresh, as: UTF8.self), now: now, readSeconds: now.timeIntervalSince(started), warmup: promptHistory)
    } catch let error as FetchError where error.reason == .usageUnavailable {
        // No fresh percentages: a signed-out CLI shows costs instead, so ask it once.
        child.stop()
        throw claudeUsageError(error, authState: claudeAuthStatus(binary: binary, environment: environment, directory: directory))
    }
}

/// Refines a /usage `.usageUnavailable` error by the CLI's login state; unknown keeps the original.
func claudeUsageError(_ error: FetchError, authState: ClaudeAuthState) -> FetchError {
    switch authState {
    case .signedOut:
        return FetchError("Claude: the CLI is signed out or its login expired (auth status: not logged in)", reason: .notLoggedIn)
    case .signedIn(let method) where !claudeSubscriptionAuthMethods.contains(method):
        return FetchError("Claude: /usage reported no plan limits; the CLI uses an API-key login, which has none", reason: .usageUnavailable)
    default:
        return error
    }
}

/// What `claude auth status --json` says about the profile's login.
enum ClaudeAuthState: Equatable {
    case signedIn(method: String)
    case signedOut
    case unknown
}

/// authMethod values of a subscription login, the only kind with plan limits in /usage.
let claudeSubscriptionAuthMethods: Set<String> = ["claude.ai", "oauth_token", "oauth"]

/// Reads only `loggedIn` and `authMethod` from the raw status output. The output also names the
/// account's email and organization; nothing else is decoded, kept or returned.
func claudeAuthState(fromStatusOutput data: Data) -> ClaudeAuthState {
    let text = String(decoding: data.prefix(65536), as: UTF8.self)
    func capture(_ pattern: String) -> String? {  // case-sensitive, unlike firstMatch
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
    guard let loggedIn = capture(#""loggedIn"\s*:\s*(true|false)"#) else { return .unknown }
    guard loggedIn == "true" else { return .signedOut }
    guard let method = capture(#""authMethod"\s*:\s*"([a-z_.]{1,32})""#), method != "none" else { return .unknown }
    return .signedIn(method: method)
}

/// Runs `claude auth status --json` once, without a terminal or input, with the probe's
/// environment and folder. Gives .unknown on any failure or after `timeout`.
func claudeAuthStatus(binary: String, environment: [String: String], directory: URL, timeout: TimeInterval = 10) -> ClaudeAuthState {
    _ = ignoreSigpipe
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = ["auth", "status", "--json"]
    process.environment = environment
    process.currentDirectoryURL = directory
    let output = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return .unknown }
    let pid = process.processIdentifier
    ChildProcesses.shared.add(pid, group: false)
    defer {
        if process.isRunning { process.terminate() }
        let grace = Date().addingTimeInterval(2)
        while process.isRunning && Date() < grace { usleep(50_000) }
        if process.isRunning { kill(pid, SIGKILL) }
        process.waitUntilExit()
        ChildProcesses.shared.remove(pid)
    }
    let deadline = Date().addingTimeInterval(timeout)
    let reader = output.fileHandleForReading.fileDescriptor
    var buffer = Data()
    while true {
        guard let chunk = readChunk(reader, until: deadline) else { return .unknown }
        if chunk.isEmpty { break }
        buffer.append(chunk)
        if buffer.count > 65536 { return .unknown }
    }
    return claudeAuthState(fromStatusOutput: buffer)
}
