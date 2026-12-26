// The cleaning engine. No window code in here, so it can be tested on dummy files.
import AppKit
import Foundation

// MARK: - Things we find

enum JunkKind: String {
    case cache = "Cache", log = "Log", leftover = "Leftover", bigFile = "Big file"
    case installer = "Installer", build = "Build files", download = "Downloads"
}

struct JunkItem: Identifiable, Hashable {
    let url: URL
    let title: String
    let detail: String
    let bytes: Int64
    let kind: JunkKind
    let owner: String        // what we check against open and installed apps
    var modified: Date?
    var id: URL { url }
}

struct ScanResult {
    var items: [JunkItem] = []
    var skippedOpen: [String] = []     // left out because the app is open
    var unreadable: [String] = []      // folders macOS did not let us read
    var problem: String?
}

struct MoveResult {
    var moved: [JunkItem] = []
    var skipped: [(name: String, why: String)] = []
    var bytes: Int64 { moved.reduce(0) { $0 + $1.bytes } }
}

struct AppInfo: Hashable { let id: String; let name: String; let path: String }

struct OpenApps {
    var ids: Set<String> = []          // lower case
    var names: Set<String> = []        // lower case
    var files: [String] = []           // paths that programs have open right now
    var programs: Set<String> = []     // lower case names of running programs, such as node
}

// MARK: - Small helpers

@discardableResult
func runTool(_ path: String, _ args: [String]) -> (ok: Bool, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return (false, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
}

func plain(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }

/// Size on disk and the newest change date of a file or folder. Does not follow links.
func measure(_ url: URL) -> (bytes: Int64, newest: Date?) {
    let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .contentModificationDateKey]
    func one(_ u: URL) -> (Int64, Date?) {
        let v = try? u.resourceValues(forKeys: keys)
        return (Int64(v?.totalFileAllocatedSize ?? 0), v?.contentModificationDate)
    }
    var (sum, newest) = one(url)
    if let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) {
        for case let f as URL in walk {
            let (b, d) = one(f)
            sum += b
            if let d, d > (newest ?? .distantPast) { newest = d }
        }
    }
    return (sum, newest)
}

/// The one true path of a folder, so that /var and /private/var count as the same place.
func truePath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
}

func isLink(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? true
}

// MARK: - The cleaner

struct Cleaner {
    let home: URL
    var openApps: () -> OpenApps
    var installedApps: () -> [AppInfo]
    /// Vendors with background parts installed outside the Applications folders.
    var backgroundIDs: () -> [String]
    /// Does macOS itself still know an app with this identifier?
    var systemKnows: (String) -> Bool
    var moveToBin: (URL) throws -> Void

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         openApps: @escaping () -> OpenApps = Cleaner.readOpenApps,
         installedApps: @escaping () -> [AppInfo] = Cleaner.readInstalledApps,
         backgroundIDs: @escaping () -> [String] = Cleaner.readBackgroundIDs,
         systemKnows: @escaping (String) -> Bool = Cleaner.launchServicesKnows,
         moveToBin: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.home = URL(fileURLWithPath: truePath(home.path), isDirectory: true)
        self.openApps = openApps
        self.installedApps = installedApps
        self.backgroundIDs = backgroundIDs
        self.systemKnows = systemKnows
        self.moveToBin = moveToBin
    }

    var library: URL { home.appendingPathComponent("Library") }

    // MARK: Safety rules

    /// Never offered and never moved, wherever they turn up.
    static let protectedWords = ["com.apple", "sophos", "claude", "anthropic", "local.systemcleaner"]

    /// Your own names to leave alone, one per line, in a file that stays on your Mac:
    /// ~/Library/Application Support/local.systemcleaner/keep.txt
    static func keepWords(in home: URL) -> [String] {
        let text = (try? String(contentsOf: home.appendingPathComponent("Library/Application Support/local.systemcleaner/keep.txt"), encoding: .utf8)) ?? ""
        return text.lowercased().split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    static var extraWords = keepWords(in: FileManager.default.homeDirectoryForCurrentUser)

    static func isProtected(_ text: String) -> Bool {
        let low = text.lowercased()
        return (protectedWords + extraWords).contains { low.contains($0) } || low.hasPrefix("org.swift")
    }

    /// Looks like com.company.app
    static func isAppID(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z0-9_-]+){2,}$"#, options: .regularExpression) != nil
    }

    static func vendor(_ id: String) -> String { id.lowercased().split(separator: ".").prefix(2).joined(separator: ".") }

    /// a and b are the same app, or one is a part of the other (com.x.app and com.x.app.helper).
    static func related(_ a: String, _ b: String) -> Bool {
        let a = a.lowercased(), b = b.lowercased()
        return a == b || a.hasPrefix(b + ".") || b.hasPrefix(a + ".")
    }

    static func isOpen(owner: String, url: URL, _ open: OpenApps) -> Bool {
        if open.ids.contains(where: { related($0, owner) }) { return true }
        let p = plain(owner)
        if !isAppID(owner), p.count >= 3 {
            if open.names.contains(where: { let n = plain($0); return n == p || (n.count >= 4 && (n.contains(p) || p.contains(n))) }) { return true }
            if open.ids.contains(where: { $0.split(separator: ".").contains { plain(String($0)) == p } }) { return true }
        }
        let root = url.path
        return open.files.contains { $0 == root || $0.hasPrefix(root + "/") }
    }

    // MARK: Caches and logs

    /// Folders shared by one company's apps, split up so each app is judged by itself.
    static let sharedFolders: [String: [(sub: String, id: String, name: String)]] = [
        "google": [("Chrome", "com.google.Chrome", "Google Chrome")],
        "bravesoftware": [("Brave-Browser", "com.brave.Browser", "Brave Browser")],
    ]
    /// Well-known caches that do not carry an app's name.
    static let knownCaches: [String: String] = [
        "firefox": "Firefox", "homebrew": "Homebrew", "pip": "Python downloads", "yarn": "Yarn", "node-gyp": "Node build files",
        "ms-playwright": "Playwright browsers", "go-build": "Go build files", "electron": "Electron downloads", "typescript": "TypeScript",
    ]

    func scanCaches() -> ScanResult { scanFolder("Caches", .cache, minimum: 1_000_000) }
    func scanLogs() -> ScanResult { scanFolder("Logs", .log, minimum: 10_000) }

    private func scanFolder(_ folder: String, _ kind: JunkKind, minimum: Int64) -> ScanResult {
        var out = ScanResult()
        let root = library.appendingPathComponent(folder)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            out.unreadable.append(folder)
            return out
        }
        let open = openApps()
        let installed = installedApps()
        var nameByID: [String: String] = [:]
        for a in installed { nameByID[a.id.lowercased()] = a.name }
        let installedByName = Dictionary(installed.map { (plain($0.name), $0) }, uniquingKeysWith: { a, _ in a })

        func consider(_ url: URL, owner: String, title: String) {
            guard !isLink(url), FileManager.default.fileExists(atPath: url.path) else { return }
            if Self.isOpen(owner: owner, url: url, open) {
                if !out.skippedOpen.contains(title) { out.skippedOpen.append(title) }
                return
            }
            let size = measure(url)
            guard size.bytes >= minimum else { return }
            out.items.append(JunkItem(url: url, title: title, detail: short(url), bytes: size.bytes, kind: kind, owner: owner, modified: size.newest))
        }

        for url in entries {
            let name = url.lastPathComponent
            let low = name.lowercased()
            if name.hasPrefix(".") || Self.isProtected(name) { continue }
            if let parts = Self.sharedFolders[low] {
                for part in parts { consider(url.appendingPathComponent(part.sub), owner: part.id, title: part.name) }
            } else if Self.isAppID(name) {
                consider(url, owner: name, title: niceName(name, nameByID))
            } else if let app = installedByName[plain(name)] {
                if !Self.isProtected(app.id) { consider(url, owner: app.id, title: app.name) }
            } else if kind == .cache, let known = Self.knownCaches[low] {
                consider(url, owner: name, title: known)
            }
            // Anything we cannot identify is left alone.
        }
        out.items.sort { $0.bytes > $1.bytes }
        return out
    }

    private func niceName(_ id: String, _ names: [String: String]) -> String {
        let low = id.lowercased()
        if let n = names[low] { return n }
        if let hit = names.filter({ low.hasPrefix($0.key + ".") }).max(by: { $0.key.count < $1.key.count }) { return hit.value }
        return id
    }

    func short(_ url: URL) -> String {
        url.path.hasPrefix(home.path + "/") ? "~" + url.path.dropFirst(home.path.count) : url.path
    }

    // MARK: Leftovers of deleted apps

    static let leftoverPlaces: [(folder: String, what: String)] = [
        ("Application Support", "App data, may include saves"), ("Preferences", "Settings"), ("HTTPStorages", "Web data"),
        ("WebKit", "Web data"), ("Saved Application State", "Window positions"),
    ]
    /// Building blocks used inside many different apps.
    static let sharedParts = ["com.breakpad", "org.sparkle-project", "com.crashlytics", "io.sentry", "com.github", "io.github", "org.python", "com.electron", "org.cups",
                              "com.segment", "io.branch", "net.java", "gg.essential"]
    static let quietDays = 30.0

    static func leftoverID(_ fileName: String) -> String? {
        var id = fileName
        for ext in [".savedState", ".binarycookies", ".plist"] where id.hasSuffix(ext) { id = String(id.dropLast(ext.count)); break }
        let low = id.lowercased()
        guard isAppID(id), !isProtected(id), !low.hasPrefix("group."), !low.hasPrefix("systemgroup."),
              !sharedParts.contains(vendor(id)) else { return nil }
        return id
    }

    /// Everything needed to decide whether an identifier belongs to an app that is still around.
    struct Known {
        let vendors: Set<String>
        let names: Set<String>       // plain app names, such as "spotify"
        let initials: Set<String>    // "We Become What We Behold" -> "wbwwb"
        let open: OpenApps
        let systemKnows: (String) -> Bool
        func stillHere(_ id: String, _ url: URL) -> Bool {
            let parts = id.split(separator: ".").dropFirst().map { plain(String($0)) }
            if parts.contains(where: { p in initials.contains(p) || names.contains(p) || (p.count >= 5 && names.contains { $0.contains(p) }) }) { return true }
            return vendors.contains(Cleaner.vendor(id)) || Cleaner.isOpen(owner: id, url: url, open) || systemKnows(id)
        }
    }

    private func known() -> Known? {
        let apps = installedApps()
        guard !apps.isEmpty else { return nil }    // if the app list cannot be read, guess nothing
        return Known(vendors: Set((apps.map(\.id) + backgroundIDs()).map(Self.vendor)), names: Set(apps.map { plain($0.name) }.filter { $0.count >= 3 }),
                     initials: Set(apps.map { $0.name.split(separator: " ").compactMap(\.first).map { String($0).lowercased() }.joined() }.filter { $0.count >= 3 }),
                     open: openApps(), systemKnows: systemKnows)
    }

    func scanLeftovers() -> ScanResult {
        var out = ScanResult()
        guard let known = known() else {
            out.problem = "The list of installed apps could not be read, so nothing was checked."
            return out
        }
        let limit = Date().addingTimeInterval(-Self.quietDays * 86_400)
        for place in Self.leftoverPlaces {
            let root = library.appendingPathComponent(place.folder)
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
                out.unreadable.append(place.folder)
                continue
            }
            for url in entries {
                guard let id = Self.leftoverID(url.lastPathComponent), !isLink(url), !known.stillHere(id, url) else { continue }
                let size = measure(url)
                guard let newest = size.newest, newest < limit else { continue }   // changed lately: something still uses it
                out.items.append(JunkItem(url: url, title: id, detail: "\(place.what) · \(short(url))", bytes: size.bytes, kind: .leftover, owner: id, modified: newest))
            }
        }
        out.items.sort { ($0.title.lowercased(), $1.bytes) < ($1.title.lowercased(), $0.bytes) }
        return out
    }

    // MARK: Old installers and developer files

    static let installerDays = 30.0

    /// Installer files lying directly in Downloads that are over 30 days old.
    func scanInstallers() -> ScanResult {
        var out = ScanResult()
        let root = home.appendingPathComponent("Downloads")
        guard FileManager.default.fileExists(atPath: root.path) else { return out }
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            out.unreadable.append("Downloads")
            return out
        }
        let open = openApps()
        for url in entries where Self.isInstaller(url) && !Self.isProtected(url.lastPathComponent) && !isLink(url) {
            let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .addedToDirectoryDateKey])
            // The download day counts, not the day the maker built the file.
            guard let date = v?.addedToDirectoryDate ?? v?.contentModificationDate else { continue }
            let days = Int(Date().timeIntervalSince(date) / 86_400)
            guard Double(days) >= Self.installerDays else { continue }
            // Only the file itself counts: its name often matches an app that is open.
            if open.files.contains(url.path) { out.skippedOpen.append(url.lastPathComponent); continue }
            out.items.append(JunkItem(url: url, title: url.lastPathComponent, detail: "Installer in Downloads, \(days) days old", bytes: measure(url).bytes,
                                      kind: .installer, owner: url.lastPathComponent, modified: date))
        }
        out.items.sort { $0.bytes > $1.bytes }
        return out
    }

    static func isInstaller(_ url: URL) -> Bool { ["dmg", "pkg"].contains(url.pathExtension.lowercased()) }

    /// The only developer folders that are ever offered, and the programs that must not be running.
    static let developerPlaces: [(path: String, title: String, detail: String, kind: JunkKind, busy: Set<String>, busyName: String)] = [
        ("Library/Developer/Xcode/DerivedData", "Xcode build files", "Made again the next time you build", .build, ["xcode", "xcodebuild"], "Xcode"),
        (".npm/_cacache", "npm downloads", "Downloaded again when needed", .download, ["npm", "npx", "node"], "Node"),
        (".gradle/caches", "Gradle downloads", "Downloaded again when needed", .download, ["gradle", "java", "studio"], "Java"),
    ]

    func scanDeveloper() -> ScanResult {
        var out = ScanResult()
        let open = openApps()
        for place in Self.developerPlaces {
            let url = home.appendingPathComponent(place.path)
            guard FileManager.default.fileExists(atPath: url.path), !isLink(url) else { continue }
            let size = measure(url)
            guard size.bytes >= 1_000_000 else { continue }
            if Self.isBusy(place.busy, url, open) {
                out.skippedOpen.append("\(place.title) (\(place.busyName) is running)")
                continue
            }
            out.items.append(JunkItem(url: url, title: place.title, detail: place.detail, bytes: size.bytes, kind: place.kind, owner: place.path, modified: size.newest))
        }
        out.items.sort { $0.bytes > $1.bytes }
        return out
    }

    static func isBusy(_ programs: Set<String>, _ url: URL, _ open: OpenApps) -> Bool {
        !open.programs.isDisjoint(with: programs) || open.files.contains { $0 == url.path || $0.hasPrefix(url.path + "/") }
    }

    // MARK: Big files

    /// Looks through the home folder. Skips Library, hidden files, and the insides of apps and photo or film libraries.
    func scanBigFiles(minimum: Int64) -> ScanResult {
        var out = ScanResult()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
        var denied: [String] = []
        let walk = FileManager.default.enumerator(at: home, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) { url, _ in
            denied.append(short(url))
            return true
        }
        let skipTop = Set(["Library", "Applications"].map { home.appendingPathComponent($0).path })
        while let url = walk?.nextObject() as? URL {
            guard let v = try? url.resourceValues(forKeys: keys) else { continue }
            if v.isDirectory == true {
                if skipTop.contains(url.path) || Self.isProtected(url.lastPathComponent) { walk?.skipDescendants() }
                continue
            }
            let size = Int64(v.totalFileAllocatedSize ?? 0)
            guard v.isRegularFile == true, v.isSymbolicLink != true, size >= minimum, !Self.isProtected(url.lastPathComponent) else { continue }
            out.items.append(JunkItem(url: url, title: url.lastPathComponent, detail: short(url.deletingLastPathComponent()), bytes: size, kind: .bigFile, owner: url.lastPathComponent, modified: v.contentModificationDate))
        }
        out.unreadable = denied
        out.items.sort { $0.bytes > $1.bytes }
        return out
    }

    // MARK: Moving to the Bin

    /// Checks every item again right before moving it, because apps may have opened since the scan.
    func move(_ items: [JunkItem]) -> MoveResult {
        var result = MoveResult()
        guard !items.isEmpty else { return result }
        let open = openApps()
        let known = items.contains { $0.kind == .leftover } ? self.known() : nil
        for item in items {
            if let why = reasonNotToMove(item, open, known) {
                result.skipped.append((item.title, why))
                continue
            }
            do {
                try moveToBin(item.url)
                result.moved.append(item)
            } catch {
                result.skipped.append((item.title, "macOS did not allow it"))
            }
        }
        return result
    }

    private func reasonNotToMove(_ item: JunkItem, _ open: OpenApps, _ known: Known?) -> String? {
        let path = item.url.path
        guard !item.url.pathComponents.contains(".."), !path.contains("/../") else { return "its place is unclear" }
        guard FileManager.default.fileExists(atPath: path) else { return "it is already gone" }
        guard path.hasPrefix(home.path + "/"), !isLink(item.url) else { return "it is outside your home folder" }
        // A linked folder on the way could lead somewhere else entirely.
        let parent = item.url.deletingLastPathComponent().path
        guard truePath(parent) == parent else { return "its place is unclear" }
        let inside = String(path.dropFirst(home.path.count + 1))
        if Self.isProtected(inside) || Self.isProtected(item.owner) { return "it is protected" }
        func isIn(_ folders: [String]) -> Bool { folders.contains { inside.hasPrefix("Library/\($0)/") } }
        switch item.kind {
        case .cache: guard isIn(["Caches"]) else { return "it is not a cache" }
        case .log: guard isIn(["Logs"]) else { return "it is not a log" }
        case .leftover:
            guard isIn(Self.leftoverPlaces.map(\.folder)) else { return "it is not a leftover" }
            guard let known, !known.stillHere(item.owner, item.url) else { return "its app is still on this Mac" }
        case .installer:
            guard parent == home.path + "/Downloads", Self.isInstaller(item.url) else { return "it is not an installer in Downloads" }
            return open.files.contains(path) ? "it is open right now" : nil
        case .build, .download:
            guard let place = Self.developerPlaces.first(where: { $0.path == inside && $0.kind == item.kind }) else { return "it is not a known developer folder" }
            return Self.isBusy(place.busy, item.url, open) ? "\(place.busyName) is running" : nil
        case .bigFile:
            guard !inside.hasPrefix("Library/") else { return "it belongs to an app" }
            return open.files.contains(path) ? "it is open right now" : nil
        }
        return Self.isOpen(owner: item.owner, url: item.url, open) ? "its app is open" : nil
    }

    // MARK: Reading this Mac

    static func readOpenApps() -> OpenApps {
        var o = OpenApps()
        for a in NSWorkspace.shared.runningApplications {
            if let b = a.bundleIdentifier { o.ids.insert(b.lowercased()) }
            // Apple's own background helpers have everyday names that would match too much.
            if let n = a.localizedName, a.bundleIdentifier?.hasPrefix("com.apple.") != true { o.names.insert(n.lowercased()) }
        }
        o.files = runTool("/usr/sbin/lsof", ["-w", "-n", "-P", "-u", String(getuid()), "-Fn"]).out
            .split(separator: "\n").filter { $0.hasPrefix("n/") }.map { String($0.dropFirst()) }
        // Mounted installer images count as open too.
        for line in runTool("/usr/bin/hdiutil", ["info"]).out.split(separator: "\n") where line.hasPrefix("image-path") {
            if let colon = line.firstIndex(of: ":") { o.files.append(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) }
        }
        for line in runTool("/bin/ps", ["-axo", "comm="]).out.split(separator: "\n") {
            o.programs.insert((String(line) as NSString).lastPathComponent.lowercased())
        }
        return o
    }

    static func readInstalledApps() -> [AppInfo] {
        let fm = FileManager.default
        var paths = Set<String>()
        func look(_ dir: String, _ depth: Int) {
            for n in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !n.hasPrefix(".") {
                let p = dir + "/" + n
                if n.hasSuffix(".app") { paths.insert(p) }
                else if depth > 0, !n.contains(".") || n.hasSuffix(".localized") { look(p, depth - 1) }
            }
        }
        look("/Applications", 3)
        look(fm.homeDirectoryForCurrentUser.path + "/Applications", 3)
        look("/System/Applications", 2)
        guard !paths.isEmpty else { return [] }
        for line in runTool("/usr/bin/mdfind", ["kMDItemContentType == 'com.apple.application-bundle'"]).out.split(separator: "\n") { paths.insert(String(line)) }
        return paths.sorted().compactMap { p in
            guard !p.contains("/.Trash/"),
                  FileManager.default.fileExists(atPath: p) else { return nil }
            // Some small apps have no identifier. Keep them, so they can still be matched by name.
            let id = NSDictionary(contentsOfFile: p + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String ?? ""
            return AppInfo(id: id, name: ((p as NSString).lastPathComponent as NSString).deletingPathExtension, path: p)
        }
    }

    static func readBackgroundIDs() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/Library/LaunchAgents", "/Library/LaunchDaemons", "/Library/PrivilegedHelperTools", home + "/Library/LaunchAgents"]
            .flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
    }

    static func launchServicesKnows(_ id: String) -> Bool {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            .contains { !$0.path.contains("/.Trash/") && FileManager.default.fileExists(atPath: $0.path) }
    }
}

// MARK: - Gauges

struct MemoryReading { var used: UInt64 = 0; var cached: UInt64 = 0; var total: UInt64 = 1; var squeeze = 0.5; var squeezed: UInt64 = 0
    var free: UInt64 { total > used + cached ? total - used - cached : 0 }
}     // squeeze: how small compressed memory gets. squeezed: the room it all takes up now

/// Empties macOS's saved files from memory with its own purge tool. macOS asks for the password itself. Closes nothing.
func clearSavedFiles() -> Bool {
    runTool("/usr/bin/osascript", ["-e", "do shell script \"/usr/sbin/purge\" with prompt \"System Cleaner wants to clear saved files from memory. No app is closed.\" with administrator privileges"]).ok
}

func readMemory() -> MemoryReading {
    let total = ProcessInfo.processInfo.physicalMemory
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let ok = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
    }
    guard ok == KERN_SUCCESS else { return MemoryReading(used: 0, cached: 0, total: total) }
    var page: vm_size_t = 0
    host_page_size(host, &page)
    // Matches "Memory Used" in Activity Monitor: everything that is neither free nor holding saved files.
    let size = UInt64(page), speculative = UInt64(stats.speculative_count), free = UInt64(stats.free_count)
    let cached = (UInt64(stats.external_page_count) + UInt64(stats.purgeable_count)) * size
    let unused = (free > speculative ? free - speculative : 0) * size     // speculative pages are already in cached
    let used = total > cached + unused ? total - cached - unused : 0
    let stored = Double(stats.total_uncompressed_pages_in_compressor)
    let squeeze = stored > 0 ? min(Double(stats.compressor_page_count) / stored, 1) : 0.5
    return MemoryReading(used: min(used, total), cached: cached, total: total, squeeze: squeeze, squeezed: UInt64(stats.compressor_page_count) * size)
}

/// Busy share of the processor (0 to 1) since the last call.
final class ProcessorMeter {
    private var last: [UInt32]?
    func read() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard ok == KERN_SUCCESS else { return nil }
        let now = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]   // user, system, idle, nice
        defer { last = now }
        guard let last else { return nil }
        let d = zip(now, last).map { Double($0 &- $1) }
        let all = d.reduce(0, +)
        return all > 0 ? 1 - d[2] / all : nil
    }
}

func readDisk() -> (free: Int64, total: Int64) {
    let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
    return (v?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v?.volumeTotalCapacity ?? 0))
}

/// Which app a helper process belongs to, as macOS itself sees it.
let ownerOf: (pid_t) -> pid_t = {
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return { $0 } }
    let lookup = unsafeBitCast(symbol, to: Lookup.self)
    return { let owner = lookup($0); return owner > 0 ? owner : $0 }
}()

func sizeText(_ bytes: Int64) -> String { bytes == 0 ? "0 MB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
func ramText(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) }

// MARK: - The four cleanups

/// One part of a cleanup.
enum CleanStep: String, CaseIterable {
    case caches = "Caches", logs = "Logs", installers = "Old installers", developer = "Developer files", leftovers = "Leftovers", big = "Big files"

    /// Never ticked for you: a best guess (leftovers), or your own files (big files).
    var youChoose: Bool { self == .leftovers || self == .big }

    static let bigSize: Int64 = 100_000_000

    func scan(_ c: Cleaner) -> ScanResult {
        switch self {
        case .caches: return c.scanCaches()
        case .logs: return c.scanLogs()
        case .installers: return c.scanInstallers()
        case .developer: return c.scanDeveloper()
        case .leftovers: return c.scanLeftovers()
        case .big: return c.scanBigFiles(minimum: Self.bigSize)
        }
    }
}

/// Each cleanup does everything the one before it does, and more.
enum Cleanup: String, CaseIterable, Identifiable {
    case quick = "Quick", normal = "Normal", deep = "Deep", max = "MAX"
    var id: String { rawValue }

    var steps: [CleanStep] {
        switch self {
        case .quick: return [.caches, .logs]
        case .normal: return Cleanup.quick.steps + [.installers, .developer]
        case .deep: return Cleanup.normal.steps + [.leftovers]
        case .max: return Cleanup.deep.steps + [.big]
        }
    }
    /// These end at the Memory screen, where the user picks what to restart or close.
    var endsAtMemory: Bool { self == .deep || self == .max }

    var about: String {
        switch self {
        case .quick: return "Caches and logs"
        case .normal: return "Quick, plus old installers and developer files"
        case .deep: return "Normal, plus deleted-app leftovers, then memory"
        case .max: return "Deep, plus your big files"
        }
    }
}
