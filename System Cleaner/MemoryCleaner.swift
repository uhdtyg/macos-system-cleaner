// The memory engine. No window code in here, so it can be tested with pretend apps.
// Memory comes back only when a program lets go of it, so this restarts or closes the apps the user picks.
import AppKit
import Foundation

// MARK: - What is using the memory

/// How the Mac is really doing, by macOS's own memory pressure reading. A high percentage alone is normal.
enum Verdict: String {
    case fine = "coping fine", tight = "getting tight", struggling = "struggling"
    init(level: Int32) { self = level >= 4 ? .struggling : level >= 2 ? .tight : .fine }

    static func read() -> Verdict {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .fine }
        return Verdict(level: level)
    }
}

/// One running program.
struct Program {
    let pid: pid_t, owner: pid_t
    let bytes: UInt64        // as in Activity Monitor
    let squeezed: UInt64     // the part of it that macOS has compressed
    let name: String, path: String
    var mine = true          // runs under the user's own account, so it may be stopped
    var command = ""         // the full command, which says what a general tool like Python is running
}

struct OpenApp { let pid: pid_t, name: String, icon: NSImage?, bundleID: String, url: URL?; var opensWebPages = false }

/// What the Override button does for a locked program. Nothing is ever stopped by force.
enum Override: Equatable {
    case stop          // ask the program to stop
    case logOut        // macOS's own log out, which lets apps save first
    case restartMac    // macOS's own restart, for programs only macOS may stop
    case quitSophos    // the Sophos Home app only: its protection runs under an account no app here may stop

    /// Apple's codes for the versions that show macOS's own question first. 'rlgo' would log out without asking.
    var eventCode: String? { self == .logOut ? "logo" : self == .restartMac ? "rrst" : nil }
}

enum AppChoice: String, CaseIterable { case keep = "Keep", restart = "Restart", close = "Close" }

struct MemoryRow: Identifiable {
    let id: pid_t
    let name: String
    let icon: NSImage?
    let bundleID: String
    let url: URL?
    let bytes: UInt64        // as in Activity Monitor
    let real: UInt64         // what it takes up in memory right now, so about what comes back
    let locked: String?      // why it must stay on
    let note: String?
    let choices: [AppChoice]
    var programs: [Program] = []     // for a locked row: everything in it
    var override: Override?
    var system = false               // every program in it is part of macOS
    var losesTabs = false            // a browser whose tabs cannot be brought back
    var hasTabs: Bool { MemoryRules.tabBrowsers.contains(bundleID) }
}

/// Where all the memory goes, by the room it takes up right now. The parts add up to the whole.
struct MemoryParts: Equatable {
    var apps: UInt64 = 0, other: UInt64 = 0, sophos: UInt64 = 0, system: UInt64 = 0
    var core: UInt64 = 0      // in use, but by no program: the core of macOS, its drivers and graphics
    var saved: UInt64 = 0, free: UInt64 = 0
}

enum MemoryRules {
    static let finder = "com.apple.finder"
    /// Browsers whose tabs can be read, and so be brought back.
    static let tabBrowsers: Set<String> = ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi"]
    /// Browsers whose tabs could be lost, so Restart is not offered.
    static let otherBrowsers: Set<String> = ["com.apple.Safari", "org.mozilla.firefox", "company.thebrowser.Browser", "com.operasoftware.Opera"]
    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2"]
    /// Idle macOS helpers for suggestions, search, photos and widgets. macOS stops these by itself when memory is short,
    /// and starts them again when they are needed. Nothing that handles messages, sign-in, sound, sync or speech is in here.
    static let helpers: Set<String> = ["corespotlightd", "spotlightknowledged", "spotlightknowledged.updater", "duetexpertd", "suggestd", "siriactionsd", "siriknowledged",
        "intelligenceflowd", "generativeexperiencesd", "IntelligencePlatformComputeService", "knowledgeconstructiond", "parsecd", "parsec-fbf", "photoanalysisd", "mediaanalysisd",
        "com.apple.geod", "nsattributedstringagent", "chronod", "triald", "tipsd", "newsd", "weatherd"]
    static func isHelper(_ p: Program) -> Bool { p.mine && isSystem(p) && (helpers.contains(p.name) || p.name.hasSuffix("WidgetExtension")) }

    static let bigBackground: UInt64 = 100 << 20
    /// A small app starts again as big as it was, or bigger, so restarting it does not help.
    static let worthRestart: UInt64 = 200 << 20

    static func isOtherBrowser(_ app: OpenApp) -> Bool { otherBrowsers.contains(app.bundleID) || app.opensWebPages && !tabBrowsers.contains(app.bundleID) }
    static func isClaudeTool(_ p: Program) -> Bool { (p.path + p.command).contains("/Claude Extensions/") }
    /// /usr/local holds things people install themselves.
    static func isSystem(_ p: Program) -> Bool { !p.path.hasPrefix("/usr/local/") && ["/System/", "/usr/", "/sbin/", "/bin/"].contains { p.path.hasPrefix($0) } }

    static func isSophos(_ text: String) -> Bool { text.lowercased().contains("sophos") }

    static func choices(_ app: OpenApp, _ bytes: UInt64) -> [AppChoice] {
        if isSophos(app.bundleID + app.name) { return [] }
        if app.bundleID == finder { return bytes >= worthRestart ? [.keep, .restart] : [.keep] }
        if isOtherBrowser(app) || app.url == nil || bytes < worthRestart { return [.keep, .close] }
        return AppChoice.allCases
    }

    static func note(_ app: OpenApp) -> String? {
        if isOtherBrowser(app) { return "No Restart: its tabs might not come back" }
        if app.bundleID.hasPrefix("com.anthropic.") { return "Stops any work in progress" }
        if terminals.contains(app.bundleID) { return "Stops commands running in it" }
        return nil
    }

    /// One plain line about a locked program.
    static func about(_ name: String, _ list: [Program], system: Bool) -> String {
        if name == "Sophos" { return "Protects your Mac from viruses" }
        if name == "WindowServer" { return "Draws everything on your screen" }
        if name == "loginwindow" { return "Keeps you logged in" }
        if list.contains(where: isClaudeTool) {
            return list.contains { ($0.path + $0.command).lowercased().contains("blender") } ? "Runs Claude's Blender tool" : "Runs a tool for Claude"
        }
        return system ? "Part of macOS" : "Works in the background"
    }

    /// The warning before an override.
    static func overrideQuestion(_ row: MemoryRow) -> (title: String, lines: [String], button: String)? {
        switch row.override {
        case nil: return nil
        case .stop:
            let copies = Set(row.programs.map(\.owner)).count
            let what = row.programs.contains(where: isClaudeTool) ? "\(row.note ?? "It runs a tool for Claude"). That tool stops working until you quit and reopen Claude."
                : row.programs.contains { $0.path.contains("Virtualization") } ? "This is a running virtual machine. Quitting it is like pulling its plug, and unsaved work in it can be lost."
                : row.system ? "This is part of macOS. Something on your Mac may stop working, and unsaved work in it can be lost. macOS often starts it again by itself."
                : "Another app may need it. Whatever uses it can stop working, and unsaved work in it can be lost."
            return ("Quit \(row.name)?", [what, (copies > 1 ? "\(copies) copies of it are running, and all of them quit. " : "") + "It frees up to \(ramText(row.real))."], "Quit it")
        case .logOut:
            return ("Log out to restart \(row.name)?", ["\(row.name) cannot be stopped by itself. Stopping it closes every app at once.",
                    "So this starts the normal macOS log out. Every app closes, and any work you do not save is lost. Your Mac asks you once more, and apps can ask you to save."], "Log out…")
        case .restartMac:
            return ("Restart your Mac?", ["\(row.name) runs under macOS's own account, so System Cleaner cannot stop it. Restarting your Mac clears it.",
                    "Every app closes, and any work you do not save is lost. Your Mac asks you once more, and apps can ask you to save."], "Restart Mac…")
        case .quitSophos:
            return ("Quit Sophos Home?", ["This quits the Sophos Home app. macOS is set to open it again by itself, so it may be back within seconds.",
                    "The virus protection keeps running, and it uses most of this memory. macOS does not let System Cleaner stop it. Only Sophos can turn it off."], "Quit Sophos Home")
        }
    }

    /// Compressed memory takes up less room than its size says.
    static func real(_ p: Program, _ ratio: Double) -> UInt64 {
        let squeezed = min(p.squeezed, p.bytes)
        return p.bytes - squeezed + UInt64(Double(squeezed) * ratio)
    }

    /// Which programs belong to an open app, and the rest by program. The list and the bar both use this, so they agree.
    static func groups(_ programs: [Program], _ apps: [OpenApp]) -> (mine: [pid_t: [Program]], other: [String: [Program]]) {
        var mine: [pid_t: [Program]] = [:], other: [String: [Program]] = [:]
        let claudeTools = Set(programs.filter(isClaudeTool).map(\.owner))
        let appPids = Set(apps.map(\.pid)), byPid = Dictionary(programs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for p in programs {
            if isSophos(p.path + p.name) { other["Sophos", default: []].append(p) }
            else if appPids.contains(p.owner) { mine[p.owner, default: []].append(p) }
            else if appPids.contains(p.pid) { mine[p.pid, default: []].append(p) }
            else if let app = apps.first(where: { $0.name.lowercased() == (byPid[p.owner] ?? p).name.lowercased() }) { mine[app.pid, default: []].append(p) }
            else {
                // Two programs that only share a name, like two kinds of "node", never share a row.
                let o = byPid[p.owner] ?? p
                other["\(claudeTools.contains(p.owner) ? "claude" : "")|\(o.path.isEmpty ? "\(o.pid)" : o.path)|\(o.name)", default: []].append(p)
            }
        }
        return (mine, other)
    }

    /// How much room squeezed memory really takes. macOS moves some of it to the disk, and that part takes no memory at all.
    static func ratio(_ m: MemoryReading, _ programs: [Program]) -> Double {
        let all = programs.reduce(0) { $0 + min($1.squeezed, $1.bytes) }
        return m.squeezed > 0 && all > 0 ? min(m.squeeze, Double(m.squeezed) / Double(all)) : m.squeeze
    }

    static func rows(_ programs: [Program], _ apps: [OpenApp], ratio: Double, me: pid_t = ProcessInfo.processInfo.processIdentifier) -> [MemoryRow] {
        let (mine, other) = groups(programs, apps)
        func sum(_ l: [Program]) -> (UInt64, UInt64) { (l.reduce(0) { $0 + $1.bytes }, l.reduce(0) { $0 + real($1, ratio) }) }
        var out: [MemoryRow] = []
        for app in apps where !isSophos(app.bundleID + app.name) {
            let (bytes, now) = sum(mine[app.pid] ?? [])
            guard bytes > 0 else { continue }        // a helper that is counted with another app
            out.append(MemoryRow(id: app.pid, name: app.name, icon: app.icon, bundleID: app.bundleID, url: app.url, bytes: bytes, real: now, locked: nil, note: note(app), choices: choices(app, bytes), losesTabs: isOtherBrowser(app)))
        }
        for (key, list) in other {
            let name = key.split(separator: "|").last.map(String.init) ?? key
            let (bytes, now) = sum(list)
            guard bytes >= bigBackground, let first = list.max(by: { $0.bytes < $1.bytes }) else { continue }
            if list.contains(where: { $0.pid == me }) { continue }        // never offer to stop System Cleaner itself
            let system = list.allSatisfy(isSystem)
            var how: Override? = name == "Sophos" ? .quitSophos : system && ["WindowServer", "loginwindow"].contains(name) ? .logOut : list.allSatisfy(\.mine) ? .stop : .restartMac
            if how == .quitSophos, !list.contains(where: sophosApp) { how = nil }
            if how == .stop, list.contains(where: { $0.path.isEmpty }) { how = nil }       // macOS cannot say what it is
            out.append(MemoryRow(id: first.pid, name: name, icon: nil, bundleID: "", url: nil, bytes: bytes, real: now,
                                 locked: system || name == "Sophos" || how == .restartMac ? "Must stay on" : "Left alone", note: about(name, list, system: system), choices: [], programs: list, override: how, system: system))
        }
        return out.sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
    }

    /// The one part of Sophos the user's own account may quit.
    static func sophosApp(_ p: Program) -> Bool { p.mine && p.name == "Sophos Home" && !p.path.isEmpty }

    static func parts(_ m: MemoryReading, _ programs: [Program], _ apps: [OpenApp]) -> MemoryParts {
        let share = ratio(m, programs), (mine, other) = groups(programs, apps)
        let used = min(m.used, m.total)
        var p = MemoryParts()
        func size(_ l: [Program]) -> UInt64 { l.reduce(0) { $0 + real($1, share) } }
        for list in mine.values { p.apps += size(list) }
        for (key, list) in other {
            if key == "Sophos" { p.sophos += size(list) }
            else { for x in list { if isSystem(x) { p.system += real(x, share) } else { p.other += real(x, share) } } }
        }
        let all = p.apps + p.other + p.sophos + p.system
        if all > used {       // read a moment apart, so they can differ a little
            func fit(_ n: UInt64) -> UInt64 { UInt64(Double(n) / Double(all) * Double(used)) }
            p.apps = fit(p.apps); p.other = fit(p.other); p.sophos = fit(p.sophos); p.system = fit(p.system)
        }
        let programsNow = p.apps + p.other + p.sophos + p.system
        p.core = used > programsNow ? used - programsNow : 0
        p.saved = min(m.cached, m.total - used)
        p.free = m.total - used - p.saved
        return p
    }

    /// What the question says about one app.
    static func warning(_ row: MemoryRow, _ choice: AppChoice, tabs: Int?) -> String {
        switch choice {
        case .keep: return ""
        case .close: return "\(row.name) closes." + (row.hasTabs || row.losesTabs ? " Its tabs close too." : "") + (row.note.map { " \($0)." } ?? "")
        case .restart:
            if row.bundleID == finder { return "Finder closes its windows and starts again. Your files are not touched." }
            if row.hasTabs {
                let n = tabs ?? 0
                return "\(row.name) closes for a few seconds, then opens again" + (n == 0 ? "." : " with your \(n == 1 ? "tab" : "\(n) tabs"). Text you typed but did not send can be lost, and calls or videos stop.")
            }
            return "\(row.name) closes and opens again." + (row.note.map { " \($0)." } ?? "")
        }
    }
}

/// Every running program with its size, from the built-in top tool. It also sees macOS and Sophos programs.
func readPrograms() -> [Program] {
    var commands: [pid_t: String] = [:]
    for line in runTool("/bin/ps", ["-axww", "-o", "pid=,command="]).out.split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        if f.count == 2, let pid = pid_t(f[0]) { commands[pid] = String(f[1]) }
    }
    return parseTop(runTool("/usr/bin/top", ["-l", "1", "-stats", "pid,mem,cmprs,command"]).out).map { p in
    var buffer = [CChar](repeating: 0, count: 4096)
    let path = proc_pidpath(p.pid, &buffer, 4096) > 0 ? String(cString: buffer) : ""
    return Program(pid: p.pid, owner: ownerOf(p.pid), bytes: p.bytes, squeezed: p.squeezed, name: path.isEmpty ? p.name : (path as NSString).lastPathComponent, path: path, mine: kill(p.pid, 0) == 0, command: commands[p.pid] ?? "")
    }
}

func parseTop(_ text: String) -> [(pid: pid_t, bytes: UInt64, squeezed: UInt64, name: String)] {
    func size(_ s: Substring) -> UInt64? {
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let unit = t.last, let shift = ["B": 0, "K": 10, "M": 20, "G": 30][unit], let n = UInt64(t.dropLast()) else { return nil }
        return n << UInt64(shift)
    }
    let lines = text.split(separator: "\n")
    guard let head = lines.firstIndex(where: { $0.hasPrefix("PID") }) else { return [] }
    return lines[(head + 1)...].compactMap { line in
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count == 4, let pid = pid_t(f[0]), pid > 0, let mem = size(f[1]), let squeezed = size(f[2]) else { return nil }
        return (pid, mem, squeezed, f[3].trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - Browser tabs

enum TabRead: Equatable { case tabs([String]), privateWindow, failed }

enum Tabs {
    static func isBlank(_ url: String) -> Bool { url.isEmpty || url == "about:blank" || url.hasPrefix("chrome://newtab") || url.hasPrefix("chrome://new-tab-page") }

    /// Saved tabs that are not open now. Right after a restart, a page that moved to another address on the same site counts as back.
    /// For an older list only the same address counts, or another page of that site could hide a lost tab.
    static func missing(_ saved: [String], _ now: [String], exact: Bool = false) -> [String] {
        func plainURL(_ s: String) -> String { s.hasSuffix("/") ? String(s.dropLast()) : s }
        func site(_ s: String) -> String { URL(string: s)?.host?.lowercased() ?? s }
        var open = now.filter { !isBlank($0) }
        let gone = saved.filter { !isBlank($0) }.filter { url in
            guard let i = open.firstIndex(where: { plainURL($0) == plainURL(url) }) else { return true }
            open.remove(at: i)      // each open tab counts once, so two equal tabs must both be back
            return false
        }
        if exact { return gone }
        return gone.filter { url in
            guard let i = open.firstIndex(where: { site($0) == site(url) }) else { return true }
            open.remove(at: i)
            return false
        }
    }

    static func parse(_ out: String) -> TabRead {
        let lines = out.split(separator: "\n").map(String.init)
        guard lines.last == "END" else { return .failed }
        if lines.contains("W incognito") { return .privateWindow }
        return .tabs(lines.filter { $0.hasPrefix("T ") }.map { String($0.dropFirst(2)) })
    }
}

/// The tab list, kept on this Mac only and readable only by the user, until every tab is back.
struct TabStore {
    struct Saved: Codable, Equatable { let browser: String, name: String, path: String, tabs: [String] }
    var folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/local.systemcleaner")
    var file: URL { folder.appendingPathComponent("tabs.json") }

    func save(_ s: Saved) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(s).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return load() == s
        } catch { return false }
    }
    func load() -> Saved? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } }
    func clear() { try? FileManager.default.removeItem(at: file) }
}

// MARK: - Doing it

enum JobResult: Equatable {
    case closed, restarted, stayedOpen, didNotReopen
    case stopped, didNotStop, handedOver, sophosQuit
    case notTouched(String)
    case tabsMissing(Int)
    case tabsUnread        // the list is kept, and nothing was opened twice
}

/// Everything that touches real apps, passed in so tests can use pretend ones.
struct AppControl {
    var quit: (MemoryRow) async -> Bool
    var open: (_ bundleID: String, _ url: URL, _ restoreTabs: Bool) async -> Bool
    var readTabs: (_ browser: String) async -> TabRead
    /// Opens them in a normal window, and says which ones it opened.
    var openTabs: (_ browser: String, _ urls: [String]) async -> [String]
    var wait: (_ seconds: Double) async -> Void
    /// False when a second copy of the same browser runs, because its tabs could be mixed up.
    var onlyCopy: (MemoryRow) async -> Bool
    /// Asks programs to stop, and says what happened.
    var stop: ([Program]) async -> JobResult
    /// Log out or restart the Mac. macOS asks the rest.
    var handOver: (Override) async -> Bool
}

struct MemoryCleaner {
    var control = AppControl.real
    var store = TabStore()

    static let cannotRead = "macOS did not let System Cleaner read its tabs"
    static let privateOpen = "a private window is open, and those tabs cannot be brought back"

    func run(_ row: MemoryRow, _ choice: AppChoice) async -> JobResult {
        guard choice != .keep else { return .notTouched("you kept it open") }
        guard row.locked == nil, row.choices.contains(choice) else { return .notTouched("it must stay on") }
        if choice == .close { return await control.quit(row) ? .closed : .stayedOpen }
        guard let url = row.url else { return .notTouched("it cannot be opened again") }

        var saved: TabStore.Saved?
        if row.hasTabs {
            guard await control.onlyCopy(row) else { return .notTouched("two copies of it are open, and their tabs could be mixed up") }
            // An older list is dropped only when all its tabs are open. Otherwise it must never be overwritten.
            if let old = store.load() {
                guard old.browser == row.bundleID, case .tabs(let now) = await control.readTabs(row.bundleID), Tabs.missing(old.tabs, now, exact: true).isEmpty else {
                    return .notTouched("tabs from last time are still waiting to be brought back")
                }
                store.clear()
            }
            switch await control.readTabs(row.bundleID) {
            case .failed: return .notTouched(Self.cannotRead)
            case .privateWindow: return .notTouched(Self.privateOpen)
            case .tabs(let all):
                let tabs = all.filter { !Tabs.isBlank($0) }
                if !tabs.isEmpty {
                    let s = TabStore.Saved(browser: row.bundleID, name: row.name, path: url.path, tabs: tabs)
                    guard store.save(s) else { store.clear(); return .notTouched("its tabs could not be saved first") }
                    saved = s
                }
            }
        }
        // If it stays open, the list is kept: it may be asking about a download, and still close later.
        guard await control.quit(row) else { return .stayedOpen }
        guard await control.open(row.bundleID, url, saved != nil) else { return .didNotReopen }
        guard let saved else { return .restarted }
        return await bringBack(saved, exact: false)
    }

    /// Restarts the idle helpers. Says how many were asked, and whether all of them went.
    func restHelpers(_ programs: [Program]) async -> (count: Int, all: Bool) {
        let list = programs.filter(MemoryRules.isHelper)
        guard !list.isEmpty else { return (0, true) }
        return (list.count, await control.stop(list) == .stopped)
    }

    /// Only after the user has read the warning.
    func override(_ row: MemoryRow) async -> JobResult {
        switch row.override {
        case nil: return .notTouched("it cannot be overridden")
        case .stop:
            guard !row.programs.isEmpty, row.programs.allSatisfy(\.mine) else { return .notTouched("macOS does not allow it") }
            return await control.stop(row.programs)
        case .quitSophos?:
            let r = await control.stop(row.programs.filter(MemoryRules.sophosApp))
            return r == .stopped ? .sophosQuit : r
        case .logOut?, .restartMac?:
            return await control.handOver(row.override!) ? .handedOver : .notTouched("macOS did not allow it")
        }
    }

    /// Waits for the browser's own restore, then opens what is missing. The list goes only when every tab is back.
    func bringBack(_ saved: TabStore.Saved, exact: Bool) async -> JobResult {
        var missing = saved.tabs, still = 0, read = false
        for _ in 0..<25 {
            await control.wait(1)
            guard case .tabs(let now) = await control.readTabs(saved.browser) else { continue }
            let left = Tabs.missing(saved.tabs, now, exact: exact)
            still = left.count == missing.count ? still + 1 : 0
            missing = left
            read = true
            if missing.isEmpty || still >= 8 { break }
        }
        // Without one good look, every tab could be open already. Opening them all again would only make doubles.
        guard read else { return .tabsUnread }
        if !missing.isEmpty {
            // An opened tab counts as back, even if its page then moves on, for example to a sign-in page.
            for url in await control.openTabs(saved.browser, missing) {
                if let i = missing.firstIndex(of: url) { missing.remove(at: i) }
            }
        }
        // Keep only the tabs that are really missing, so trying again opens no doubles.
        if missing.isEmpty { store.clear() } else { _ = store.save(.init(browser: saved.browser, name: saved.name, path: saved.path, tabs: missing)) }
        return missing.isEmpty ? .restarted : .tabsMissing(missing.count)
    }

    /// The Bring back my tabs button.
    func bringBackSaved() async -> JobResult {
        guard let saved = store.load() else { return .restarted }
        guard await control.open(saved.browser, URL(fileURLWithPath: saved.path), false) else { return .didNotReopen }
        return await bringBack(saved, exact: true)
    }

    static func describe(_ name: String, _ r: JobResult) -> (text: String, good: Bool) {
        switch r {
        case .closed: return ("Closed.", true)
        case .restarted: return ("Restarted.", true)
        case .stopped: return ("Quit.", true)
        case .didNotStop: return ("Did not quit. It was asked, and System Cleaner never forces a program.", false)
        case .sophosQuit: return ("The Sophos Home app quit. macOS may have opened it again already. Your virus protection is still on.", true)
        case .tabsUnread: return ("Restarted, but its tabs could not be read. Close any private window, then press Bring back my tabs.", false)
        case .handedOver: return ("Your Mac takes it from here.", true)
        case .stayedOpen: return ("Stayed open. Check if it is asking you something, and choose Cancel there to keep it open.", false)
        case .didNotReopen: return ("Closed, but did not open again. Open \(name) yourself.", false)
        case .notTouched(let why): return ("Not touched, because \(why).", false)
        case .tabsMissing(let n): return ("Restarted, but \(n == 1 ? "1 tab is" : "\(n) tabs are") not back yet. Press Bring back my tabs.", false)
        }
    }
}

extension AppControl {
    static let real = AppControl(
        quit: { row in
            func gone() -> Bool { kill(row.id, 0) != 0 && errno == ESRCH }
            guard let app = NSRunningApplication(processIdentifier: row.id) else { return gone() }
            guard app.bundleIdentifier ?? "" == row.bundleID else { return true }     // that app already closed
            app.terminate()      // a polite quit, never a forced one
            for _ in 0..<40 {
                if gone() { return true }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            return gone()
        },
        open: { _, url, restoreTabs in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let how = NSWorkspace.OpenConfiguration()
            how.activates = false
            if restoreTabs { how.arguments = ["--restore-last-session"] }
            return (try? await NSWorkspace.shared.openApplication(at: url, configuration: how)) != nil
        },
        readTabs: { browser in
            guard MemoryRules.tabBrowsers.contains(browser), !NSRunningApplication.runningApplications(withBundleIdentifier: browser).isEmpty else { return .failed }
            let script = """
            with timeout of 120 seconds
            tell application id "\(browser)"
            set out to ""
            repeat with w in windows
            set out to out & "W " & (mode of w) & linefeed
            repeat with u in (get URL of every tab of w)
            set out to out & "T " & u & linefeed
            end repeat
            end repeat
            return out & "END"
            end tell
            end timeout
            """
            return await Task.detached { () -> TabRead in
                let r = runTool("/usr/bin/osascript", ["-e", script])
                return r.ok ? Tabs.parse(r.out) : .failed
            }.value
        },
        openTabs: { browser, urls in
            guard MemoryRules.tabBrowsers.contains(browser) else { return [] }
            // The addresses are passed as plain values, so nothing in them can run as a command.
            let script = """
            on run argv
            set opened to ""
            tell application id "\(browser)"
            set w to missing value
            repeat with x in windows
            if (mode of x) is "normal" then
            set w to window id (id of x)
            exit repeat
            end if
            end repeat
            if w is missing value then set w to make new window
            repeat with i from 1 to (count of argv)
            try
            tell w to make new tab with properties {URL:((item i of argv) as text)}
            set opened to opened & (i as text) & linefeed
            end try
            end repeat
            end tell
            return opened
            end run
            """
            let out = await Task.detached { runTool("/usr/bin/osascript", ["-e", script, "--"] + urls).out }.value
            return out.split(separator: "\n").compactMap { Int($0) }.filter { (1...urls.count).contains($0) }.map { urls[$0 - 1] }
        },
        wait: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        onlyCopy: { row in
            NSRunningApplication.runningApplications(withBundleIdentifier: row.bundleID).map(\.processIdentifier) == [row.id]
        },
        stop: { programs in
            /// The number of a closed program can be given to another one, so the path must still match.
            func same(_ p: Program) -> Bool {
                var buffer = [CChar](repeating: 0, count: 4096)
                return proc_pidpath(p.pid, &buffer, 4096) > 0 && String(cString: buffer) == p.path
            }
            let mine = programs.filter { $0.pid > 1 && $0.pid != ProcessInfo.processInfo.processIdentifier && !$0.path.isEmpty }
            guard !mine.isEmpty, mine.count == programs.count else { return .notTouched("macOS could not say which program it is") }
            let running = mine.filter(same)
            guard !running.isEmpty else { return .notTouched("it had already closed or started again") }
            for p in running { kill(p.pid, SIGTERM) }
            for _ in 0..<16 {
                if !running.contains(where: same) { return .stopped }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            return running.contains(where: same) ? .didNotStop : .stopped
        },
        handOver: { what in
            guard let code = what.eventCode else { return false }
            return await Task.detached { runTool("/usr/bin/osascript", ["-e", "tell application \"loginwindow\" to «event aevt\(code)»"]).ok }.value
        }
    )
}
