import Foundation
import Darwin

// Which accounts the app shows and where their CLIs live. The list comes from an optional
// user-edited accounts.json; without it the installed CLIs are detected. Nothing here reads
// credentials: only paths and the user's own labels (the --accounts report also shows the
// Claude login email from the profile state file, masked).

struct AccountConfig: Equatable, Sendable {
    let id: String
    let kind: AccountKind
    let name: String
    /// Claude: passed as CLAUDE_CONFIG_DIR; nil = the default login (the variable stays unset).
    /// Codex: passed as CODEX_HOME; nil = the inherited environment or ~/.codex.
    let directory: String?

    var slot: AccountSlot { AccountSlot(id: id, kind: kind, name: name) }

    /// Same id, type and folder: the same login, whatever its name. A fetch result is applied
    /// only while its account still matches this way.
    func sameFolder(as other: AccountConfig) -> Bool {
        other.id == id && other.kind == kind && other.directory == directory
    }

    /// Claude profile state file; only oauthAccount.subscriptionCreatedAt, emailAddress and
    /// planDisplayName are read from it (Fetchers.swift).
    var claudeStateFile: URL {
        directory.map { URL(fileURLWithPath: $0).appendingPathComponent(".claude.json") }
            ?? realHome.appendingPathComponent(".claude.json")
    }
}

struct AccountsConfiguration: Equatable, Sendable {
    var accounts: [AccountConfig] = []
    /// "claude" / "codex" -> absolute executable path from accounts.json.
    var cli: [String: String] = [:]
    /// Short human-readable problem with accounts.json; nil when there is none.
    var warning: String?
    /// false: the list was auto-detected (no file, or a file without usable entries).
    var fromFile = false

    var slots: [AccountSlot] { accounts.map(\.slot) }
    var ids: [String] { accounts.map(\.id) }
    var codexAccounts: [AccountConfig] { accounts.filter { $0.kind == .codex } }
    var claudeAccounts: [AccountConfig] { accounts.filter { $0.kind == .claude } }
}

var accountsURL: URL { appDataFolder.appendingPathComponent("accounts.json") }

func accountsModificationDate() -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: accountsURL.path))?[.modificationDate] as? Date
}

/// "~" and "~/x" expand against `home`; the result must be absolute.
func expandedPath(_ text: String, home: URL) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    var path = trimmed
    if trimmed == "~" { path = home.path } else if trimmed.hasPrefix("~/") { path = home.path + trimmed.dropFirst(1) }
    guard path.hasPrefix("/") else { return nil }
    return (path as NSString).standardizingPath
}

// MARK: - accounts.json

struct ParsedAccountsFile {
    var accounts: [AccountConfig]
    var cli: [String: String]
    var problems: [String]
    /// Place in the file's list of every id in it: of the usable entry, else of the first one with that id.
    var places: [String: Int]
    /// Place of an entry dropped for repeating the id or the Codex home of an earlier one -> id of that one.
    var repeats: [Int: String]
}

/// Pure parser. nil when the data is not a JSON object with an "accounts" list; otherwise bad
/// entries are dropped with a problem each, and default names are filled in.
func parseAccountsFile(_ data: Data, home: URL, isExecutable: (String) -> Bool) -> ParsedAccountsFile? {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let list = object["accounts"] as? [Any] else { return nil }
    var problems: [String] = []
    var entries: [(id: String, kind: AccountKind, name: String?, directory: String?)] = []
    var places: [String: Int] = [:]
    var repeats: [Int: String] = [:]
    for (offset, item) in list.enumerated() {
        let label = L("entry \(offset + 1)", "запись \(offset + 1)")
        guard let entry = item as? [String: Any] else {
            problems.append(L("\(label) is not an object", "\(label) не объект")); continue
        }
        if let id = entry["id"] as? String, places[id] == nil { places[id] = offset }
        guard let id = entry["id"] as? String, isValidAccountID(id) else {
            problems.append(L("\(label): id must be 1-32 characters a-z, 0-9 or -",
                              "\(label): id должен быть из 1-32 символов a-z, 0-9 или -")); continue
        }
        guard !entries.contains(where: { $0.id == id }) else {
            repeats[offset] = id
            problems.append(L("\(label): duplicate id \"\(id)\"", "\(label): повторный id \"\(id)\"")); continue
        }
        guard let kind = (entry["type"] as? String).flatMap(AccountKind.init(rawValue:)) else {
            problems.append(L("\(label): type must be \"claude\" or \"codex\"", "\(label): type должен быть \"claude\" или \"codex\"")); continue
        }
        let key = kind == .claude ? "configDir" : "home"
        var directory: String?
        if let raw = entry[key] {
            guard let text = raw as? String, let path = expandedPath(text, home: home) else {
                problems.append(L("\(label): \(key) must be an absolute path", "\(label): \(key) должен быть абсолютным путём")); continue
            }
            directory = path
        }
        // Several Codex logins need separate homes; only one may use the default (~/.codex).
        if kind == .codex {
            let homeKey = codexHomeKey(directory, home: home)
            if let earlier = entries.first(where: { $0.kind == .codex && codexHomeKey($0.directory, home: home) == homeKey }) {
                repeats[offset] = earlier.id
                problems.append(directory == nil || homeKey == codexHomeKey(nil, home: home)
                    ? L("\(label): only one codex account can use the default home; give it its own \"home\"",
                        "\(label): основной home может быть только у одного аккаунта codex; укажите отдельный \"home\"")
                    : L("\(label): another codex account already uses this home",
                        "\(label): этот home уже занят другим аккаунтом codex"))
                continue
            }
        }
        let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.append((id, kind, name.flatMap { $0.isEmpty ? nil : String($0.prefix(32)) }, directory))
        places[id] = offset
    }
    if entries.count > maxAccounts {
        problems.append(L("only the first \(maxAccounts) accounts are shown", "показаны только первые \(maxAccounts) \(ruPlural(maxAccounts, "аккаунт", "аккаунта", "аккаунтов"))"))
        entries = Array(entries.prefix(maxAccounts))
    }
    let claudeCount = entries.filter { $0.kind == .claude }.count
    let codexCount = entries.filter { $0.kind == .codex }.count
    var claudeIndex = 0
    var codexIndex = 0
    let accounts = entries.map { entry -> AccountConfig in
        let fallback: String
        if entry.kind == .claude {
            claudeIndex += 1
            fallback = claudeCount == 1 ? "Claude" : "Claude \(claudeIndex)"
        } else {
            codexIndex += 1
            fallback = codexCount == 1 ? "Codex" : "Codex \(codexIndex)"
        }
        return AccountConfig(id: entry.id, kind: entry.kind, name: entry.name ?? fallback, directory: entry.directory)
    }
    var cli: [String: String] = [:]
    if let overrides = object["cli"] as? [String: Any] {
        for name in ["claude", "codex"] {
            guard let raw = overrides[name] else { continue }
            if let text = raw as? String, let path = expandedPath(text, home: home), isExecutable(path) {
                cli[name] = path
            } else {
                problems.append(L("cli.\(name) is not an executable file", "cli.\(name) не исполняемый файл"))
            }
        }
    }
    return ParsedAccountsFile(accounts: accounts, cli: cli, problems: problems, places: places, repeats: repeats)
}

/// Comparable Codex home: the folder, with the default (no "home") meaning ~/.codex.
func codexHomeKey(_ directory: String?, home: URL) -> String {
    URL(fileURLWithPath: directory ?? home.appendingPathComponent(".codex").path).standardizedFileURL.path
}

private func warningText(_ problems: [String]) -> String? {
    guard !problems.isEmpty else { return nil }
    let shown = problems.prefix(2).joined(separator: "; ")
    let more = problems.count - 2
    return "accounts.json: " + shown + (more > 0 ? L("; and \(more) more", "; и ещё \(more)") : "")
}

/// The file when it parses into at least one account, else auto-detection: a Codex account
/// when the codex CLI is found and the default Claude login when the claude CLI is found.
/// `findCLI(name, override)` locates a CLI; it is only asked during auto-detection.
func resolveAccounts(fileData: Data?, home: URL, isExecutable: (String) -> Bool,
                     findCLI: (String, String?) -> String?) -> AccountsConfiguration {
    var problems: [String] = []
    var cli: [String: String] = [:]
    if let fileData {
        if let parsed = parseAccountsFile(fileData, home: home, isExecutable: isExecutable) {
            if !parsed.accounts.isEmpty {
                return AccountsConfiguration(accounts: parsed.accounts, cli: parsed.cli,
                                             warning: warningText(parsed.problems), fromFile: true)
            }
            problems = parsed.problems + [L("no usable accounts, detecting the installed CLIs",
                                            "нет подходящих аккаунтов, ищу установленные CLI")]
            cli = parsed.cli
        } else {
            problems = [L("not valid JSON with an \"accounts\" list, detecting the installed CLIs",
                          "не JSON со списком \"accounts\", ищу установленные CLI")]
        }
    }
    var accounts: [AccountConfig] = []
    if findCLI("codex", cli["codex"]) != nil {
        accounts.append(AccountConfig(id: "codex", kind: .codex, name: "Codex", directory: nil))
    }
    if findCLI("claude", cli["claude"]) != nil {
        accounts.append(AccountConfig(id: "claude-1", kind: .claude, name: "Claude", directory: nil))
    }
    return AccountsConfiguration(accounts: accounts, cli: cli, warning: warningText(problems), fromFile: false)
}

/// Reads accounts.json (if any) and applies its CLI overrides to the locator.
/// May ask the login shell for a CLI path, so it runs off the main thread.
func loadAccountsConfiguration(from url: URL = accountsURL, home: URL = realHome) -> AccountsConfiguration {
    let data = try? Data(contentsOf: url)
    let configuration = resolveAccounts(fileData: data, home: home,
                                        isExecutable: FileManager.default.isExecutableFile(atPath:)) { name, override in
        CLILocator.shared.locate(name, override: override)
    }
    CLILocator.shared.setOverrides(configuration.cli)
    return configuration
}

// MARK: - Writing accounts.json (onboarding)

/// One account as the onboarding window edits it.
struct AccountDraft: Identifiable, Equatable, Sendable {
    var id: String
    var kind: AccountKind
    var name: String
    /// Claude: CLAUDE_CONFIG_DIR (nil = default login). Codex: CODEX_HOME (nil = default).
    var directory: String?

    init(id: String, kind: AccountKind, name: String, directory: String?) {
        self.id = id
        self.kind = kind
        self.name = name
        self.directory = directory
    }

    init(_ config: AccountConfig) {
        self.init(id: config.id, kind: config.kind, name: config.name, directory: config.directory)
    }

    /// The name as it is written to accounts.json.
    var savedName: String { String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32)) }

    /// Same login as a resolved account: kind and folder match (the name may differ).
    func sameLogin(as config: AccountConfig) -> Bool {
        config.id == id && config.kind == kind && config.directory == directory
    }
}

/// The list the onboarding window loaded or last saved: a save writes only what was changed since.
struct AccountsBase {
    var accounts: [AccountDraft] = []
    /// false: the accounts were auto-detected, accounts.json does not list them.
    var fromFile = false
}

/// "~/x" for paths inside `home`, the path itself otherwise.
func displayPath(_ path: String, home: URL) -> String {
    let base = home.path.hasSuffix("/") ? String(home.path.dropLast()) : home.path
    if path == base { return "~" }
    if path.hasPrefix(base + "/") { return "~" + path.dropFirst(base.count) }
    return path
}

/// Lowercase ASCII slug for folder names: Latin transliteration, [a-z0-9] runs joined by "-",
/// at most 24 characters. Empty when nothing usable is left.
func accountSlug(_ name: String) -> String {
    let latin = name.applyingTransform(.toLatin, reverse: false)?
        .applyingTransform(.stripDiacritics, reverse: false) ?? name
    var slug = ""
    var pendingDash = false
    for scalar in latin.lowercased().unicodeScalars {
        if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
            if pendingDash && !slug.isEmpty { slug += "-" }
            pendingDash = false
            slug.unicodeScalars.append(scalar)
        } else {
            pendingDash = true
        }
    }
    while slug.count > 24 { slug = String(slug.prefix(24)) }
    while slug.hasSuffix("-") { slug.removeLast() }
    return slug
}

/// Smallest free "claude-N", N >= 1.
func nextClaudeID(existing: [String]) -> String {
    var number = 1
    while existing.contains("claude-\(number)") { number += 1 }
    return "claude-\(number)"
}

/// "codex" for the first Codex account, then the smallest free "codex-N", N >= 2.
func nextCodexID(existing: [String]) -> String {
    if !existing.contains("codex") { return "codex" }
    var number = 2
    while existing.contains("codex-\(number)") { number += 1 }
    return "codex-\(number)"
}

func nextAccountID(kind: AccountKind, existing: [String]) -> String {
    kind == .claude ? nextClaudeID(existing: existing) : nextCodexID(existing: existing)
}

/// Hidden folder prefix of a login folder: ".claude" or ".codex".
func loginFolderPrefix(_ kind: AccountKind) -> String { kind == .claude ? ".claude" : ".codex" }

/// "~/.claude-<slug>" for a new Claude login; "-2", "-3"... when the folder is already in use
/// (by another account or on disk, as `exists` says).
func suggestedClaudeFolder(name: String, home: URL, taken: [String], exists: (String) -> Bool) -> String {
    suggestedLoginFolder(kind: .claude, name: name, home: home, taken: taken, exists: exists)
}

/// "~/.claude-<slug>" or "~/.codex-<slug>" for a new login, unique like suggestedClaudeFolder.
func suggestedLoginFolder(kind: AccountKind, name: String, home: URL, taken: [String], exists: (String) -> Bool) -> String {
    let slug = accountSlug(name)
    let base = loginFolderPrefix(kind) + "-" + (slug.isEmpty ? "account" : slug)
    var candidate = base
    var number = 2
    func path(_ folder: String) -> String { home.appendingPathComponent(folder).path }
    while taken.contains(path(candidate)) || exists(path(candidate)) {
        candidate = "\(base)-\(number)"
        number += 1
    }
    return "~/" + candidate
}

/// Label for a found login folder: ".claude-work" -> "Claude Work", ".claude2" -> "Claude 2".
func suggestedName(forClaudeFolder path: String) -> String { suggestedName(forFolder: path, kind: .claude) }

/// ".codex-work" -> "Codex Work"; the Claude rule for ".claude..." folders.
func suggestedName(forFolder path: String, kind: AccountKind) -> String {
    let folder = (path as NSString).lastPathComponent
    let prefix = loginFolderPrefix(kind)
    var rest = folder.hasPrefix(prefix) ? String(folder.dropFirst(prefix.count)) : folder
    rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
    let words = rest.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." || $0 == " " })
        .map { $0.prefix(1).uppercased() + $0.dropFirst() }
    return String(([kind == .claude ? "Claude" : "Codex"] + words).joined(separator: " ").prefix(32))
}

/// Extra Claude logins in `home`: folders whose name starts with ".claude" (not ".claude"
/// itself) that contain a ".claude.json" file. Only directory names and the file's existence
/// are checked; nothing is read. Sorted by name, at most `limit`.
func discoverClaudeLogins(home: URL, limit: Int = 8, fileManager: FileManager = .default) -> [String] {
    discoverLogins(kind: .claude, home: home, limit: limit, fileManager: fileManager)
}

/// Extra Codex logins: folders named ".codex..." (not ".codex") that contain an "auth.json".
/// Only its existence is checked; the file is never opened.
func discoverCodexLogins(home: URL, limit: Int = 8, fileManager: FileManager = .default) -> [String] {
    discoverLogins(kind: .codex, home: home, limit: limit, fileManager: fileManager)
}

func discoverLogins(kind: AccountKind, home: URL, limit: Int = 8, fileManager: FileManager = .default) -> [String] {
    guard let names = try? fileManager.contentsOfDirectory(atPath: home.path) else { return [] }
    let prefix = loginFolderPrefix(kind)
    let marker = kind == .claude ? ".claude.json" : "auth.json"
    var found: [String] = []
    for name in names.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending })
    where name.hasPrefix(prefix) && name != prefix {
        let path = home.appendingPathComponent(name).path
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
              fileManager.fileExists(atPath: path + "/" + marker) else { continue }
        found.append(path)
        if found.count >= limit { break }
    }
    return found
}

enum AccountsFileError: Error { case unreadable }

/// accounts.json as it is now; nil when there is none. Throws when it exists but cannot be read.
private func readAccountsFile(_ url: URL) throws -> Data? {
    do { return try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return nil } catch { throw AccountsFileError.unreadable }
}

/// accounts.json after a save in the onboarding window: `existing` with only what the user changed, from `base` to
/// `drafts`, applied to it. Everything else stays: entries the window does not show, unknown keys inside an entry, the
/// "cli" block, other top-level keys. Folders inside `home` are written as "~/...".
/// `accounts`: the window's accounts as the app reads them from `data`.
func mergedAccountsFile(drafts: [AccountDraft], base: AccountsBase, existing: Data?, home: URL) throws -> (data: Data, accounts: [AccountDraft]) {
    func parsed(_ data: Data) -> ParsedAccountsFile? { parseAccountsFile(data, home: home, isExecutable: { _ in true }) }
    func loginFolder(_ kind: AccountKind, _ directory: String?) -> String? {
        kind == .codex ? codexHomeKey(directory, home: home) : directory.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }
    var object = existing.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    let file = existing.flatMap(parsed)
    /// Accounts of the window that came from the file; none when it has no list (any more), so all are written.
    let listed = base.fromFile && file != nil ? base.accounts.map(\.id) : []
    // The file's list; `id` marks the entries of the window's accounts.
    var rows: [(id: String?, repeats: String?, entry: Any)] = (object["accounts"] as? [Any] ?? []).enumerated().map { (nil, file?.repeats[$0], $1) }
    for id in listed { if let place = file?.places[id] { rows[place].id = id } }
    var ids = Array((file?.places ?? [:]).keys) + drafts.map(\.id)
    var accounts: [AccountDraft] = []
    var added: [(id: String?, repeats: String?, entry: Any)] = []
    for var draft in drafts {
        let old = base.accounts.first { $0.id == draft.id }
        let renamed = old.map { $0.savedName != draft.savedName } ?? false
        let relocated = old.map { $0.kind != draft.kind || $0.directory != draft.directory } ?? false
        let isListed = listed.contains(draft.id)
        var place = isListed ? file?.places[draft.id] : nil
        // The file may have this login under another id: added by hand meanwhile, or not readable before.
        if place == nil, let same = file?.accounts.first(where: { account in
            account.kind == draft.kind && loginFolder(account.kind, account.directory) == loginFolder(draft.kind, draft.directory)
                && !listed.contains(account.id) && !accounts.contains { $0.id == account.id }
        }) {
            draft.id = same.id
            place = file?.places[same.id]
        }
        // Deleted from the file by hand: it only comes back when it was changed here.
        if place == nil, isListed, !renamed, !relocated { continue }
        if place == nil, !isListed, file?.places[draft.id] != nil {
            draft.id = nextAccountID(kind: draft.kind, existing: ids)
            ids.append(draft.id)
        }
        var entry = place.flatMap { rows[$0].entry as? [String: Any] } ?? ["id": draft.id]
        if place == nil || renamed { entry["name"] = draft.savedName.isEmpty ? nil : draft.savedName }
        if place == nil || relocated {
            entry["type"] = draft.kind.rawValue
            entry[draft.kind == .claude ? "configDir" : "home"] = draft.directory.map { displayPath($0, home: home) }
        }
        if let place { rows[place].id = draft.id; rows[place].entry = entry } else { added.append((draft.id, nil, entry)) }
        accounts.append(draft)
    }
    // New accounts go right behind the window's others, before the entries past the first `maxAccounts`.
    rows.insert(contentsOf: added, at: (rows.lastIndex { $0.id != nil } ?? rows.count - 1) + 1)
    rows.removeAll { row in row.id != nil && !accounts.contains { $0.id == row.id } }
    let kept = base.accounts.map(\.id).filter { id in drafts.contains { $0.id == id } }
    if drafts.map(\.id) != kept + drafts.map(\.id).filter({ !kept.contains($0) }) {
        // A card was moved: the accounts take the window's order, within the places they have.
        let ordered = accounts.compactMap { account in rows.first { $0.id == account.id } }
        for (place, row) in zip(rows.indices.filter { rows[$0].id != nil }, ordered) { rows[place] = row }
        // An entry dropped as a repeat stays behind the account it repeats: in front of it, it would take over.
        for account in accounts {
            while let place = rows.firstIndex(where: { $0.id == account.id }),
                  let early = rows[..<place].lastIndex(where: { $0.id == nil && $0.repeats == account.id }) {
                rows.insert(rows.remove(at: early), at: place)
            }
        }
    }
    object["accounts"] = rows.map(\.entry)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    // An entry without a name goes by one that depends on its neighbours; a name being typed or cleared stays as it is.
    let read = parsed(data)?.accounts ?? []
    return (data, rows.compactMap { row in accounts.first { $0.id == row.id } }.map { draft in
        guard var account = read.first(where: { $0.id == draft.id }).map(AccountDraft.init) else { return draft }
        if draft.savedName.isEmpty || draft.savedName == account.name { account.name = draft.name }
        return account
    })
}

/// accounts.json content with `drafts` added to `existing`.
func accountsFileData(drafts: [AccountDraft], existing: Data?, home: URL) throws -> Data {
    try mergedAccountsFile(drafts: drafts, base: AccountsBase(), existing: existing, home: home).data
}

/// Writes what the user changed in the onboarding window since `base` into accounts.json as it is now, and returns the
/// new base. A file that needs no change is not touched. Atomic write with mode 0600; the folder is created with 0700.
/// A file without a list of accounts is kept next to it as accounts.json.bak before it is replaced.
@discardableResult
func writeAccountsFile(drafts: [AccountDraft], base: AccountsBase = AccountsBase(), to url: URL = accountsURL,
                       home: URL = realHome) throws -> AccountsBase {
    let manager = FileManager.default
    let existing = try readAccountsFile(url)
    if existing != nil, drafts == base.accounts { return base }
    let (data, accounts) = try mergedAccountsFile(drafts: drafts, base: base, existing: existing, home: home)
    let saved = AccountsBase(accounts: accounts, fromFile: true)
    let unchanged = try data == accountsFileData(drafts: [], existing: existing, home: home)
    if unchanged || accounts.isEmpty { return saved }
    try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
    let object = existing.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    if let existing, !existing.isEmpty, object.map({ $0["accounts"] != nil && !($0["accounts"] is [Any]) }) ?? true {
        let backup = url.appendingPathExtension("bak")
        try existing.write(to: backup, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
    }
    try data.write(to: url, options: .atomic)
    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return saved
}

// MARK: - Terminal scripts (onboarding)

/// POSIX single-quoted word: 'it'\''s'.
func shellQuote(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// What a Terminal session started from the onboarding is for.
enum TerminalTask: Equatable, Sendable {
    /// Claude in the probe folder: confirm the trust prompt.
    case claudeTrust
    /// Claude in the probe folder: finish the first-run setup (theme choice and the rest).
    case claudeSetup
    /// `claude auth login --claudeai` for the profile (browser sign-in to the subscription).
    case claudeLogin
    /// `codex login`.
    case codexLogin
}

/// The instruction lines a script prints before it starts the CLI.
func terminalInstructions(_ task: TerminalTask) -> [String] {
    switch task {
    case .claudeTrust:
        return [L("AI Limits: Claude Code will ask whether you trust this folder. Use the arrow keys to pick \"Yes, I trust this folder\", then press Enter.",
                  "AI Limits: Claude Code спросит, доверяете ли вы этой папке. Стрелками выберите «Yes, I trust this folder» и нажмите Enter."),
                L("Then type /exit and close this window. AI Limits never types here.",
                  "Потом введите /exit и закройте это окно. AI Limits сам здесь ничего не вводит.")]
    case .claudeSetup:
        return [L("AI Limits: Claude Code will show its first-run setup. Use the arrow keys to pick a theme, press Enter and finish the remaining screens. If it asks whether you trust this folder, pick \"Yes, I trust this folder\".",
                  "AI Limits: Claude Code покажет первичную настройку. Стрелками выберите тему, нажмите Enter и пройдите остальные экраны. Если спросит, доверяете ли вы этой папке, выберите «Yes, I trust this folder»."),
                L("Then type /exit and close this window. AI Limits re-checks by itself and never types here.",
                  "Потом введите /exit и закройте это окно. AI Limits перепроверит сам и здесь ничего не вводит.")]
    case .claudeLogin:
        return [L("AI Limits: a browser page opens. Sign in to the Claude subscription of this account; an expired login can still show its email in Claude Code, so this sign-in is needed anyway.",
                  "AI Limits: откроется страница в браузере. Войдите в подписку Claude этого аккаунта; истёкший вход может всё ещё показывать почту в Claude Code, поэтому войти всё равно нужно."),
                L("When it says you are signed in, close this window. AI Limits re-checks by itself.",
                  "Когда вход завершится, закройте это окно. AI Limits перепроверит сам.")]
    case .codexLogin:
        return [L("AI Limits: sign in with your ChatGPT account in the browser page that opens.",
                  "AI Limits: войдите в аккаунт ChatGPT на открывшейся странице браузера."),
                L("When it says you are signed in, close this window.",
                  "Когда вход завершится, закройте это окно.")]
    }
}

/// Fixed-content zsh script for a .command file. Every path is single-quoted; nothing is piped
/// into the CLI, which takes over the terminal through exec. For Claude the environment
/// matches the app's own check: CLAUDE*/ANTHROPIC* variables are removed and CLAUDE_CONFIG_DIR
/// is set only for an extra login. For Codex, CODEX_HOME is the account's folder, or for the
/// default login exactly what the app's own check inherits (unset in the usual case), so a
/// CODEX_HOME exported in the user's shell profile cannot redirect the login to another folder.
func terminalScript(task: TerminalTask, cli: String, directory: String?, probeFolder: String, home: URL,
                    defaultCodexHome: String? = inheritedCodexHome()) -> String {
    var lines = ["#!/bin/zsh", "# Written by AI Limits. It starts your own CLI; AI Limits never types into it."]
    let cliFolder = (cli as NSString).deletingLastPathComponent
    lines.append("export PATH=\(shellQuote(cliFolder)):\"$PATH\"")
    switch task {
    case .claudeTrust, .claudeSetup, .claudeLogin:
        lines.append("cd \(shellQuote(probeFolder)) || exit 1")
        lines.append("unset -m 'CLAUDE*' 'ANTHROPIC*'")
        if let directory { lines.append("export CLAUDE_CONFIG_DIR=\(shellQuote(directory))") }
    case .codexLogin:
        lines.append("cd \(shellQuote(home.path)) || exit 1")
        if let codexHome = directory ?? defaultCodexHome {
            lines.append("export CODEX_HOME=\(shellQuote(codexHome))")
        } else {
            lines.append("unset CODEX_HOME")
        }
    }
    lines.append("printf '%s\\n' " + terminalInstructions(task).map(shellQuote).joined(separator: " ") + " ''")
    let arguments: String
    switch task {
    case .claudeTrust, .claudeSetup: arguments = ""
    case .claudeLogin: arguments = " auth login --claudeai"
    case .codexLogin: arguments = " login"
    }
    lines.append("exec \(shellQuote(cli))" + arguments)
    return lines.joined(separator: "\n") + "\n"
}

/// A path as a shell word: ~/'rest' inside `home` (the tilde stays outside the quotes so the
/// shell expands it), the whole path single-quoted otherwise.
func shellPath(_ path: String, home: URL) -> String {
    let shown = displayPath(path, home: home)
    if shown == "~" { return "~" }
    if shown.hasPrefix("~/") { return "~/" + shellQuote(String(shown.dropFirst(2))) }
    return shellQuote(path)
}

/// The same session as one line for another terminal app; the CLI is called by name. The folder
/// variable is a prefix assignment (zsh expands "~" there, not in an argument to env), and the
/// default logins drop CLAUDE_CONFIG_DIR / CODEX_HOME inherited from the user's shell.
func terminalCommand(task: TerminalTask, directory: String?, probeFolder: String, home: URL,
                     defaultCodexHome: String? = inheritedCodexHome()) -> String {
    switch task {
    case .claudeTrust, .claudeSetup, .claudeLogin:
        // An exported API key would make claude sign in with it instead of the subscription.
        let clean = "env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN"
        let command = directory.map { "CLAUDE_CONFIG_DIR=\(shellPath($0, home: home)) \(clean) claude" }
            ?? "\(clean) -u CLAUDE_CONFIG_DIR claude"
        return "cd \(shellPath(probeFolder, home: home)) && " + command + (task == .claudeLogin ? " auth login --claudeai" : "")
    case .codexLogin:
        if let codexHome = directory ?? defaultCodexHome { return "CODEX_HOME=\(shellPath(codexHome, home: home)) codex login" }
        return "env -u CODEX_HOME codex login"
    }
}

/// CODEX_HOME as the app's own check of the default Codex login sees it (normally unset).
func inheritedCodexHome(environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = realHome) -> String? {
    environment["CODEX_HOME"].flatMap { expandedPath($0, home: home) }
}

var onboardingScriptsFolder: URL { appDataFolder.appendingPathComponent("Onboarding") }

/// Writes `<name>.command` (mode 0700) into the Onboarding folder (0700) and returns its URL.
func writeTerminalScript(_ content: String, name: String, folder: URL = onboardingScriptsFolder) throws -> URL {
    let manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    let url = folder.appendingPathComponent(name + ".command")
    try Data(content.utf8).write(to: url, options: .atomic)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
}

// MARK: - CLI lookup

/// Usual install locations, in order. A GUI app gets a minimal PATH from launchd.
func cliSearchDirectories(home: URL) -> [String] {
    [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
     home.appendingPathComponent(".npm-global/bin").path, home.appendingPathComponent(".bun/bin").path,
     home.appendingPathComponent(".volta/bin").path, home.appendingPathComponent(".claude/local").path]
}

/// accounts.json override -> usual directories -> the user's login shell. A found path is
/// remembered for the session; "not found" only for `missTTL`, so a CLI installed later appears.
final class CLILocator: @unchecked Sendable {
    static let shared = CLILocator()
    private let lock = NSLock()
    /// Serializes login-shell lookups so one name never starts two shells.
    private let shellLock = NSLock()
    private var overrides: [String: String] = [:]
    private var shellAnswers: [String: String] = [:]
    /// `searches`: how many more of them may read .zshrc.
    private var shellMisses: [String: (at: Date, searches: Int)] = [:]
    /// How long a login-shell "not found" is trusted; matches the 5-minute re-detection.
    let missTTL: TimeInterval
    /// Login-shell lookup; replaceable for the self-test.
    private let shellLookup: (String, _ interactive: Bool) -> (path: String?, isFinal: Bool)

    init(missTTL: TimeInterval = 300,
         shellLookup: @escaping (String, _ interactive: Bool) -> (path: String?, isFinal: Bool) = { loginShellLookup($0, interactive: $1) }) {
        self.missTTL = missTTL
        self.shellLookup = shellLookup
    }

    func setOverrides(_ value: [String: String]) { lock.lock(); overrides = value; lock.unlock() }

    /// Forgets login-shell "not found" answers, so a CLI the user just installed is looked up again.
    func forgetMisses() { lock.lock(); shellMisses = [:]; lock.unlock() }

    func locate(_ name: String) -> String? {
        lock.lock(); let override = overrides[name]; lock.unlock()
        return locate(name, override: override)
    }

    func locate(_ name: String, override: String?) -> String? {
        let manager = FileManager.default
        if let override, manager.isExecutableFile(atPath: override) { return override }
        if let found = cliSearchDirectories(home: realHome).map({ "\($0)/\(name)" })
            .first(where: { manager.isExecutableFile(atPath: $0) }) { return found }
        return shellLocate(name)
    }

    /// The login shell's answer, cached: hits for the session, misses for `missTTL`.
    func shellLocate(_ name: String, now: Date = Date()) -> String? {
        shellLock.lock()
        defer { shellLock.unlock() }
        lock.lock()
        let hit = shellAnswers[name]
        let miss = shellMisses[name]
        lock.unlock()
        if let hit { return hit }
        if let miss, now.timeIntervalSince(miss.at) < missTTL { return nil }
        // .zshrc can be slow and start all sorts of things: it is read by the first search and by one the user
        // asks for, not by the repeats. Only when it ran out of time (a Mac still busy starting up), twice more.
        let searches = miss?.searches ?? 3
        let (path, isFinal) = shellLookup(name, searches > 0)
        lock.lock()
        if let path { shellAnswers[name] = path }
        shellMisses[name] = path == nil ? (now, isFinal ? 0 : max(0, searches - 1)) : nil
        lock.unlock()
        return path
    }
}

/// `which <name>` in the user's login shell (`$SHELL -lc`), then, when `interactive`, in one that is also
/// interactive (`-lic`): only then does zsh read .zshrc, where nvm puts itself. Only an absolute path to an
/// existing executable of that name is accepted; whatever else a profile prints is ignored. `isFinal` is false
/// when the last shell ran out of time, so that another search may still find the CLI.
func loginShellLookup(_ name: String, interactive: Bool, timeout: TimeInterval = 4,
                      environment: [String: String] = ProcessInfo.processInfo.environment) -> (path: String?, isFinal: Bool) {
    guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return (nil, true) }
    var isFinal = true
    for flags in interactive ? ["-lc", "-lic"] : ["-lc"] {
        // `which` is a program of its own, so an alias or a function called "claude" does not hide the file.
        let output = loginShellOutput(flags, "echo; /usr/bin/which \(name)", timeout: timeout, environment: environment)
        isFinal = output.isFinal
        let lines = output.text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if let path = lines.last(where: { $0.hasPrefix("/") && $0.hasSuffix("/" + name) && FileManager.default.isExecutableFile(atPath: $0) }) {
            return (path, true)
        }
    }
    return (nil, isFinal)
}

/// What `$SHELL <flags> <command>` prints within `timeout` seconds; `isFinal` is false when that was not all. The
/// shell gets a session of its own: an interactive one would otherwise stop and wait for the terminal that the app
/// was started from.
private func loginShellOutput(_ flags: String, _ command: String, timeout: TimeInterval,
                              environment: [String: String]) -> (text: String, isFinal: Bool) {
    let accountShell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } }
    guard let shell = [environment["SHELL"], accountShell, "/bin/zsh"].compactMap({ $0 })
        .first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }) else { return ("", false) }
    var environment = environment
    // With these, zsh would restore and rewrite the saved session of the Terminal tab they belong to.
    for key in ["TERM_PROGRAM", "TERM_SESSION_ID"] { environment[key] = nil }
    // Oh My Zsh: no update and no tmux for a shell that nobody sees.
    environment["DISABLE_AUTO_UPDATE"] = "true"
    environment["ZSH_TMUX_AUTOSTARTED"] = "true"

    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { return ("", false) }
    defer { close(ends[0]) }
    for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addchdir_np(&actions, realHome.path)
    let child = spawnInOwnSession(shell, [flags, command], environment: environment, actions: &actions)
    close(ends[1])
    guard let child else { return ("", false) }
    ChildProcesses.shared.add(child, group: true, signal: SIGHUP)  // An interactive shell ignores SIGTERM.
    defer { ChildProcesses.shared.remove(child) }

    let deadline = Date().addingTimeInterval(timeout)
    var collected = Data()
    var status: Int32 = 0
    var ended = false
    var exited = false
    // A background job started by a profile may keep the pipe open: stop soon after the shell exits. Such jobs
    // are left alone unless time runs out, so the end of the output is not yet the end of the wait. A megabyte is
    // no greeting any more: something in the profile prints without end.
    while !exited, collected.count < 1 << 20, Date() < deadline {
        if !ended, let chunk = readChunk(ends[0], until: min(deadline, Date().addingTimeInterval(0.2))) {
            if chunk.isEmpty { ended = true } else { collected.append(chunk) }
        } else {
            exited = waitpid(child, &status, WNOHANG) == child
            if ended, !exited { usleep(20_000) }
        }
    }
    let isFinal = ended || exited
    if !exited {
        // An interactive shell ignores SIGTERM, but whatever holds it up does not.
        kill(-child, SIGTERM)
        let grace = Date().addingTimeInterval(1)
        while !exited, Date() < grace {
            exited = waitpid(child, &status, WNOHANG) == child
            if !exited { usleep(20_000) }
        }
        if !exited {
            kill(-child, SIGKILL)
            _ = waitpid(child, &status, 0)
        }
    }
    return (String(decoding: collected, as: UTF8.self), isFinal)
}

// MARK: - Proxy settings of the shell

/// Proxy variables and extra certificates, in both spellings that Claude Code and Codex know.
let shellNetworkNames = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "NODE_EXTRA_CA_CERTS",
                         "http_proxy", "https_proxy", "all_proxy", "no_proxy"]

/// Those variables as the user's shell has them. Finder starts the app without anything a profile sets, so a CLI
/// that gets through a proxy in Terminal would fail here. Only for the CLIs' environment and only in memory:
/// a proxy address can hold a password.
final class ShellNetworkSettings: @unchecked Sendable {
    static let shared = ShellNetworkSettings()
    private let lock = NSLock()
    private let ask: () -> (settings: [String: String]?, isFinal: Bool)
    private var settings: [String: String] = [:]
    private var askedAt = Date.distantPast
    private var questions = 3

    init(ask: @escaping () -> (settings: [String: String]?, isFinal: Bool) = { loginShellNetworkSettings() }) { self.ask = ask }

    /// Asks on first use and keeps the answer until the app quits. A shell that ran out of time (a Mac still busy
    /// starting up) is asked again after five minutes, three times in all; what .zprofile gave is used meanwhile.
    func current(now: Date = Date()) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if questions > 0, now.timeIntervalSince(askedAt) >= 300 {
            askedAt = now
            let answer = ask()
            questions = answer.isFinal ? 0 : questions - 1
            settings = answer.settings ?? settings
        }
        return settings
    }
}

/// nil when the shell gives no answer; `isFinal` is false when it may give another one next time. awk picks the
/// variables by name in the shell, so nothing else from its environment, where people keep keys and tokens, ever
/// reaches the app.
func loginShellNetworkSettings(timeout: TimeInterval = 4,
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> (settings: [String: String]?, isFinal: Bool) {
    let (begin, end) = ("ai-limits-begin", "ai-limits-end")
    // A zero byte between the items: a value may have several lines.
    let command = """
    /usr/bin/awk 'BEGIN { printf "%c\(begin)%c", 0, 0; count = split("\(shellNetworkNames.joined(separator: " "))", names, " "); \
    for (i = 1; i <= count; i++) if (names[i] in ENVIRON) printf "%s=%s%c", names[i], ENVIRON[names[i]], 0; printf "\(end)%c", 0 }'
    """
    // Interactive first, for .zshrc. If that hangs or turns into another program, .zprofile can still be read.
    var isFinal = true
    for flags in ["-lic", "-lc"] {
        let output = loginShellOutput(flags, command, timeout: timeout, environment: environment)
        let items = output.text.split(separator: "\0").map(String.init)
        guard let first = items.lastIndex(of: begin), let last = items.lastIndex(of: end), first < last else {
            isFinal = isFinal && output.isFinal
            continue
        }
        var result: [String: String] = [:]
        for item in items[(first + 1)..<last] {
            let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, shellNetworkNames.contains(parts[0]) { result[parts[0]] = parts[1] }
        }
        return (result, isFinal)
    }
    return (nil, false)
}

// MARK: - Log roots

extension UsageSources {
    /// Claude: <configDir or ~/.claude>/projects per Claude account, deduplicated.
    /// Codex: <home or $CODEX_HOME or ~/.codex>/sessions per Codex account, deduplicated.
    init(configuration: AccountsConfiguration, home: URL = realHome,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        var claude: [URL] = []
        for account in configuration.claudeAccounts {
            let root = URL(fileURLWithPath: account.directory ?? home.appendingPathComponent(".claude").path)
                .appendingPathComponent("projects").standardizedFileURL
            if !claude.contains(where: { $0.path == root.path }) { claude.append(root) }
        }
        var codex: [URL] = []
        for account in configuration.codexAccounts {
            let base = account.directory ?? environment["CODEX_HOME"].flatMap { expandedPath($0, home: home) }
                ?? home.appendingPathComponent(".codex").path
            let root = URL(fileURLWithPath: base).appendingPathComponent("sessions").standardizedFileURL
            if !codex.contains(where: { $0.path == root.path }) { codex.append(root) }
        }
        self.init(claudeRoots: claude, codexRoots: codex)
    }
}

// MARK: - CLI report

/// `AILimits --accounts`: the resolved list and any warning. Locates the CLIs, never runs them
/// (only the login shell may be asked for a path). A Claude login's email from its profile
/// state file is printed masked; Codex emails need a live check and are not shown here.
func runAccountsReport() {
    let configuration = loadAccountsConfiguration()
    let exists = FileManager.default.fileExists(atPath: accountsURL.path)
    let source = configuration.fromFile ? "accounts.json" : "auto-detected"
    print("AI Limits accounts (\(source)); file: \(accountsURL.path)\(exists ? "" : " (not present)")")
    if configuration.accounts.isEmpty {
        print("no accounts: install Claude Code or the Codex CLI and log in, or list accounts in accounts.json")
    }
    for account in configuration.accounts {
        let key = account.kind == .claude ? "configDir" : "home"
        var directory = account.directory ?? "default"
        if let path = account.directory, !FileManager.default.fileExists(atPath: path) { directory += " (missing)" }
        let cli = CLILocator.shared.locate(account.kind.rawValue) ?? "not found"
        var login = ""
        if account.kind == .claude {
            let profile = claudeProfile(account)
            login = " email=" + (profile?.email.map(maskedEmail) ?? "unknown")
            if let plan = profile?.plan { login += " plan=\"\(plan)\"" }
        }
        print("\(account.id): type=\(account.kind.rawValue) name=\"\(account.name)\" \(key)=\(directory) cli=\(cli)\(login)")
    }
    print("warning: \(configuration.warning ?? "none")")
}
