// Safety tests. They work only on dummy files in a temporary folder, with a pretend Bin.
// "scan" as an argument instead does a look-only run on the real Mac: nothing is moved.
import Foundation

@main struct Tests {
    static var failed = 0
    static func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   " : "  FAIL ", what); if !ok { failed += 1 } }

    static func main() async throws {
        if CommandLine.arguments.contains("scan") { return lookOnly() }
        let fm = FileManager.default
        var home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sc-test-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let rawHome = home                                  // starts with /var, a link to /private/var
        home = URL(fileURLWithPath: truePath(home.path), isDirectory: true)
        let bin = home.appendingPathComponent(".Trash")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let old = Date().addingTimeInterval(-90 * 86_400)

        func make(_ path: String, mb: Double = 2, date: Date? = nil) throws {
            let u = home.appendingPathComponent(path)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: Int(mb * 1_000_000)).write(to: u)
            if let date {
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: u.path)
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: u.deletingLastPathComponent().path)
            }
        }
        func there(_ p: String) -> Bool { fm.fileExists(atPath: home.appendingPathComponent(p).path) }

        var open = OpenApps()
        let apps = [AppInfo(id: "com.spotify.client", name: "Spotify", path: ""), AppInfo(id: "com.google.Chrome", name: "Google Chrome", path: ""),
                    AppInfo(id: "com.apple.Safari", name: "Safari", path: ""), AppInfo(id: "com.hnc.Discord", name: "Discord", path: ""),
                    AppInfo(id: "", name: "We Become What We Behold", path: ""), AppInfo(id: "", name: "Rocket Paint", path: "")]
        var installed = apps
        let c = Cleaner(home: rawHome, openApps: { open }, installedApps: { installed }, backgroundIDs: { ["com.vendorx.daemon.plist"] },
                        systemKnows: { $0 == "com.hidden.game" },
                        moveToBin: { try fm.moveItem(at: $0, to: bin.appendingPathComponent(UUID().uuidString)) })

        print("Caches")
        for n in ["com.spotify.client", "com.spotify.client.helper", "Discord", "Google/Chrome", "Google/Mystery", "com.apple.Safari", "Safari", "com.sophos.home.ui",
                  "com.anthropic.claudefordesktop", "claude-cli-nodejs", "GeoServices", "PassKit", "pip", "com.small.app.tiny"] {
            try make("Library/Caches/\(n)/data", mb: n.contains("tiny") ? 0.01 : 2)
        }
        try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.link.app.x"), withDestinationURL: home.appendingPathComponent("Library/Caches/GeoServices"))
        func names(_ r: ScanResult) -> Set<String> { Set(r.items.map { $0.url.path.replacingOccurrences(of: home.path + "/Library/Caches/", with: "") }) }
        var r = c.scanCaches()
        check(names(r) == ["com.spotify.client", "com.spotify.client.helper", "Discord", "Google/Chrome", "pip"], "only known, non-Apple, non-Claude, non-Sophos caches: \(names(r).sorted())")
        check(r.items.first { $0.owner == "com.google.Chrome" }?.title == "Google Chrome", "shows friendly app names")
        open.ids = ["com.spotify.client", "com.google.chrome"]; open.names = ["spotify", "google chrome"]
        r = c.scanCaches()
        check(names(r) == ["Discord", "pip"] && r.skippedOpen.contains("Google Chrome"), "open apps are left out, and listed as left out")
        open = OpenApps(files: [home.path + "/Library/Caches/pip/data"])
        check(!names(c.scanCaches()).contains("pip"), "a cache with an open file is left out")

        print("Moving")
        open = OpenApps()
        let scanned = c.scanCaches().items
        open.ids = ["com.spotify.client"]
        var m = c.move(scanned)
        check(there("Library/Caches/com.spotify.client/data"), "app opened after the scan: its cache stays")
        check(m.moved.count == 3 && !there("Library/Caches/pip") && !there("Library/Caches/Discord"), "the rest moved")
        check(try fm.contentsOfDirectory(atPath: bin.path).count == 3, "moved items are in the Bin, not deleted")
        check(there("Library/Caches/com.apple.Safari/data") && there("Library/Caches/claude-cli-nodejs/data"), "protected caches untouched")
        open = OpenApps()
        func fake(_ p: String, _ k: JunkKind, _ owner: String) -> JunkItem { JunkItem(url: home.appendingPathComponent(p), title: p, detail: "", bytes: 1, kind: k, owner: owner) }
        try make("Documents/essay.txt", mb: 0.1); try make("Library/Containers/com.x.y/project", mb: 0.1)
        m = c.move([fake("Library/Caches/com.apple.Safari", .cache, "x"), fake("Documents/essay.txt", .cache, "x"), fake("Library/Caches/../../Documents/essay.txt", .cache, "x"),
                    fake("Library/Containers/com.x.y", .leftover, "com.x.y"), fake("Library/Containers/com.x.y/project", .bigFile, "x"),
                    JunkItem(url: URL(fileURLWithPath: "/etc/hosts"), title: "hosts", detail: "", bytes: 1, kind: .bigFile, owner: "hosts")])
        check(m.moved.isEmpty && m.skipped.count == 6 && there("Documents/essay.txt"), "refuses anything in the wrong place, even if asked")

        print("Logs")
        try make("Library/Logs/Discord/a.log"); try make("Library/Logs/Claude/a.log"); try make("Library/Logs/DiagnosticReports/a.ips"); try make("Library/Logs/Sophos Anti-Virus/a.log")
        check(c.scanLogs().items.map(\.title) == ["Discord"], "only known app logs")

        print("Leftovers")
        try make("Library/Application Support/com.gone.app/save", date: old)
        try make("Library/Preferences/com.gone.app.plist", mb: 0.01, date: old)
        try make("Library/Preferences/com.recent.app.plist", mb: 0.01)
        try make("Library/Application Support/com.spotify.other/x", date: old)
        try make("Library/Application Support/com.vendorx.tool/x", date: old)
        try make("Library/Application Support/com.hidden.game/x", date: old)
        try make("Library/Application Support/minecraft/x", date: old)
        try make("Library/Application Support/com.apple.foo/x", date: old)
        try make("Library/Application Support/com.anthropic.foo/x", date: old)
        try make("Library/Containers/com.gone.app/x", date: old)
        for n in ["studio.mismatch.wbwwb", "net.java.openjdk.java", "com.segment.storage.oai", "gg.essential.mod", "org.someone.rocketpaint"] {
            try make("Library/Preferences/\(n).plist", mb: 0.01, date: old)
        }
        try make("Library/HTTPStorages/com.gone.app.binarycookies", mb: 0.01, date: old)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: home.appendingPathComponent("Library/Application Support/com.gone.app").path)
        r = c.scanLeftovers()
        check(r.items.count == 3 && r.items.allSatisfy { $0.owner == "com.gone.app" }, "only the deleted app's files: \(r.items.map(\.detail))")
        check(!r.items.contains { $0.url.path.contains("/Containers/") }, "app containers are never offered")
        installed.append(AppInfo(id: "com.gone.app", name: "Gone", path: ""))
        check(c.move(r.items).moved.isEmpty, "app reinstalled after the scan: its files stay")
        installed = []
        check(c.scanLeftovers().items.isEmpty && c.scanLeftovers().problem != nil, "no app list, no guesses")
        installed = apps
        check(c.move(r.items).moved.count == 3, "ticked leftovers move")

        print("Big files")
        try make("Movies/film.mp4", mb: 60); try make("Movies/small.mp4", mb: 5); try make("Library/big.bin", mb: 60); try make(".hidden/big.bin", mb: 60)
        try make("My-Backups/db.tar", mb: 60)
        try make("Library/Application Support/local.systemcleaner/keep.txt")
        try "  My-Backups \n\n".write(to: home.appendingPathComponent("Library/Application Support/local.systemcleaner/keep.txt"), atomically: true, encoding: .utf8)
        Cleaner.extraWords = Cleaner.keepWords(in: home)
        check(Cleaner.extraWords == ["my-backups"], "reads your own keep list")
        try make("Desktop/Thing.app/Contents/big", mb: 60)
        r = c.scanBigFiles(minimum: 50_000_000)
        check(r.items.map(\.title) == ["film.mp4"], "finds the film only: \(r.items.map(\.title))")
        open.files = [home.path + "/Movies/film.mp4"]
        check(c.move(r.items).moved.isEmpty, "a file in use stays")
        open = OpenApps()
        check(c.move(r.items).moved.count == 1 && !there("Movies/film.mp4"), "moves when closed")

        print("Installers")
        try make("Downloads/Old.dmg"); try make("Downloads/Older.pkg"); try make("Downloads/New.dmg"); try make("Downloads/photo.jpg"); try make("Downloads/Claude.dmg"); try make("Desktop/Other.dmg")
        func age(_ n: String) throws {      // the "date added" is what counts
            var t = timespec(tv_sec: Int(old.timeIntervalSince1970), tv_nsec: 0)
            var a = attrlist(); a.bitmapcount = u_short(ATTR_BIT_MAP_COUNT); a.commonattr = attrgroup_t(ATTR_CMN_ADDEDTIME)
            _ = setattrlist(home.appendingPathComponent("Downloads/\(n)").path, &a, &t, MemoryLayout<timespec>.size, 0)
        }
        for n in ["Old.dmg", "Older.pkg", "photo.jpg", "Claude.dmg"] { try age(n) }
        r = c.scanInstallers()
        check(Set(r.items.map(\.title)) == ["Old.dmg", "Older.pkg"], "only installers over 30 days old: \(r.items.map(\.title).sorted())")
        open.names = ["old", "downloads"]
        check(c.scanInstallers().items.count == 2, "an open app with the same name does not hide its old installer")
        open.names = []
        open.files = [home.path + "/Downloads/Old.dmg"]
        check(c.scanInstallers().items.map(\.title) == ["Older.pkg"] && c.move(r.items).moved.map(\.title) == ["Older.pkg"], "an opened installer stays")
        open = OpenApps()
        check(c.move([fake("Desktop/Other.dmg", .installer, "x"), fake("Downloads/photo.jpg", .installer, "x")]).moved.isEmpty, "nothing else counts as an installer")

        print("Developer files")
        try make("Library/Developer/Xcode/DerivedData/App/x"); try make("Library/Developer/Xcode/Archives/x"); try make(".npm/_cacache/x"); try make(".npm/keep"); try make(".gradle/caches/x"); try make(".gradle/gradle.properties")
        try make(".cache/huggingface/model"); try make(".ollama/model")
        r = c.scanDeveloper()
        check(Set(r.items.map(\.owner)) == ["Library/Developer/Xcode/DerivedData", ".npm/_cacache", ".gradle/caches"], "only the three known folders")
        open.programs = ["node", "xcode"]
        check(c.scanDeveloper().items.map(\.title) == ["Gradle downloads"] && c.scanDeveloper().skippedOpen.count == 2, "left out while Xcode or Node runs")
        check(c.move(r.items).moved.map(\.title) == ["Gradle downloads"], "started after the scan: they stay")
        open = OpenApps()
        check(c.move([fake("Library/Developer/Xcode/Archives", .build, "x"), fake(".ollama", .download, "x"), fake(".npm", .download, "x"), fake("Library/Developer/Xcode/DerivedData", .cache, "x")]).moved.isEmpty, "refuses other developer folders and AI models")
        check(c.move(r.items).moved.count == 2 && there(".npm/keep") && there(".gradle/gradle.properties") && there(".ollama/model"), "moves the rest, settings stay")

        print("Linked folders")
        try make("Secret/data"); try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Caches/com.trick.app"), withDestinationURL: home.appendingPathComponent("Secret"))
        check(c.move([fake("Library/Caches/com.trick.app/data", .cache, "x"), fake("Library/Caches/com.trick.app", .cache, "x")]).moved.isEmpty && there("Secret/data"), "never follows a link")

        print("The four cleanups")
        let levels = Cleanup.allCases
        check(levels.map(\.rawValue) == ["Quick", "Normal", "Deep", "MAX"], "four cleanups, in order")
        check(zip(levels, levels.dropFirst()).allSatisfy { Set($0.steps).isStrictSubset(of: Set($1.steps)) }, "each one does more than the one before")
        check(Cleanup.max.steps == CleanStep.allCases, "MAX looks everywhere")
        check(Set(CleanStep.allCases.filter(\.youChoose)) == [.leftovers, .big], "leftovers and big files are never ticked for you")
        check(levels.filter(\.endsAtMemory) == [.deep, .max], "only Deep and MAX end at the Memory screen")
        open.files = []; open.programs = []
        try make("Library/Caches/com.spotify.client/again", mb: 2); try make("Library/Logs/Discord/again.log", mb: 1); try make("Downloads/Again.dmg"); try age("Again.dmg")
        try make(".npm/_cacache/again", mb: 2); try make("Movies/again.mp4", mb: 101)
        func finds(_ l: Cleanup) -> [String] { l.steps.map { "\($0.rawValue) \($0.scan(c).items.count)" } }
        let max = Cleanup.max.steps.map { $0.scan(c).items }
        check(max[0].contains { $0.owner == "com.spotify.client" } && max[1].count == 1 && max[2].contains { $0.title == "Again.dmg" } && max[3].contains { $0.title == "npm downloads" } && max[5].map(\.title) == ["again.mp4"], "every part of MAX finds its own kind: \(finds(.max))")
        check(there("Movies/again.mp4") && there("Downloads/Again.dmg") && there(".npm/_cacache/again"), "looking moves nothing")

        try await memoryTests(home.appendingPathComponent("tabs"))

        print("Gauges")
        let mem = readMemory(), cpu = ProcessorMeter(); _ = cpu.read(); try await Task.sleep(nanoseconds: 500_000_000)
        let load = cpu.read() ?? -1, disk = readDisk()
        check(mem.used > 500_000_000 && mem.used <= mem.total, "memory \(ramText(mem.used)) of \(ramText(mem.total))")
        check(load >= 0 && load <= 1, "processor \(Int(load * 100))%")
        check(disk.free > 0 && disk.free < disk.total, "disk \(sizeText(disk.free)) free of \(sizeText(disk.total))")
        print(failed == 0 ? "ALL TESTS PASSED" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }

    /// A pretend browser and pretend apps. No real app is touched.
    final class Pretend {
        var tabs: [String], read: TabRead?, quits = true, opens = true, single = true
        var restored: [String]?          // what comes back by itself after a restart
        var refuses: Set<String> = []    // addresses that never open
        var log: [String] = [], running = true, savedAtQuit: TabStore.Saved?
        let store: TabStore
        init(_ tabs: [String], _ store: TabStore) { self.tabs = tabs; self.store = store }
        var control: AppControl {
            AppControl(quit: { row in self.log.append("quit \(row.name)"); self.savedAtQuit = self.store.load(); if self.quits { self.running = false }; return self.quits },
                       open: { _, _, restore in self.log.append("open \(restore)"); if self.opens { self.running = true; self.tabs = self.restored ?? self.tabs }; return self.opens },
                       readTabs: { _ in self.read ?? (self.running ? .tabs(self.tabs) : .failed) },
                       openTabs: { _, urls in self.log.append("tabs \(urls.count)"); let ok = urls.filter { !self.refuses.contains($0) }; self.tabs += ok; return ok },
                       wait: { _ in },
                       onlyCopy: { _ in self.single },
                       stop: { p in self.log.append("stop \(p.map(\.pid))"); return self.quits ? .stopped : .didNotStop },
                       handOver: { o in self.log.append("hand over \(o)"); return self.opens })
        }
    }

    static func memoryTests(_ folder: URL) async throws {
        print("Memory")
        let gb: UInt64 = 1 << 30, mb: UInt64 = 1 << 20
        let top = "Processes: 3\n\nPID    MEM   CMPRS COMMAND\n13739  757M+ 664M  Google Chrome He\n949    512M  418M- Sophos Detection\n12     3600K 0B    top\n0      1G    0B    kernel_task\nbad line\n"
        let p = parseTop(top)
        check(p.map(\.pid) == [13739, 949, 12] && p[0].bytes == 757 * mb && p[0].squeezed == 664 * mb && p[0].name == "Google Chrome He" && p[2].bytes == 3600 << 10, "reads the list of programs")
        check([1, 2, 4].map { Verdict(level: $0) } == [.fine, .tight, .struggling], "the verdict follows the pressure reading")

        func app(_ pid: pid_t, _ name: String, _ id: String) -> OpenApp { OpenApp(pid: pid, name: name, icon: nil, bundleID: id, url: URL(fileURLWithPath: "/Applications/\(name).app")) }
        func prog(_ pid: pid_t, _ owner: pid_t, _ m: UInt64, _ c: UInt64, _ path: String) -> Program { Program(pid: pid, owner: owner, bytes: m * mb, squeezed: c * mb, name: (path as NSString).lastPathComponent, path: path) }
        let apps = [app(1, "Google Chrome", "com.google.Chrome"), app(2, "Finder", "com.apple.finder"), app(3, "Safari", "com.apple.Safari"), app(4, "Claude", "com.anthropic.claudefordesktop"), app(5, "Sophos Home", "com.sophos.home"), app(6, "Notes", "com.apple.Notes")]
        let programs = [prog(1, 1, 200, 100, "/Applications/Google Chrome.app/x/Google Chrome"), prog(11, 1, 800, 600, "/Applications/Google Chrome.app/x/Helper"), prog(2, 2, 280, 270, "/System/Library/CoreServices/Finder.app/x/Finder"),
                        prog(3, 3, 90, 0, "/Applications/Safari.app/x/Safari"), prog(4, 4, 700, 0, "/Applications/Claude.app/x/Claude"), prog(41, 41, 100, 0, "/Users/x/claude"), prog(5, 5, 20, 0, "/Applications/Sophos/Sophos Home.app/x/Sophos Home"),
                        prog(50, 50, 512, 400, "/Library/Sophos Anti-Virus/Sophos Detection"), prog(6, 6, 250, 0, "/System/Applications/Notes.app/x/Notes"), prog(60, 60, 395, 194, "/System/Library/x/WindowServer"), prog(61, 61, 30, 0, "/usr/libexec/small")]
        let rows = MemoryRules.rows(programs, apps, ratio: 0.5)
        func row(_ n: String) -> MemoryRow? { rows.first { $0.name == n } }
        check(row("Google Chrome")?.bytes == 1000 * mb && row("Google Chrome")?.real == 650 * mb, "helpers count with their app, and squeezed memory counts for less")
        check(row("Claude")?.bytes == 800 * mb && row("Claude")?.note != nil, "Claude's own helper counts with Claude, with a warning")
        check(row("Sophos")?.locked != nil && row("Sophos")?.choices == [] && row("Sophos Home") == nil && row("WindowServer")?.locked != nil && row("small") == nil, "Sophos and macOS parts are shown but cannot be picked")
        check(row("Finder")?.choices == [.keep, .restart] && row("Safari")?.choices == [.keep, .close] && row("Notes")?.choices == AppChoice.allCases, "Finder is never closed, and Safari never risks its tabs")
        check(MemoryRules.choices(apps[5], 48 * mb) == [.keep, .close] && MemoryRules.choices(apps[1], 100 * mb) == [.keep], "Restart is not offered for small apps")
        check(rows.map(\.bytes) == rows.map(\.bytes).sorted(by: >), "biggest first")
        for m in [MemoryReading(used: 6 * gb, cached: gb, total: 8 * gb), MemoryReading(used: 100 * mb, cached: 9 * gb, total: 8 * gb), MemoryReading(used: 9 * gb, cached: 0, total: 8 * gb)] {
            let q = MemoryRules.parts(m, programs, apps)
            check(q.apps + q.other + q.sophos + q.system + q.core + q.saved + q.free == m.total, "the parts add up to all of the memory")
        }
        check(MemoryReading(used: 6 * gb, cached: gb, total: 8 * gb).free == gb && MemoryReading(used: 6 * gb, cached: 3 * gb, total: 8 * gb).free == 0, "free memory is what is neither used nor saved")
        let squeezed = programs.reduce(0) { $0 + $1.squeezed }
        let half = MemoryReading(used: 6 * gb, cached: gb, total: 8 * gb, squeeze: 0.5, squeezed: squeezed / 4)
        check(abs(MemoryRules.ratio(half, programs) - 0.25) < 0.001 && MemoryRules.ratio(MemoryReading(squeeze: 0.5), programs) == 0.5, "squeezed memory that moved to the disk takes no room")
        let exact = MemoryRules.parts(MemoryReading(used: 6 * gb, cached: gb, total: 8 * gb, squeeze: 0.5), programs + [prog(65, 65, 40, 0, "/Users/x/.local/bin/uv")], apps)
        check(exact.sophos == 332 * mb && exact.system == 328 * mb && exact.other == 40 * mb && exact.saved == gb && exact.free == gb, "Sophos, macOS and other programs are counted apart")
        do {
        }

        let store = TabStore(folder: folder), chrome = row("Google Chrome")!, notes = row("Notes")!
        let tabs = ["https://a.com/", "https://a.com/", "https://b.com/page?x=1", "chrome://newtab/"], real = Array(tabs.prefix(3))
        func start(_ t: [String] = tabs) -> (Pretend, MemoryCleaner) { store.clear(); let x = Pretend(t, store); return (x, MemoryCleaner(control: x.control, store: store)) }

        var (x, c) = start()
        var res = await c.run(chrome, .keep)
        check(x.log.isEmpty && res != .closed, "Keep does nothing")
        for locked in ["Sophos", "WindowServer"] { res = await c.run(row(locked)!, .close); check(x.log.isEmpty, "\(locked) is never closed, even if asked") }
        res = await c.run(row("Finder")!, .close); check(x.log.isEmpty, "Finder is never closed, even if asked")
        res = await c.run(row("Safari")!, .restart); check(x.log.isEmpty, "Safari is never restarted, even if asked")
        res = await c.run(notes, .restart); check(res == .restarted && x.log == ["quit Notes", "open false"] && store.load() == nil, "an app restarts")
        res = await c.run(notes, .close); check(res == .closed && x.log.last == "quit Notes", "an app closes")

        (x, c) = start(); x.read = .failed
        res = await c.run(chrome, .restart); check(res == .notTouched(MemoryCleaner.cannotRead) && x.log.isEmpty, "tabs unreadable: Chrome is not touched")
        x.read = .privateWindow
        res = await c.run(chrome, .restart); check(res == .notTouched(MemoryCleaner.privateOpen) && x.log.isEmpty, "private window open: Chrome is not touched")
        (x, c) = start(); x.quits = false
        res = await c.run(chrome, .restart); check(res == .stayedOpen && x.log == ["quit Google Chrome"] && store.load()?.tabs == real, "Chrome refuses to quit: not reported as freed, and the list is kept in case it closes later")
        x.quits = true
        res = await c.run(chrome, .restart); check(res == .restarted && store.load() == nil, "trying again works, because all those tabs are still open")

        (x, c) = start()
        res = await c.run(chrome, .restart)
        check(res == .restarted && x.savedAtQuit?.tabs == real && store.load() == nil, "tabs are saved before Chrome quits, and the list goes once all are back")
        check(x.log == ["quit Google Chrome", "open true"], "nothing is opened twice")
        (x, c) = start(); x.restored = ["https://a.com/"]
        res = await c.run(chrome, .restart)
        check(res == .restarted && x.log.last == "tabs 2" && x.tabs.sorted() == real.sorted() && store.load() == nil, "missing tabs are opened, also a second tab with the same address")
        (x, c) = start(); x.restored = []; x.refuses = ["https://b.com/page?x=1"]
        res = await c.run(chrome, .restart)
        check(res == .tabsMissing(1) && store.load()?.tabs == ["https://b.com/page?x=1"], "a tab that will not open is kept in the list, without the ones that are back")
        res = await c.run(chrome, .restart); check(res != .restarted && x.log.filter { $0.hasPrefix("quit") }.count == 1, "a waiting list is never overwritten")
        x.refuses = []
        res = await c.bringBackSaved(); check(res == .restarted && store.load() == nil, "Bring back my tabs opens the rest, then the list goes")
        (x, c) = start(); x.opens = false
        res = await c.run(chrome, .restart); check(res == .didNotReopen && store.load()?.tabs == real, "Chrome does not open again: the list is kept")
        (x, c) = start(["chrome://newtab/"])
        res = await c.run(chrome, .restart); check(res == .restarted && x.log == ["quit Google Chrome", "open false"], "only an empty tab: a plain restart")

        func helper(_ pid: pid_t, _ path: String, _ mine: Bool = true) -> Program { var p = prog(pid, pid, 20, 0, path); p.mine = mine; return p }
        let idle = [helper(200, "/usr/libexec/duetexpertd"), helper(201, "/System/Library/x/BatteriesAvocadoWidgetExtension"), helper(202, "/usr/libexec/duetexpertd", false), helper(203, "/Users/x/duetexpertd"), helper(204, "/Users/x/MyWidgetExtension")]
        (x, c) = start()
        let rested = await c.restHelpers(programs + idle)
        check(rested.count == 2 && rested.all && x.log == ["stop [200, 201]"], "only idle macOS helpers of your own account restart, never an app, Sophos or your own programs")
        check(["WindowServer", "loginwindow", "Finder", "Dock", "ControlCenter", "tccd", "trustd", "akd", "cloudd", "imagent", "coreaudiod", "accountsd", "corespeechd", "assistantd"].allSatisfy { !MemoryRules.helpers.contains($0) }, "important macOS programs are not in the helper list")
        (x, c) = start()
        let none = await c.restHelpers(programs); check(none.count == 0 && x.log.isEmpty, "no idle helpers: nothing is stopped")

        let claudeTool = "/Users/x/Library/Application Support/Claude/uv-runtime/python3.14"      // the real place, so only its command names the tool
        var blender = prog(71, 70, 60, 0, claudeTool); blender.command = "/Users/x/Claude Extensions/ant.dir.gh.blender.blender-mcp/.venv/bin/python blender-mcp"
        let extra = MemoryRules.rows(programs.map { var p = $0; p.mine = ![50, 60].contains(p.pid); return p } + [prog(70, 70, 80, 0, "/Users/x/.local/bin/uv"), blender, prog(80, 80, 112, 0, "/System/Library/CoreServices/loginwindow.app/x/loginwindow"),
            { var p = prog(90, 90, 300, 0, "/usr/libexec/rootthing"); p.mine = false; return p }(), prog(95, 95, 300, 0, "/System/Library/x/siriactionsd"), prog(99, 99, 400, 0, "/Users/x/Applications/SystemCleaner")], apps, ratio: 0.5, me: 99)
        func e(_ n: String) -> MemoryRow? { extra.first { $0.name == n } }
        check(e("uv")?.override == .stop && e("uv")?.note == "Runs Claude's Blender tool" && e("uv")?.bytes == 140 * mb, "uv is explained, and may be stopped")
        check(e("Sophos")?.override == .quitSophos && e("WindowServer")?.override == .logOut && e("loginwindow")?.override == .logOut, "WindowServer and loginwindow are never stopped directly")
        check(e("rootthing")?.override == .restartMac && e("siriactionsd")?.override == .stop, "only programs of your own account can be stopped")
        check(e("SystemCleaner") == nil, "System Cleaner never offers to stop itself")
        check(extra.filter { $0.locked == nil }.allSatisfy { $0.override == nil && MemoryRules.overrideQuestion($0) == nil }, "normal apps have no override")
        check(extra.filter { $0.locked != nil }.allSatisfy { ($0.note ?? "").isEmpty == false && (MemoryRules.overrideQuestion($0)?.lines.count ?? 0) >= 2 }, "every override has a warning")
        (x, c) = start()
        res = await c.override(e("uv")!); check(res == .stopped && x.log == ["stop [70, 71]"], "an override stops only that program and its parts")
        res = await c.override(e("Sophos")!); check(res == .sophosQuit && x.log.last == "stop [5]", "Sophos: quits the Sophos Home app only")
        res = await c.override(e("WindowServer")!); check(res == .handedOver && x.log.last == "hand over logOut", "WindowServer: the normal log out")
        x.quits = false
        res = await c.override(e("uv")!); check(res == .didNotStop, "a program that does not stop is reported, not forced")
        check(Override.logOut.eventCode == "logo" && Override.restartMac.eventCode == "rrst" && Override.stop.eventCode == nil, "log out and restart use the codes that ask first")
        let odd = MemoryRules.rows([prog(70, 70, 120, 0, "/Users/x/.local/bin/uv"), blender, prog(72, 72, 150, 0, "/Users/x/.local/bin/uv"), prog(73, 73, 150, 0, "/Users/x/.local/bin/uv"),
                                    prog(74, 74, 200, 0, "/usr/local/bin/node"), prog(75, 75, 300, 0, ""), prog(76, 76, 130, 0, "/opt/a/java"), prog(77, 77, 140, 0, "/opt/b/java")], [], ratio: 0.5, me: 1)
        let uvs = odd.filter { $0.name == "uv" }
        check(uvs.count == 2 && uvs.map { Set($0.programs.map(\.pid)) }.contains([70, 71]) && odd.filter { $0.name == "java" }.count == 2, "programs that only share a name are kept apart")
        check(uvs.first { $0.programs.count == 2 && $0.bytes == 300 * mb }.flatMap(MemoryRules.overrideQuestion)?.lines.last?.hasPrefix("2 copies") == true, "the warning says when several copies quit")
        check(odd.first { $0.name == "node" }.map { !$0.system && $0.locked == "Left alone" } == true, "/usr/local is not part of macOS")
        check(odd.first { $0.id == 75 }.map { $0.override == nil } == true, "a program macOS cannot name cannot be quit")
        var beta = app(9, "Chrome Beta", "com.google.Chrome.beta"); beta.opensWebPages = true
        check(MemoryRules.choices(beta, gb) == [.keep, .close], "a browser it does not know is never restarted")
        (x, c) = start(); x.single = false
        res = await c.run(chrome, .restart); check(x.log.isEmpty && res != .restarted, "two copies of Chrome: not touched")
        let old = TabStore.Saved(browser: chrome.bundleID, name: "Google Chrome", path: "/x", tabs: ["https://docs.com/a"])
        (x, c) = start(["https://docs.com/b"]); _ = store.save(old)
        res = await c.run(chrome, .restart); check(store.load() == old && x.log.isEmpty, "another page of the same site does not hide a lost tab")
        res = await c.bringBackSaved(); check(res == .restarted && x.tabs == ["https://docs.com/b", "https://docs.com/a"] && store.load() == nil, "the lost tab comes back")
        (x, c) = start(); _ = store.save(old); x.read = .privateWindow
        res = await c.bringBackSaved(); check(res == .tabsUnread && store.load() == old && !x.log.contains { $0.hasPrefix("tabs") }, "private window open: nothing is opened twice, and the list is kept")
        (x, c) = start()
        let count = x.log.count
        res = await c.override(chrome); check(x.log.count == count, "Chrome cannot be overridden")

        // The real stop, on two programs this test starts itself.
        let one = Process(), two = Process()
        for p in [one, two] { p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["60"]; try p.run() }
        let ended = await AppControl.real.stop([Program(pid: one.processIdentifier, owner: 0, bytes: 1, squeezed: 0, name: "sleep", path: "/bin/sleep")])
        let again = await AppControl.real.stop([Program(pid: one.processIdentifier, owner: 0, bytes: 1, squeezed: 0, name: "sleep", path: "/bin/sleep")])
        check(again != .stopped, "a program that was already gone is not reported as quit")
        check(ended == .stopped && two.isRunning, "a real program stops, and one next to it does not")
        _ = await AppControl.real.stop([Program(pid: two.processIdentifier, owner: 0, bytes: 1, squeezed: 0, name: "other", path: "/bin/other")])
        check(two.isRunning, "a program whose number now belongs to something else is left alone")
        let own = await AppControl.real.stop([Program(pid: ProcessInfo.processInfo.processIdentifier, owner: 0, bytes: 1, squeezed: 0, name: "me", path: "x")])
        check(own != .stopped, "it never stops itself"); two.terminate()

        check(Tabs.missing(["https://a.com/in"], ["https://a.com/home"]) == [] && Tabs.missing(["https://a.com"], ["chrome://newtab/"]) == ["https://a.com"], "a moved page counts as back, an empty tab does not")
        check(Tabs.parse("W normal\nT https://a.com\nEND\n") == .tabs(["https://a.com"]) && Tabs.parse("W normal\nT x") == .failed && Tabs.parse("W incognito\nEND") == .privateWindow && Tabs.parse("") == .failed, "a tab list that was cut short is never trusted")
        check(store.save(.init(browser: "b", name: "n", path: "/x", tabs: ["t"])), "the list can be saved")
        let mode = (try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int) ?? 0
        check(mode == 0o600, "only you can read the saved list"); store.clear()

        let live = MemoryRules.rows(readPrograms(), [], ratio: readMemory().squeeze)
        check(!live.isEmpty && live.allSatisfy { $0.locked != nil }, "reads the real programs on this Mac: \(live.prefix(3).map { "\($0.name) \(ramText($0.bytes))" }.joined(separator: ", "))")
    }

    static func lookOnly() {
        let c = Cleaner()
        func show(_ t: String, _ r: ScanResult) {
            print("== \(t): \(r.items.count) items, \(sizeText(r.items.reduce(0) { $0 + $1.bytes })). Open: \(r.skippedOpen). Unreadable: \(r.unreadable) \(r.problem ?? "")")
            for i in r.items.prefix(25) { print("  ", sizeText(i.bytes), "|", i.title, "|", i.detail) }
        }
        print("apps:", c.installedApps().count)
        show("Caches", c.scanCaches()); show("Logs", c.scanLogs()); show("Leftovers", c.scanLeftovers()); show("Installers", c.scanInstallers()); show("Developer", c.scanDeveloper())
        if CommandLine.arguments.contains("big") { show("Big files", c.scanBigFiles(minimum: 100_000_000)) }
    }
}
