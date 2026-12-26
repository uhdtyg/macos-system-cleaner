// The window: Cockpit style. All cleaning rules live in CleanerCore.swift.
import AppKit
import Combine
import SwiftUI

// MARK: - Look

extension Color {
    init(_ hex: UInt32) { self.init(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
    static let ground = Color(0x060708), ink = Color(0xF4F6F8), dim = Color(0xA3ABB6), line = Color(0x2A2F36), track = Color(0x22272E)
    static let good = Color(0x45D48F), warn = Color(0xFFBC57), bad = Color(0xFF7A6E)
}

extension Font {
    static func big(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold).width(.condensed) }
}

struct CockpitButton: ButtonStyle {
    enum Kind { case main, plain, danger }
    var kind = Kind.main
    var small = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let tint: Color = kind == .danger ? .bad : .ink
        configuration.label
            .font(.system(size: small ? 13 : 15, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, small ? 14 : 22)
            .frame(minHeight: small ? 34 : 44)
            .foregroundStyle(kind == .main ? Color.ground : tint)
            .background(kind == .main ? Color.ink : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(kind == .main ? Color.clear : tint.opacity(0.5)))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
    }
}

struct TickBox: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(configuration.isOn ? Color.ink : Color.clear)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(configuration.isOn ? Color.ink : Color.dim, lineWidth: 1.5))
                    .overlay { if configuration.isOn { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.ground) } }
                    .frame(width: 20, height: 20)
                configuration.label
            }
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "ticked" : "not ticked")
    }
}

// MARK: - State

enum Screen: String, CaseIterable, Identifiable {
    case home = "Home", memory = "Memory", caches = "Caches", developer = "Developer", big = "Big files", leftovers = "Leftovers", bin = "Bin"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "gauge.with.needle"
        case .memory: return "memorychip"
        case .caches: return "square.3.layers.3d"
        case .developer: return "chevron.left.forwardslash.chevron.right"
        case .big: return "doc"
        case .leftovers: return "square.dashed"
        case .bin: return "trash"
        }
    }
}

struct ListState {
    var result: ScanResult?
    var picked: Set<URL> = []
    var scanning = false
    var message: String?
    var token = UUID()
    var pickedItems: [JunkItem] { (result?.items ?? []).filter { picked.contains($0.id) } }
}

struct Group: Identifiable {
    let step: CleanStep
    let items: [JunkItem]
    var name: String { step.rawValue }
    var id: String { name }
}

struct Ask {
    let title: String
    let lines: [String]
    let button: String
    var danger = false
    let run: () -> Void
}

enum CleanStage { case idle, scanning, review, working(String), done(MoveResult) }

enum MemoryStage { case idle, working(String), done(MemoryOutcome) }

struct MemoryOutcome {
    struct Line { let name: String, text: String, good: Bool }
    let id = UUID()
    let before: UInt64, after: UInt64
    var lines: [Line]
    var minuteLater: UInt64?
    var free: (before: UInt64, after: UInt64)?       // after Clean memory, not after an override
    var freed: UInt64 { let now = minuteLater ?? after; return before > now ? before - now : 0 }
}

@MainActor
final class Model: ObservableObject {
    @Published var screen = Screen.home
    @Published var memory = MemoryReading()
    @Published var processor = 0.0
    @Published var disk: (free: Int64, total: Int64) = (0, 1)
    @Published var lists: [Screen: ListState] = [:]
    @Published var minimum: Int64 = 100_000_000
    @Published var ask: Ask?
    @Published var busy = false {
        didSet {
            Self.working = busy
            if !busy, Self.quitWhenDone { DispatchQueue.main.async { NSApp.terminate(nil) } }
        }
    }
    /// Quitting in the middle could leave a closed app closed, so quitting waits for the work to end.
    static var working = false, quitWhenDone = false
    private var unseen = false       // a memory result that came while you were on another screen
    @Published var verdict = Verdict.fine
    @Published var rows: [MemoryRow] = []
    @Published var parts = MemoryParts()
    @Published var choices: [pid_t: AppChoice] = [:]
    @Published var memoryStage = MemoryStage.idle
    @Published var memoryNote: String?
    @Published var waitingTabs: TabStore.Saved?
    @Published var captions = false       // Chrome is turning speech into text
    private var reading = false, lastRead = Date.distantPast
    private let memoryCleaner = MemoryCleaner()
    @Published var binNote: String?
    @Published var binCount: Int?

    // The four cleanups
    @Published var cleanup = Cleanup.normal
    @Published var cannotRead: [String] = []
    @Published var stage = CleanStage.idle
    @Published var step = 0
    @Published var groups: [Group] = []
    @Published var leftOut: [String] = []
    @Published var picked: Set<URL> = []
    @Published var shown: Set<String> = []
    /// The list appears where the clean button was, so an extra click there must not tick anything.
    @Published var reviewReady = false
    private var cleanToken = UUID()

    let cleaner = Cleaner()
    private let meter = ProcessorMeter()

    init() {
        waitingTabs = memoryCleaner.store.load()
        _ = meter.read()
        Thread.sleep(forTimeInterval: 0.2)     // the processor gauge needs a moment to compare against
        refreshGauges()
    }

    var memoryShare: Double { Double(memory.used) / Double(max(memory.total, 1)) }
    var diskShare: Double { disk.total > 0 ? 1 - Double(disk.free) / Double(disk.total) : 0 }

    func refreshGauges() {
        memory = readMemory()
        if let p = meter.read() { processor = p }
        disk = readDisk()
        verdict = Verdict.read()
        if screen == .memory, !busy, Date().timeIntervalSince(lastRead) > 5 { refreshRows() }
    }

    private func openAppList() -> [OpenApp] {
        let me = ProcessInfo.processInfo.processIdentifier
        let web = Set(NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com")!).compactMap { Bundle(url: $0)?.bundleIdentifier })
        return NSWorkspace.shared.runningApplications.compactMap { a in
            let bundle = a.bundleIdentifier ?? ""
            let menuBar = a.activationPolicy == .accessory && !bundle.hasPrefix("com.apple")
            guard a.activationPolicy == .regular || menuBar, a.processIdentifier != me else { return nil }
            return OpenApp(pid: a.processIdentifier, name: a.localizedName ?? bundle, icon: a.icon, bundleID: bundle, url: a.bundleURL, opensWebPages: web.contains(bundle))
        }
    }

    private func refreshRows() {
        guard !reading else { return }
        reading = true
        let apps = openAppList()
        Task {
            let (fresh, parts, captions) = await Task.detached { () -> ([MemoryRow], MemoryParts, Bool) in
                let programs = readPrograms(), memory = readMemory()
                return (MemoryRules.rows(programs, apps, ratio: MemoryRules.ratio(memory, programs)), MemoryRules.parts(memory, programs, apps), runTool("/usr/bin/pgrep", ["-f", "SpeechRecognitionService"]).ok)
            }.value
            reading = false
            lastRead = Date()
            guard !busy, !fresh.isEmpty else { return }
            // Rows keep their place while you choose, so a click never lands on an app that just moved.
            let place = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            rows = fresh.enumerated().sorted { (place[$0.element.id] ?? 1000 + $0.offset) < (place[$1.element.id] ?? 1000 + $1.offset) }.map(\.element)
            self.parts = parts
            choices = choices.filter { c in rows.contains { $0.id == c.key && $0.choices.contains(c.value) } }
            self.captions = captions
        }
    }

    func open(_ s: Screen) {
        screen = s
        if s == .memory, !busy {
            rows = []; choices = [:]
            if !unseen { memoryNote = nil; memoryStage = .idle }
            unseen = false
            waitingTabs = memoryCleaner.store.load()
            refreshRows()
        }
        if s == .bin { countBin() }
        if [.caches, .developer, .big, .leftovers].contains(s), lists[s] == nil { scan(s) }
    }

    // MARK: One thing at a time

    func scan(_ s: Screen) {
        let token = UUID()
        var state = ListState()
        state.scanning = true
        state.token = token
        state.message = lists[s]?.message
        lists[s] = state
        let cleaner = cleaner, minimum = minimum
        Task {
            let found = await Task.detached { () -> ScanResult in
                switch s {
                case .caches: return Self.join(cleaner.scanCaches(), cleaner.scanLogs())
                case .developer: return Self.join(cleaner.scanInstallers(), cleaner.scanDeveloper())
                case .big: return cleaner.scanBigFiles(minimum: minimum)
                default: return cleaner.scanLeftovers()
                }
            }.value
            guard lists[s]?.token == token else { return }     // a newer scan has started
            lists[s]?.result = found
            lists[s]?.scanning = false
        }
    }

    nonisolated static func join(_ a: ScanResult, _ b: ScanResult) -> ScanResult {
        var r = a
        r.items = (a.items + b.items).sorted { $0.bytes > $1.bytes }
        r.skippedOpen = a.skippedOpen + b.skippedOpen.filter { !a.skippedOpen.contains($0) }
        r.unreadable = a.unreadable + b.unreadable
        r.problem = a.problem ?? b.problem
        return r
    }

    func askToMove(_ s: Screen) {
        let items = lists[s]?.pickedItems ?? []
        guard !busy, !items.isEmpty else { return }
        var lines = ["That is \(sizeText(items.reduce(0) { $0 + $1.bytes })). Nothing is deleted for good, and you can put files back from the Bin."]
        if s == .big { lines.append("If a file is kept in iCloud, it leaves your other devices too.") }
        if s == .leftovers { lines.append("App data can hold game saves. Keep it if you might install the app again.") }
        ask = Ask(title: "Move \(count(items.count)) to the Bin?", lines: lines, button: "Move to Bin") { [weak self] in self?.move(items, from: s) }
    }

    private func move(_ items: [JunkItem], from s: Screen) {
        guard !busy else { return }
        busy = true
        let cleaner = cleaner
        Task {
            let r = await Task.detached { cleaner.move(items) }.value
            busy = false
            let gone = Set(r.moved.map(\.id))
            lists[s]?.result?.items.removeAll { gone.contains($0.id) }
            lists[s]?.picked.subtract(gone)
            var note = "Moved \(count(r.moved.count)) (\(sizeText(r.bytes))) to the Bin."
            if !r.skipped.isEmpty { note += " Skipped " + r.skipped.map { "\($0.name): \($0.why)" }.joined(separator: ", ") + "." }
            lists[s]?.message = note
            refreshGauges()
        }
    }

    func count(_ n: Int) -> String { n == 1 ? "1 item" : "\(n) items" }

    // MARK: Memory

    var jobs: [(row: MemoryRow, choice: AppChoice)] { rows.compactMap { r in choices[r.id].flatMap { $0 == .keep ? nil : (r, $0) } } }
    var jobsFree: UInt64 { jobs.reduce(0) { $0 + $1.row.real } }

    /// Looks at the browser tabs first, so the question can say exactly what will happen.
    func askToCleanMemory() {
        guard !busy else { return }
        if jobs.isEmpty { memoryNote = nil; return cleanMemory([]) }        // nothing closes, so there is nothing to ask
        busy = true
        memoryNote = nil
        Task {
            var tabs: [pid_t: Int] = [:]
            for job in jobs where job.choice == .restart && job.row.hasTabs {
                memoryStage = .working("Reading the tabs in \(job.row.name)…")
                let why: String
                switch await memoryCleaner.control.readTabs(job.row.bundleID) {
                case .tabs(let all): tabs[job.row.id] = all.filter { !Tabs.isBlank($0) }.count; continue
                case .privateWindow: why = MemoryCleaner.privateOpen
                case .failed: why = MemoryCleaner.cannotRead + ". You can allow it in System Settings, Privacy & Security, Automation"
                }
                choices[job.row.id] = .keep
                memoryNote = "\(job.row.name) is set back to Keep, because \(why)."
            }
            memoryStage = .idle
            busy = false
            let list = jobs
            if memoryNote != nil { unseen = screen != .memory }
            guard ask == nil else { return }
            if list.isEmpty { return cleanMemory([]) }        // the picked app is left alone, the rest is still cleaned
            ask = Ask(title: "Clean memory now?", lines: list.map { MemoryRules.warning($0.row, $0.choice, tabs: tabs[$0.row.id]) } + ["Save your work first. An app with unsaved work can still ask you, and then it stays open. After that, idle macOS helpers restart and saved files are cleared."],
                      button: "Clean memory") { self.cleanMemory(list) }
        }
    }

    private func cleanMemory(_ list: [(row: MemoryRow, choice: AppChoice)]) {
        guard !busy else { return }
        busy = true
        let start = readMemory()
        Task {
            var lines: [MemoryOutcome.Line] = []
            for job in list {
                memoryStage = .working(job.choice == .close ? "Closing \(job.row.name)…" : "Restarting \(job.row.name)…")
                let r = MemoryCleaner.describe(job.row.name, await memoryCleaner.run(job.row, job.choice))
                lines.append(.init(name: job.row.name, text: r.text, good: r.good))
            }
            memoryStage = .working("Restarting idle macOS helpers…")
            let programs = await Task.detached { readPrograms() }.value
            let helpers = await memoryCleaner.restHelpers(programs)
            if helpers.count > 0 { lines.append(.init(name: "macOS helpers", text: "\(helpers.count) idle helpers were restarted\(helpers.all ? "" : ", but some stayed on"). macOS opens them again when it needs them.", good: true)) }
            memoryStage = .working("Clearing saved files. Your Mac asks for your password…")
            let ok = await Task.detached { clearSavedFiles() }.value
            lines.append(.init(name: "Saved files", text: ok ? "Cleared. Your Mac fills them again as you use it." : "Not cleared, because the password was cancelled or macOS refused.", good: ok))
            await showOutcome(start.used, list, lines, freeBefore: start.free)
        }
    }

    /// The button on the Home screen.
    func cleanMemoryNow() {
        guard !busy else { return }
        open(.memory)
        askToCleanMemory()
    }

    /// The warning, and then the override itself.
    func askToOverride(_ row: MemoryRow) {
        guard !busy, let q = MemoryRules.overrideQuestion(row) else { return }
        ask = Ask(title: q.title, lines: q.lines, button: q.button, danger: true) { self.override(row) }
    }

    private func override(_ row: MemoryRow) {
        guard !busy else { return }
        busy = true
        let before = readMemory().used
        Task {
            let quits = row.override == .stop || row.override == .quitSophos
            if quits { memoryStage = .working("Quitting \(row.name)…") }
            let result = await memoryCleaner.override(row), r = MemoryCleaner.describe(row.name, result)
            if quits {
                await showOutcome(before, [], [.init(name: row.name, text: r.text, good: r.good)])
            } else {
                memoryNote = result == .handedOver ? nil : "\(row.name): \(r.text)"
                busy = false
            }
        }
    }

    /// How big each restarted app is now. An app that is gone is never shown as a success.
    private func withSizes(_ plain: [MemoryOutcome.Line], _ list: [(row: MemoryRow, choice: AppChoice)]) async -> [MemoryOutcome.Line] {
        guard list.contains(where: { $0.choice == .restart }) else { return plain }
        let apps = openAppList(), squeeze = readMemory().squeeze
        let fresh = await Task.detached { MemoryRules.rows(readPrograms(), apps, ratio: squeeze) }.value
        var lines = plain
        for (i, job) in list.enumerated() where plain[i].good && job.choice == .restart {
            let now = fresh.first { $0.bundleID == job.row.bundleID && $0.name == job.row.name }?.bytes
            lines[i] = .init(name: plain[i].name, text: plain[i].text + (now.map { " It used \(ramText(job.row.bytes)), now \(ramText($0))." } ?? " But it is not open now. Open it yourself."), good: now != nil)
        }
        return lines
    }

    private func showOutcome(_ before: UInt64, _ list: [(row: MemoryRow, choice: AppChoice)], _ plain: [MemoryOutcome.Line], freeBefore: UInt64? = nil) async {
        memoryStage = .working("Waiting for memory to settle…")
        await memoryCleaner.control.wait(10)
        let now = readMemory()
        let outcome = MemoryOutcome(before: before, after: now.used, lines: await withSizes(plain, list), free: freeBefore.map { ($0, now.free) })
        waitingTabs = memoryCleaner.store.load()
        rows = []
        choices = [:]
        memoryStage = .done(outcome)
        unseen = screen != .memory
        busy = false
        lastRead = .distantPast
        refreshGauges()
        // A restarted app loads its pages again, so the honest number is the one a minute later.
        await memoryCleaner.control.wait(60)
        let later = readMemory().used, lines = await withSizes(plain, list)
        if case .done(var shown) = memoryStage, shown.id == outcome.id { shown.minuteLater = later; shown.lines = lines; memoryStage = .done(shown) }
    }

    func bringBackTabs() {
        guard !busy, let saved = waitingTabs else { return }
        busy = true
        memoryStage = .working("Bringing back your tabs in \(saved.name)…")
        Task {
            let result = await memoryCleaner.bringBackSaved()
            waitingTabs = memoryCleaner.store.load()
            switch result {
            case .restarted: memoryNote = "All your tabs are back."
            case .tabsMissing(let n): memoryNote = "\(n == 1 ? "1 tab" : "\(n) tabs") could not be opened. The list is kept, so you can try again."
            case .didNotReopen: memoryNote = "\(saved.name) did not open. The list is kept, so you can try again."
            default: memoryNote = "The tabs in \(saved.name) could not be read, so nothing was opened twice. Close any private window and try again. The list is kept."
            }
            unseen = screen != .memory
            memoryStage = .idle
            busy = false
            lastRead = .distantPast
        }
    }

    func askToForgetTabs() {
        guard let saved = waitingTabs else { return }
        ask = Ask(title: "Forget the saved tabs?", lines: ["This deletes the list of \(saved.tabs.count == 1 ? "1 tab" : "\(saved.tabs.count) tabs") from \(saved.name). It cannot be undone. Tabs that are open stay open."], button: "Forget them", danger: true) { [weak self] in
            self?.memoryCleaner.store.clear()
            self?.waitingTabs = nil
        }
    }

    // MARK: Bin

    private var binFolder: URL { cleaner.home.appendingPathComponent(".Trash") }

    /// macOS often keeps the Bin private from other apps. Then the count is simply not shown.
    func countBin() {
        binCount = (try? FileManager.default.contentsOfDirectory(atPath: binFolder.path))?.filter { $0 != ".DS_Store" }.count
    }

    func showBin() {
        NSWorkspace.shared.open(binFolder)
    }

    func askToEmptyBin() {
        guard !busy else { return }
        let what = binCount.map { $0 == 1 ? "the 1 item in it" : "all \(count($0))" } ?? "everything"
        ask = Ask(title: "Delete everything in the Bin for good?", lines: ["This deletes \(what), including things you put there yourself. It cannot be undone."], button: "Empty Bin", danger: true) { [weak self] in self?.emptyBin() }
    }

    private func emptyBin() {
        guard !busy else { return }
        busy = true
        binNote = "Emptying the Bin…"
        Task {
            let script = "with timeout of 3600 seconds\ntell application \"Finder\" to empty trash\nend timeout"
            let ok = await Task.detached { runTool("/usr/bin/osascript", ["-e", script]).ok }.value
            busy = false
            binNote = ok ? "The Bin is empty." : "The Bin was not emptied. It may already be empty, or macOS refused permission."
            countBin()
            refreshGauges()
        }
    }

    // MARK: The four cleanups

    func startClean() {
        let token = UUID()
        cleanToken = token
        stage = .scanning
        step = 0
        groups = []
        leftOut = []
        cannotRead = []
        shown = Set(CleanStep.allCases.filter(\.youChoose).map(\.rawValue))
        let cleaner = cleaner, steps = cleanup.steps
        Task {
            var seen: Set<URL> = []
            for (i, part) in steps.enumerated() {
                let r = await Task.detached { part.scan(cleaner) }.value
                guard cleanToken == token else { return }      // stopped
                // A big old installer is both an installer and a big file. List it once.
                let fresh = r.items.filter { seen.insert($0.id).inserted }
                groups.append(Group(step: part, items: fresh))
                leftOut += r.skippedOpen.filter { !leftOut.contains($0) }
                cannotRead += r.unreadable.filter { !cannotRead.contains($0) }
                if let p = r.problem { cannotRead.append("\(part.rawValue) (\(p))") }
                step = i + 1
            }
            picked = Set(groups.filter { !$0.step.youChoose }.flatMap(\.items).map(\.id))
            reviewReady = false
            stage = .review
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if cleanToken == token { reviewReady = true }
        }
    }

    func stopClean() { cleanToken = UUID(); stage = .idle }

    var chosen: [JunkItem] { groups.flatMap(\.items).filter { picked.contains($0.id) } }
    func askToClean() {
        let items = chosen
        guard !busy, !items.isEmpty else { return }
        var lines = ["The files are \(sizeText(total(items))). Nothing is deleted for good, and you can put files back from the Bin."]
        let old = items.filter { $0.kind == .leftover }.count, own = items.filter { $0.kind == .bigFile }.count
        if old > 0 { lines.append("This includes \(old == 1 ? "1 leftover" : "\(old) leftovers") of deleted apps, which may hold game saves.") }
        if own > 0 { lines.append("This includes \(own == 1 ? "1 big file" : "\(own) big files") of your own. A file kept in iCloud leaves your other devices too.") }
        ask = Ask(title: "Move \(count(items.count)) to the Bin?", lines: lines, button: "Move to Bin") { [weak self] in self?.clean(items) }
    }

    private func clean(_ items: [JunkItem]) {
        guard !busy else { return }
        busy = true
        stage = .working("Moving files to the Bin…")
        let cleaner = cleaner
        Task {
            let moved = await Task.detached { cleaner.move(items) }.value
            busy = false
            lists = [:]          // the other screens look again next time
            stage = .done(moved)
            refreshGauges()
        }
    }

    func goToMemory() { stopClean(); open(.memory) }
}

// MARK: - Window

struct ContentView: View {
    @StateObject private var model = Model()
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 0) {
            Rail(model: model)
            Rectangle().fill(Color.line).frame(width: 1)
            page
                .padding(.horizontal, 36).padding(.top, 30).padding(.bottom, 28)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .disabled(model.ask != nil)
        .accessibilityHidden(model.ask != nil)
        .overlay { if let ask = model.ask { AskView(ask: ask) { model.ask = nil } } }
        .foregroundStyle(Color.ink)
        .background(Color.ground)
        .ignoresSafeArea()
        .frame(minWidth: 1000, minHeight: 700)
        .preferredColorScheme(.dark)
        .onReceive(timer) { _ in model.refreshGauges() }
    }

    @ViewBuilder private var page: some View {
        switch model.screen {
        case .home:
            switch model.stage {
            case .idle: HomeView(model: model)
            case .scanning: ScanningView(model: model)
            case .review: ReviewView(model: model)
            case .working(let text): WorkingView(text: text)
            case .done(let moved): DoneView(model: model, moved: moved)
            }
        case .memory: MemoryView(model: model)
        case .bin: BinView(model: model)
        default: ListView(model: model, screen: model.screen).id(model.screen)
        }
    }
}

struct Rail: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(spacing: 8) {
            ForEach(Screen.allCases) { s in
                let on = model.screen == s
                Button { model.open(s) } label: {
                    VStack(spacing: 5) {
                        Image(systemName: s.icon).font(.system(size: 17)).frame(height: 20)
                        Text(s.rawValue).font(.system(size: 12, weight: .medium))
                    }
                    .frame(width: 76, height: 60)
                    .foregroundStyle(on ? Color.ground : Color.dim)
                    .background(on ? Color.ink : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.top, 48).padding(.bottom, 18).padding(.horizontal, 10)
    }
}

struct AskView: View {
    let ask: Ask
    let close: () -> Void
    private var lines: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(ask.lines, id: \.self) { Text($0).font(.system(size: 14)).lineSpacing(3).foregroundStyle(Color(0xC9CED6)).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    var body: some View {
        ZStack {
            Color.black.opacity(0.75).contentShape(Rectangle()).onTapGesture {}
            VStack(alignment: .leading, spacing: 14) {
                Text(ask.title).font(.big(26)).fixedSize(horizontal: false, vertical: true)
                if ask.lines.count > 7 { ScrollView { lines }.frame(height: 340) } else { lines }
                HStack(spacing: 10) {
                    Spacer()
                    Button("Cancel", action: close).buttonStyle(CockpitButton(kind: .plain)).keyboardShortcut(.cancelAction)
                    if ask.danger {     // no Return key for something that cannot be undone
                        Button(ask.button) { close(); ask.run() }.buttonStyle(CockpitButton(kind: .danger))
                    } else {
                        Button(ask.button) { close(); ask.run() }.buttonStyle(CockpitButton()).keyboardShortcut(.defaultAction)
                    }
                }
                .padding(.top, 6)
            }
            .padding(28)
            .frame(width: 470)
            .background(Color(0x14171B), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(0x59616C)))
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

struct Header<Side: View>: View {
    let title: String
    let text: String
    @ViewBuilder var side: Side
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.big(30)).accessibilityAddTraits(.isHeader)
                Text(text).font(.system(size: 14)).foregroundStyle(Color.dim)
            }
            Spacer()
            side
        }
    }
}
extension Header where Side == EmptyView { init(title: String, text: String) { self.init(title: title, text: text) { EmptyView() } } }

struct Rule: View { var body: some View { Rectangle().fill(Color.line).frame(height: 1) } }

// MARK: Home

struct Level {
    let share: Double, word: String, colour: Color
    /// The word follows macOS's own reading, so Home and the Memory screen always agree.
    static func memory(_ s: Double, _ v: Verdict) -> Level { Level(share: s, word: v.rawValue.prefix(1).uppercased() + v.rawValue.dropFirst(), colour: v == .fine ? .good : v == .tight ? .warn : .bad) }
    static func processor(_ s: Double) -> Level { Level(share: s, word: s >= 0.85 ? "Very busy" : s >= 0.5 ? "Busy" : "Relaxed", colour: s >= 0.85 ? .bad : s >= 0.5 ? .warn : .good) }
    static func disk(_ s: Double) -> Level { Level(share: s, word: s >= 0.9 ? "Nearly full" : s >= 0.75 ? "Filling up" : "Plenty of room", colour: s >= 0.9 ? .bad : s >= 0.75 ? .warn : .good) }
    var percent: Int { Int((share * 100).rounded()) }
}

struct HomeView: View {
    @ObservedObject var model: Model
    var body: some View {
        let mem = Level.memory(model.memoryShare, model.verdict), cpu = Level.processor(model.processor), disk = Level.disk(model.diskShare)
        VStack(alignment: .leading, spacing: 0) {
            Text("Your Mac right now").font(.big(30)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            HStack(spacing: 44) {
                ZStack {
                    Ticks()
                    Ring(level: mem, size: 392)
                    Ring(level: cpu, size: 336)
                    Ring(level: disk, size: 280)
                    Button { model.startClean() } label: {
                        VStack(spacing: 4) {
                            Text("\(model.cleanup.rawValue) clean").font(.big(36))
                            Text("You check the list first").font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(Color.ground)
                        .frame(width: 208, height: 208)
                        .background(Color.ink, in: Circle())
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
                    .accessibilityLabel("Start \(model.cleanup.rawValue) clean")
                }
                .frame(width: 440, height: 440)
                VStack(spacing: 0) {
                    Readout(name: "Memory", level: mem, detail: "\(ramText(model.memory.used)) of \(ramText(model.memory.total))")
                    Readout(name: "Processor", level: cpu, detail: "\(cpu.percent)% busy")
                    Readout(name: "Disk", level: disk, detail: "\(sizeText(model.disk.free)) free")
                    Rule()
                    HStack {
                        Button("Clean memory") { model.cleanMemoryNow() }.buttonStyle(CockpitButton(kind: .plain)).disabled(model.busy)
                        Text("Closes no apps").font(.system(size: 13)).foregroundStyle(Color.dim).padding(.leading, 8)
                        Spacer()
                    }
                    .padding(.top, 20)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 12) { ForEach(Cleanup.allCases) { card($0) } }
                .accessibilityElement(children: .contain).accessibilityLabel("Choose a cleanup")
        }
    }

    private func card(_ c: Cleanup) -> some View {
        let on = model.cleanup == c
        return Button { model.cleanup = c } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(c.rawValue).font(.big(22))
                Text(c.about).font(.system(size: 12)).foregroundStyle(on ? Color.ground : Color.dim).lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(on ? Color.ground : Color.ink)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 84)
            .background(on ? Color.ink : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.clear : Color.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct Ring: View {
    let level: Level
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        ZStack {
            Circle().stroke(Color.track, lineWidth: 20)
            Circle().trim(from: 0, to: min(max(level.share, 0.004), 1)).stroke(level.colour, lineWidth: 20).rotationEffect(.degrees(-90))
                .animation(still ? nil : .easeOut(duration: 0.6), value: level.share)
        }
        .frame(width: size - 20, height: size - 20)
        .accessibilityHidden(true)
    }
}

struct Ticks: View {
    var body: some View {
        Canvas { g, size in
            for k in 0..<60 {
                let long = k % 6 == 0, a = Double(k) * .pi / 30, r = size.width / 2 - 3
                var p = Path()
                p.move(to: CGPoint(x: size.width / 2 + cos(a) * r, y: size.height / 2 + sin(a) * r))
                p.addLine(to: CGPoint(x: size.width / 2 + cos(a) * (r - (long ? 12 : 7)), y: size.height / 2 + sin(a) * (r - (long ? 12 : 7))))
                g.stroke(p, with: .color(long ? .dim : Color(0x4A525D)), lineWidth: 2)
            }
        }
        .accessibilityHidden(true)
    }
}

struct Readout: View {
    let name: String, level: Level, detail: String
    var body: some View {
        VStack(spacing: 0) {
            Rule()
            HStack(spacing: 18) {
                Rectangle().fill(level.colour).frame(width: 10, height: 66)
                VStack(alignment: .leading, spacing: 0) {
                    Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(Color.dim)
                    Text("\(level.percent)%").font(.big(50)).monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(level.word).font(.system(size: 14, weight: .semibold)).foregroundStyle(level.colour)
                    Text(detail).font(.system(size: 13)).monospacedDigit().foregroundStyle(Color.dim)
                }
            }
            .padding(.vertical, 14)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Cleanup screens

struct ScanningView: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Header(title: "\(model.cleanup.rawValue) clean: looking…", text: "Nothing is moved during this step.")
            ProgressView(value: Double(model.step), total: Double(model.cleanup.steps.count)).tint(.ink)
            VStack(spacing: 0) {
                ForEach(Array(model.cleanup.steps.enumerated()), id: \.offset) { i, part in
                    Rule()
                    HStack(spacing: 16) {
                        Image(systemName: i < model.step ? "checkmark" : i == model.step ? "circle.dotted" : "circle").foregroundStyle(i < model.step ? Color.good : Color.dim).frame(width: 20)
                        Text(part.rawValue).font(.system(size: 15, weight: .semibold)).foregroundStyle(i <= model.step ? Color.ink : Color.dim)
                        Spacer()
                        Text(i < model.groups.count ? "\(sizeText(total(model.groups[i].items))) found" : i == model.step ? "Looking…" : "Waiting").font(.system(size: 14)).foregroundStyle(Color.dim)
                    }
                    .frame(height: 52)
                }
                Rule()
            }
            Button("Stop") { model.stopClean() }.buttonStyle(CockpitButton(kind: .plain)).keyboardShortcut(.cancelAction)
        }
    }
}

func total(_ items: [JunkItem]) -> Int64 { items.reduce(0) { $0 + $1.bytes } }

struct ReviewView: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Header(title: "\(model.cleanup.rawValue) clean: check the list", text: "Untick anything you want to keep." + hint)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.groups) { group($0) }
                    Rule()
                }
            }
            LeftOut(names: model.leftOut)
            CannotRead(names: model.cannotRead)
            HStack(spacing: 12) {
                Text(model.chosen.isEmpty ? "No files ticked" : "\(model.count(model.chosen.count)), \(sizeText(total(model.chosen)))").font(.big(28))
                Spacer()
                Button("Cancel") { model.stopClean() }.buttonStyle(CockpitButton(kind: .plain))
                if model.cleanup.endsAtMemory && model.chosen.isEmpty {
                    Button("Skip to memory") { model.goToMemory() }.buttonStyle(CockpitButton())
                } else {
                    Button("Clean these") { model.askToClean() }.buttonStyle(CockpitButton()).disabled(model.chosen.isEmpty || model.busy)
                }
            }
        }
        .disabled(!model.reviewReady)
    }

    private var hint: String {
        switch model.cleanup {
        case .quick, .normal: return ""
        case .deep: return " Leftovers start unticked, so you choose each one. Memory comes after this."
        case .max: return " Leftovers and big files start unticked, so you choose each one. Memory comes after this."
        }
    }

    @ViewBuilder private func group(_ g: Group) -> some View {
        let ids = Set(g.items.map(\.id)), on = ids.intersection(model.picked), open = model.shown.contains(g.name) && !g.items.isEmpty
        Rule()
        HStack(spacing: 16) {
            let label = HStack(spacing: 12) {
                Text(g.name).font(.system(size: 15, weight: .semibold))
                Text(g.items.isEmpty ? "Nothing found" : "\(on.count) of \(ids.count) ticked").font(.system(size: 13)).foregroundStyle(Color.dim)
            }
            if g.step.youChoose || g.items.isEmpty {
                label.padding(.leading, g.items.isEmpty && !g.step.youChoose ? 36 : 0)
            } else {
                Toggle(isOn: Binding(get: { on.count == ids.count }, set: { if $0 { model.picked.formUnion(ids) } else { model.picked.subtract(ids) } })) { label }.toggleStyle(TickBox())
            }
            Spacer()
            if !g.items.isEmpty {
                Text(sizeText(total(g.items.filter { on.contains($0.id) }))).font(.big(22)).monospacedDigit()
                Button { if open { model.shown.remove(g.name) } else { model.shown.insert(g.name) } } label: { Text(open ? "Hide" : "Show").frame(width: 36) }
                    .buttonStyle(CockpitButton(kind: .plain, small: true)).accessibilityLabel("\(open ? "Hide" : "Show") \(g.name)")
            }
        }
        .frame(height: 54)
        if open {
            ForEach(g.items) { item in
                HStack {
                    Toggle(isOn: Binding(get: { model.picked.contains(item.id) }, set: { if $0 { model.picked.insert(item.id) } else { model.picked.remove(item.id) } })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.system(size: 14))
                            Text(item.detail).font(.system(size: 12)).foregroundStyle(Color.dim).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .toggleStyle(TickBox())
                    Spacer()
                    if g.step.youChoose {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }.buttonStyle(CockpitButton(kind: .plain, small: true)).accessibilityLabel("Show \(item.title) in Finder")
                    }
                    Text(sizeText(item.bytes)).font(.system(size: 14)).monospacedDigit().foregroundStyle(Color.dim).frame(width: 80, alignment: .trailing)
                }
                .padding(.leading, 36).padding(.trailing, 82).frame(height: 46)
            }
        }
    }
}

struct LeftOut: View {
    let names: [String]
    var body: some View {
        if !names.isEmpty {
            (Text("Left out because it is open: ").foregroundColor(.warn).fontWeight(.semibold) + Text(names.joined(separator: ", ") + ". Quit it and scan again to include it.").foregroundColor(.dim))
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CannotRead: View {
    let names: [String]
    var body: some View {
        if !names.isEmpty {
            Text("macOS did not allow a look inside: \(names.prefix(3).joined(separator: ", "))\(names.count > 3 ? " and \(names.count - 3) more" : "").")
                .font(.system(size: 13)).foregroundStyle(Color.dim).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct WorkingView: View {
    let text: String
    var body: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large).tint(.ink)
            Text(text).font(.big(26)).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DoneView: View {
    @ObservedObject var model: Model
    let moved: MoveResult
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Header(title: "\(model.cleanup.rawValue) clean: done", text: "Here is what happened.")
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(sizeText(moved.bytes)).font(.big(56)).foregroundStyle(moved.moved.isEmpty ? Color.dim : Color.good)
                Text("moved to the Bin").font(.system(size: 16))
            }
            ScrollView {
                VStack(spacing: 0) {
                    line(!moved.moved.isEmpty, "\(model.count(moved.moved.count)) moved", moved.moved.isEmpty ? "No files were moved." : moved.moved.prefix(6).map(\.title).joined(separator: ", ") + (moved.moved.count > 6 ? " and \(moved.moved.count - 6) more" : ""))
                    ForEach(Array(moved.skipped.enumerated()), id: \.offset) { _, s in line(false, "Skipped \(s.name)", "Because \(s.why).") }
                    Rule()
                }
            }
            if !moved.moved.isEmpty {
                (Text("Your disk space is not back yet. ").fontWeight(.semibold) + Text("Check the Bin, then empty it when you are happy.")).font(.system(size: 14))
            }
            HStack(spacing: 12) {
                if model.cleanup.endsAtMemory { Button("Next: memory") { model.goToMemory() }.buttonStyle(CockpitButton()) }
                if !moved.moved.isEmpty { Button("Review in Bin") { model.stage = .idle; model.open(.bin); model.showBin() }.buttonStyle(CockpitButton(kind: model.cleanup.endsAtMemory ? .plain : .main)) }
                Button("Back to Home") { model.stage = .idle }.buttonStyle(CockpitButton(kind: moved.moved.isEmpty && !model.cleanup.endsAtMemory ? .main : .plain))
            }
        }
    }

    private func line(_ good: Bool, _ title: String, _ text: String) -> some View {
        VStack(spacing: 0) {
            Rule()
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: good ? "checkmark" : "exclamationmark.circle").foregroundStyle(good ? Color.good : Color.warn).frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 15, weight: .semibold))
                    Text(text).font(.system(size: 13)).foregroundStyle(Color.dim).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.vertical, 14)
        }
    }
}

// MARK: Memory

struct MemoryView: View {
    @ObservedObject var model: Model
    private var colour: Color { model.verdict == .fine ? .good : model.verdict == .tight ? .warn : .bad }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Memory").font(.big(30)).accessibilityAddTraits(.isHeader)
                    (Text("Your Mac is ") + Text(model.verdict.rawValue).foregroundColor(colour)).font(.system(size: 16, weight: .semibold))
                }
                Spacer()
                Text(ramText(model.memory.used)).font(.big(40)).monospacedDigit()
                Text("of \(ramText(model.memory.total)) in use").font(.system(size: 15)).foregroundStyle(Color.dim)
            }
            if case .working(let text) = model.memoryStage {
                WorkingView(text: text)
            } else {
                PartsBar(parts: model.parts).opacity(model.rows.isEmpty ? 0 : 1)
                if let saved = model.waitingTabs { waiting(saved) }
                if case .done(let o) = model.memoryStage { OutcomeView(outcome: o) }
                if let n = model.memoryNote { Text(n).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true) }
                list
                footer
            }
        }
    }

    @ViewBuilder private var list: some View {
        HStack {
            Text("What uses the most").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if model.captions { Text("Tip: Chrome is turning speech into text. Turning off Live Caption in Chrome saves memory.").font(.system(size: 13)).foregroundStyle(Color.dim) }
        }
        if model.rows.isEmpty {
            WorkingView(text: "Looking…")
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.rows) { row in
                        Rule()
                        HStack(spacing: 14) {
                            if let icon = row.icon { Image(nsImage: icon).resizable().frame(width: 26, height: 26).accessibilityHidden(true) }
                            else { Image(systemName: "gearshape").font(.system(size: 17)).foregroundStyle(Color.dim).frame(width: 26).accessibilityHidden(true) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                if let note = row.note { Text(note).font(.system(size: 12)).foregroundStyle(Color.dim).lineLimit(1) }
                            }
                            Spacer()
                            Text(ramText(row.bytes)).font(.big(20)).monospacedDigit()
                            ChoiceColumn { control(row) }
                        }
                        .frame(height: 50)
                    }
                    Rule()
                }
            }
        }
    }

    @ViewBuilder private func control(_ row: MemoryRow) -> some View {
        if let why = row.locked {
            HStack(spacing: 4) {
                Text(why).font(.system(size: 13)).foregroundStyle(Color.dim).lineLimit(1).frame(width: 118, alignment: .leading)
                if row.override != nil {
                    Button("Override…") { model.askToOverride(row) }.buttonStyle(CockpitButton(kind: .danger, small: true)).disabled(model.busy)
                        .accessibilityLabel("Override \(row.name)")
                }
            }
        } else {
            HStack(spacing: 4) {
                ForEach(AppChoice.allCases, id: \.self) { c in
                    let on = (model.choices[row.id] ?? .keep) == c, can = row.choices.contains(c)
                    Button { model.choices[row.id] = c } label: {
                        Text(c.rawValue).font(.system(size: 13, weight: .semibold))
                            .frame(width: 70, height: 32)
                            .foregroundStyle(on ? Color.ground : Color.ink)
                            .background(on ? Color.ink : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.clear : Color.line))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!can || model.busy).opacity(can ? 1 : 0)
                    .accessibilityHidden(!can)
                    .accessibilityLabel("\(c.rawValue) \(row.name)").accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }

    private var footer: some View {
        let n = model.jobs.count
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(n == 0 ? "Ready to clean" : "\(n) picked, frees up to \(ramText(model.jobsFree))").font(.big(24)).foregroundStyle(Color.ink)
                Text((n == 0 ? "You do not need to pick anything. It restarts idle macOS helpers and clears saved files. No app closes. Your Mac asks for your password. To free more, also pick an app above." : "It also restarts idle macOS helpers and clears saved files. macOS squeezes unused memory, so you get back less than an app's size.")).font(.system(size: 12)).foregroundStyle(Color.dim).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Clean memory") { model.askToCleanMemory() }.buttonStyle(CockpitButton()).disabled(model.busy)
        }
    }

    private func waiting(_ saved: TabStore.Saved) -> some View {
        HStack(spacing: 12) {
            Text("\(saved.tabs.count == 1 ? "1 tab" : "\(saved.tabs.count) tabs") from \(saved.name) \(saved.tabs.count == 1 ? "is" : "are") saved from last time.").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.warn)
            Spacer()
            Button("Forget") { model.askToForgetTabs() }.buttonStyle(CockpitButton(kind: .plain, small: true))
            Button("Bring back my tabs") { model.bringBackTabs() }.buttonStyle(CockpitButton(small: true))
        }
        .disabled(model.busy)
    }
}

/// Keeps the right-hand column the same width on every row.
struct ChoiceColumn<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { content.frame(width: 260, alignment: .leading).padding(.leading, 10) }
}

struct PartsBar: View {
    let parts: MemoryParts
    private var list: [(String, UInt64, Color)] {
        [("Open apps", parts.apps, .ink), ("Other background", parts.other, Color(0x6FA8FF)), ("Sophos", parts.sophos, Color(0xB79BFF)),
         ("macOS programs", parts.system, Color(0xA3ADBA)), ("macOS core", parts.core, Color(0x6B7582)), ("Saved files", parts.saved, Color(0x3F4853)), ("Free", parts.free, .track)]
            .filter { $0.1 > 0 || $0.0 == "Free" }
    }
    var body: some View {
        let list = list, all = Double(max(list.reduce(0) { $0 + $1.1 }, 1))
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(list, id: \.0) { Rectangle().fill($0.2).frame(width: max(2, (g.size.width - 2 * Double(list.count - 1)) * Double($0.1) / all)) }
                }
            }
            .frame(height: 18).accessibilityHidden(true)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .leading), count: 4), alignment: .leading, spacing: 7) {
                ForEach(list, id: \.0) { name, bytes, colour in
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 2).fill(colour).overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Color.dim.opacity(0.5))).frame(width: 11, height: 11)
                        Text(name).foregroundStyle(Color.dim)
                        Text(ramText(bytes)).fontWeight(.semibold).monospacedDigit()
                    }
                    .font(.system(size: 13)).lineLimit(1)
                    .accessibilityElement(children: .combine)
                }
            }
            Text("This is the room each part takes up right now. Sizes in the list are bigger, because they count memory before macOS squeezes it.").font(.system(size: 12)).foregroundStyle(Color.dim).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct OutcomeView: View {
    let outcome: MemoryOutcome
    private var lines: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(outcome.lines.enumerated()), id: \.offset) { _, l in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: l.good ? "checkmark" : "exclamationmark.circle").foregroundStyle(l.good ? Color.good : Color.warn).frame(width: 18)
                    Text(l.name).fontWeight(.semibold) + Text("  " + l.text).foregroundColor(.dim)
                }
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    var body: some View {
        let o = outcome, helped = o.freed >= 200 << 20
        VStack(alignment: .leading, spacing: 8) {
            if let free = o.free {
                let more = free.after > free.before ? free.after - free.before : 0
                Text(more >= 50 << 20 ? "\(ramText(more)) more free memory" : "There was almost nothing to clean").font(.big(28)).foregroundStyle(more >= 50 << 20 ? Color.good : Color.warn)
                Text("Free went from \(ramText(free.before)) to \(ramText(free.after)). In use went from \(ramText(o.before)) to \(ramText(o.minuteLater ?? o.after))" + (o.minuteLater == nil ? "." : " one minute later.")).font(.system(size: 14)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(helped ? "\(ramText(o.freed)) freed" : "That hardly helped").font(.big(28)).foregroundStyle(helped ? Color.good : Color.warn)
                Text("From \(ramText(o.before)) to \(ramText(o.minuteLater ?? o.after)) in use" + (o.minuteLater == nil ? ". Measured again in a minute." : ", one minute later.")).font(.system(size: 14)).monospacedDigit()
            }
            }
            if o.lines.count > 5 { ScrollView { lines }.frame(height: 130) } else { lines }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.line))
    }
}

struct SizeBar: View {
    let share: Double
    var body: some View {
        GeometryReader { g in
            Rectangle().fill(Color(0x1B1F24)).overlay(alignment: .leading) { Rectangle().fill(Color(0x8E98A5)).frame(width: max(2, g.size.width * min(share, 1))) }
        }
        .frame(height: 10).accessibilityHidden(true)
    }
}

// MARK: Lists

struct ListView: View {
    @ObservedObject var model: Model
    let screen: Screen
    private var state: ListState { model.lists[screen] ?? ListState() }

    private var title: String { [.caches: "Caches & logs", .developer: "Developer & installers", .big: "Big files", .leftovers: "Leftovers from deleted apps"][screen] ?? "" }
    private var text: String {
        [.caches: "Temporary files. Apps make them again when they need them.", .developer: "Old installers, and files that coding tools can make or download again.",
         .big: "These are your own files. Check each one before you tick it.", .leftovers: "Files whose app does not seem to be on this Mac any more."][screen] ?? ""
    }

    var body: some View {
        let items = state.result?.items ?? [], most = Double(max(items.map(\.bytes).max() ?? 1, 1))
        VStack(alignment: .leading, spacing: 16) {
            Header(title: title, text: text) {
                HStack(spacing: 12) {
                    if screen == .big {
                        Picker("Bigger than", selection: $model.minimum) {
                            ForEach([50, 100, 500, 1000], id: \.self) { mb in Text(mb == 1000 ? "1 GB" : "\(mb) MB").tag(Int64(mb) * 1_000_000) }
                        }
                        .fixedSize().onChange(of: model.minimum) { model.scan(.big) }
                    }
                    Button("Scan again") { model.lists[screen]?.message = nil; model.scan(screen) }.buttonStyle(CockpitButton(kind: .plain)).disabled(state.scanning || model.busy)
                }
            }
            if screen == .leftovers {
                (Text("Check before you tick. ").foregroundColor(.warn).fontWeight(.semibold) + Text("This is a best guess, and app data can hold game saves.").foregroundColor(.ink)).font(.system(size: 14))
            }
            if state.scanning {
                WorkingView(text: "Looking…")
            } else if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: state.result?.problem == nil ? "checkmark" : "exclamationmark.circle").font(.system(size: 44, weight: .medium)).foregroundStyle(state.result?.problem == nil ? Color.good : Color.warn)
                    Text(state.result?.problem != nil ? "Could not check" : screen == .big ? "No files this big" : "Nothing to clean here").font(.big(28))
                    if let p = state.result?.problem { Text(p).font(.system(size: 14)).foregroundStyle(Color.dim) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { row($0, most) }
                        Rule()
                    }
                }
            }
            LeftOut(names: state.result?.skippedOpen ?? [])
            CannotRead(names: state.result?.unreadable ?? [])
            if let m = state.message { Text(m).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true) }
            HStack {
                let picked = state.pickedItems
                Text(picked.isEmpty ? "Nothing ticked yet" : "\(picked.count) ticked, \(sizeText(total(picked)))").font(.big(24)).foregroundStyle(picked.isEmpty ? Color.dim : Color.ink)
                Spacer()
                Button("Move ticked to Bin") { model.askToMove(screen) }.buttonStyle(CockpitButton()).disabled(picked.isEmpty || model.busy)
            }
        }
    }

    private func row(_ item: JunkItem, _ most: Double) -> some View {
        VStack(spacing: 0) {
            Rule()
            HStack(spacing: 16) {
                Toggle(isOn: Binding(get: { state.picked.contains(item.id) }, set: { if $0 { model.lists[screen]?.picked.insert(item.id) } else { model.lists[screen]?.picked.remove(item.id) } })) {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            Text(detail(item)).font(.system(size: 12)).foregroundStyle(Color.dim).lineLimit(1).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        SizeBar(share: Double(item.bytes) / most).frame(maxWidth: 200)
                        Text(sizeText(item.bytes)).font(.big(22)).monospacedDigit().frame(width: 96, alignment: .trailing)
                    }
                }
                .toggleStyle(TickBox())
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }.buttonStyle(CockpitButton(kind: .plain, small: true)).accessibilityLabel("Show \(item.title) in Finder")
            }
            .frame(height: 62)
        }
        .help(item.url.path)
    }

    private func detail(_ item: JunkItem) -> String {
        switch item.kind {
        case .cache, .log: return "\(item.kind.rawValue) · \(item.detail)"
        case .bigFile: return item.detail + (item.modified.map { ", changed \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "")
        default: return item.detail
        }
    }
}

// MARK: Bin

struct BinView: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Header(title: "Bin", text: "Cleaned files wait here until you decide.")
            VStack(spacing: 14) {
                Image(systemName: "trash").font(.system(size: 52, weight: .light)).accessibilityHidden(true)
                Text(model.binCount.map { $0 == 0 ? "The Bin is empty" : model.count($0) } ?? "Check what is in your Bin").font(.big(32))
                Text("Open the Bin to look through it. To put a file back, right-click it there and choose Put Back.").font(.system(size: 14)).foregroundStyle(Color.dim).multilineTextAlignment(.center).frame(maxWidth: 420)
                Button("Review in Bin") { model.showBin() }.buttonStyle(CockpitButton())
            }
            .frame(maxWidth: .infinity).padding(.vertical, 44)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.line))
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Finished checking?").font(.system(size: 16, weight: .semibold))
                    Text("Your disk space comes back only when the Bin is emptied. No cleanup ever does this for you.").font(.system(size: 14)).foregroundStyle(Color.dim)
                }
                Spacer()
                Button("Empty Bin…") { model.askToEmptyBin() }.buttonStyle(CockpitButton(kind: .danger)).disabled(model.busy || model.binCount == 0)
            }
            if let n = model.binNote { Text(n).font(.system(size: 14, weight: .medium)) }
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    /// Work that is running is finished first, then the app quits by itself.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A log out, restart or shut down says so in its request, and is never held up.
        let event = NSAppleEventManager.shared().currentAppleEvent, reason = AEKeyword(kAEQuitReason)
        let macIsClosing = event?.attributeDescriptor(forKeyword: reason) != nil || event?.paramDescriptor(forKeyword: reason) != nil
        guard Model.working, !macIsClosing else { return .terminateNow }
        Model.quitWhenDone = true
        return .terminateCancel
    }
    /// You came back to look, so it stays open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { Model.quitWhenDone = false; return true }
}

@main
struct SystemCleanerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        Window("System Cleaner", id: "main") { ContentView() }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1080, height: 720)
    }
}
