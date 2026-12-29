import AppKit
import ScreenCaptureKit
import SwiftUI
import UserNotifications

// The main window: people you can show a window to, what is being shared or
// watched now, and anything waiting for an answer.

struct Person: Identifiable, Equatable {
    let id: String, name: String, device: String, online: Bool
    var color: NSColor { Person.color(name) }

    // Each person keeps one colour for their pointer and their row.
    static func color(_ name: String) -> NSColor {
        let palette: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.20, 0.50), (0.08, 0.46, 0.39), (0.48, 0.30, 0.80), (0.70, 0.32, 0.06), (0.20, 0.43, 0.70), (0.38, 0.44, 0.08)]
        let (r, g, b) = palette[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % palette.count]
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}
struct Sharing: Equatable { var name: String, what: String, joined = false, viaRelay = false }
struct Watching: Equatable { var name: String, minimized: Bool, viaRelay: Bool }
struct Incoming: Identifiable, Equatable { let id: String, name: String, title: String, isScreen: Bool, forPerson: Bool; var about = "" }
struct Connecting: Equatable { let id: String, name: String }
struct Notice: Equatable { let title: String, detail: String }
enum Tab: String, CaseIterable { case people = "People", activity = "Activity" }
// What a request is about, as its sender's app reported it.
struct RequestDetails {
    let project: String, branch: String, about: String, app: String
    init(_ value: Any?) {
        let value = value as? [String: Any] ?? [:]
        func text(_ key: String) -> String { value[key] as? String ?? "" }
        project = text("project"); branch = text("branch"); app = text("app")
        // github.com/owner/name/pull/389 reads better as PR #389.
        let parts = text("about").split(separator: "/").map(String.init)
        if let i = parts.lastIndex(where: { ["pull", "issues"].contains($0) }), i + 1 < parts.count, let number = Int(parts[i + 1].prefix { $0.isNumber }) { about = (parts[i] == "pull" ? "PR #" : "Issue #") + "\(number)" } else { about = text("about") }
    }
    var short: String { [(project as NSString).lastPathComponent, about].filter { !$0.isEmpty }.joined(separator: ", ") }
    var full: String { [("Project", project), ("Branch", branch), ("About", about), ("Sent from", app)].filter { !$0.1.isEmpty }.map { "\($0.0): \($0.1)" }.joined(separator: "\n") }
}
struct Activity: Identifiable, Equatable {
    let sent: Bool, unread: Bool, forPerson: Bool, about: String
    // The requester here is the person on the other side: who asked, or who was asked.
    let id: String, requester: String, title: String, status: String, byPerson: Bool, approval: String, folder: String, policy: String, runtime: String, session: String, answer: String, error: String
    let started: Date, finished: Date?
    var stamp: String { id + status }
    let steps: [Step]

    init?(_ value: [String: Any]) {
        steps = Step.list(value["steps"])
        func text(_ key: String) -> String { value[key] as? String ?? "" }
        // Go writes nanoseconds, which the formatter does not accept.
        func date(_ key: String) -> Date? { ISO8601DateFormatter().date(from: text(key).replacingOccurrences(of: "\\.[0-9]+", with: "", options: .regularExpression)) }
        guard let started = date("started_at"), !text("request_id").isEmpty else { return nil }
        id = text("request_id"); title = text("title"); status = text("status")
        sent = value["sent"] as? Bool ?? false
        let other = text(sent ? "recipient" : "requester"); requester = other.isEmpty ? "A teammate" : other
        unread = value["unread"] as? Bool ?? false; forPerson = value["requires_person"] as? Bool ?? false; about = RequestDetails(value["context"]).short
        byPerson = value["answered_by_person"] as? Bool ?? false; approval = text("approval"); runtime = text("runtime"); session = text("session_id"); folder = text("work_dir"); policy = text("policy")
        answer = text("answer"); error = text("error"); self.started = started; finished = date("finished_at")
    }
    var working: Bool { finished == nil && !(sent && status == "awaiting_approval") }
    var headline: String {
        switch status {
        case "completed": return byPerson ? "\(requester) replied" : "\(requester)’s agent answered"
        case "rejected": return "\(requester) declined"
        case "expired": return "\(requester) didn’t answer in time"
        case "cancelled": return "You cancelled it"
        case "failed": return "\(requester)’s agent didn’t finish"
        case "awaiting_approval": return forPerson ? "Waiting for \(requester) to answer" : "Waiting for \(requester) to allow it"
        default: return "\(requester)’s agent is working on it"
        }
    }
    var summary: String {
        if sent { return headline + "." }
        if status == "rejected" { return "You declined it." }
        if status == "expired" { return "It expired before you answered." }
        let agent = ["claude-code": "Claude Code", "codex": "Codex"][runtime] ?? "Your agent"
        if byPerson { return "You replied yourself." }
        let allowed = approval == "ask_always" ? "You allowed it once. " : "Your saved approval allowed it. "
        let place = (folder.isEmpty ? "" : " in " + (folder as NSString).lastPathComponent) + (policy == "read_only" ? ", read-only" : "")
        guard let finished = finished else { return allowed + "\(agent) is working on it\(place)." }
        if status == "cancelled" { return allowed + "It was cancelled before \(agent) finished\(place)." }
        if status == "failed" { return allowed + "\(agent) did not finish\(place)." }
        let seconds = max(1, Int(finished.timeIntervalSince(started).rounded()))
        let time = seconds < 60 ? "\(seconds) second\(seconds == 1 ? "" : "s")" : "\(seconds / 60) minute\(seconds / 60 == 1 ? "" : "s")"
        return allowed + "\(agent) ran for \(time)\(place)."
    }
}
struct Choice: Identifiable {
    enum Source { case window(SCWindow), display(CGDirectDisplayID), picker }
    let id: String, title: String, detail: String, source: Source
    var image: CGImage?
}

final class AppModel: ObservableObject {
    @Published var loaded = false
    @Published var enrolled = false
    @Published var running = false
    @Published var busy = false
    @Published var people: [Person] = []
    @Published var peopleLoaded = false
    @Published var problem: String?  // Why teammates could not be listed.
    @Published var connecting: Connecting?
    @Published var sharing: Sharing?
    @Published var watching: Watching?
    @Published var incoming: [Incoming] = []
    @Published var choosing: Person?
    @Published var choices: [Choice]?
    @Published var aiming: Person? // Their pointer is being dragged to a window now.
    @Published var notice: Notice?   // Something ended; stays until dismissed.
    @Published var tab = Tab.people
    @Published var activity: [Activity] = []
    @Published var seenActivity = UserDefaults.standard.string(forKey: "seenActivity") ?? ""
    var onScreen = Set<String>() // Rows scrolled into view.
    var unseen: Bool { activity.contains { $0.unread } || activity.first { !$0.sent }.map { $0.stamp != seenActivity } ?? false }
    unowned let app: RelayApp
    init(app: RelayApp) { self.app = app }
    var canForget: Bool { running && !busy } // The receiver keeps the list, and locks while an agent runs.
    func set<T: Equatable>(_ key: ReferenceWritableKeyPath<AppModel, T>, _ value: T) { if self[keyPath: key] != value { self[keyPath: key] = value } }
}

// Windows can be shared one at a time from macOS 14.
let canShareWindows: Bool = { if #available(macOS 14.0, *) { return true } else { return false } }()

struct PointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width / 20, rect.height / 24)
        var path = Path()
        path.addLines([(2, 1.5), (2, 19.5), (7, 14.9), (10.2, 22.2), (13.8, 20.6), (10.6, 13.5), (17.6, 13)].map { CGPoint(x: rect.minX + $0.0 * k, y: rect.minY + $0.1 * k) })
        path.closeSubpath()
        return path
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.loaded { ProgressView("Checking your connection…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if !model.enrolled { join }
            else if let person = model.choosing { ChooseView(model: model, person: person) }
            else {
                Picker("Show", selection: $model.tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0 == .activity && model.unseen && model.tab != .activity ? "Activity •" : $0.rawValue).accessibilityLabel($0 == .activity && model.unseen ? "Activity, new" : $0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                GeometryReader { area in
                    ScrollViewReader { list in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                now
                                if model.tab == .people { people } else { ActivityView(model: model, height: area.size.height, scroll: { list.scrollTo($0, anchor: .top) }) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.coordinateSpace(name: "list")
                    }
                }
                if !model.people.isEmpty && model.tab == .people && model.sharing == nil {
                    Divider()
                    Text(model.aiming.map { "Let go on the window \($0.name) should see. Press Esc to cancel." } ?? (canShareWindows ? "To show someone a window, drag their pointer onto it, or drag the Team Relay icon from the menu bar." : "Click Share… to show someone your screen.") + " They can point at it, but can’t click or type.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 14)
        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 380, maxHeight: .infinity, alignment: .topLeading)
    }

    private var join: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Join your team").font(.title2.weight(.semibold))
            Text("You need the relay address and an invitation from your admin.").foregroundStyle(.secondary)
            Button("Connect to your team…") { model.app.showSetup() }.buttonStyle(.borderedProminent).controlSize(.large)
        }.padding(.top, 8)
    }

    @ViewBuilder private var people: some View {
        if model.people.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if !model.peopleLoaded { Text(model.problem == nil ? "Looking for your teammates…" : "Your teammates will appear here once the relay answers.").foregroundStyle(.secondary) }
                else {
                    Text("Nobody else is online").fontWeight(.semibold)
                    Text("Teammates appear here while their Mac is on and connected. To add someone, ask your admin for an invitation.").foregroundStyle(.secondary)
                }
            }.fixedSize(horizontal: false, vertical: true).padding(8)
        }
        VStack(spacing: 4) { ForEach(model.people) { PersonRow(model: model, person: $0) } }
    }

    @ViewBuilder private var now: some View {
        if let notice = model.notice { Card(color: .secondary, title: notice.title, detail: notice.detail, full: true) { Button("Dismiss") { model.notice = nil } } }
        if !model.running {
            Card(color: .secondary, title: "You’re disconnected", detail: "Teammates can’t reach you") { Button("Connect") { model.app.startConnection() }.buttonStyle(.borderedProminent) }
        }
        if model.running, let problem = model.problem { Card(color: .orange, title: "Can’t reach the relay", detail: problem, full: true) { Button("Try again") { model.app.loadPeople() } } }
        if let connecting = model.connecting {
            Card(color: Color(nsColor: Person.color(connecting.name)), title: "Connecting to \(connecting.name)…", detail: "This can take up to 20 seconds on another network") { ProgressView().controlSize(.small); Button("Cancel") { model.app.cancelJoin() } }
        }
        if model.tab == .people { IncomingCards(model: model) }
        if model.busy && model.tab == .people { Card(color: .accentColor, title: "Your agent is working", detail: "On a request you allowed") { Button("See") { model.tab = .activity } } }
        if let sharing = model.sharing {
            Card(color: .accentColor, title: sharing.joined ? "\(sharing.name) can see" : "Waiting for \(sharing.name)", detail: sharing.what + (sharing.viaRelay ? ", via relay" : "")) {
                Button("Stop") { model.app.stopSharing() }.tint(.red)
            }
        }
        if let watching = model.watching {
            Card(color: Color(nsColor: Person.color(watching.name)), title: "\(watching.name)’s screen", detail: (watching.minimized ? "Minimized, still live" : "Open") + (watching.viaRelay ? ", via relay" : "")) {
                Button("Show") { model.app.showWatched() }.buttonStyle(.borderedProminent)
            }
        }
    }
}

struct IncomingCards: View {
    @ObservedObject var model: AppModel
    var body: some View {
        ForEach(model.incoming.filter { $0.id != model.connecting?.id }) { item in
            Card(color: Color(nsColor: Person.color(item.name)), title: item.name, detail: item.isScreen ? "Wants to show you a screen" : item.title + (item.about.isEmpty ? "" : "\n" + item.about)) {
                if item.isScreen { Button("Decline") { model.app.decline(item.id) } }
                Button(item.isScreen ? "Join" : "Review…") { model.app.open(item.id) }.buttonStyle(.borderedProminent)
            }
        }
    }
}

struct Card<Actions: View>: View {
    let color: Color, title: String, detail: String
    var full = false // Show all of the detail, however long.
    @ViewBuilder let actions: Actions
    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 4, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.semibold).lineLimit(1)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(full ? nil : 2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            actions
        }
        .padding(10).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .contain)
    }
}

struct PersonRow: View {
    @ObservedObject var model: AppModel
    let person: Person
    @State private var hovering = false
    private var color: Color { Color(nsColor: person.color) }
    private var canShare: Bool { person.online && model.sharing == nil }

    var body: some View {
        HStack(spacing: 10) {
            PointerShape().fill(person.online ? color : Color.secondary.opacity(0.5)).frame(width: 20, height: 24)
                .opacity(model.aiming == person ? 0.2 : 1) // It is with the mouse now.
                .frame(width: 38, height: 38)
                .background(color.opacity(canShare && canShareWindows ? (hovering ? 0.28 : 0.13) : 0), in: RoundedRectangle(cornerRadius: 9))
                .overlay { if canShareWindows { PointerHandle(app: model.app, person: person, enabled: canShare).onHover { hovering = $0 }.help(canShare ? "Drag onto a window to show it to \(person.name)" : "") } }
                .accessibilityHidden(true) // Share… does the same without a mouse.
            VStack(alignment: .leading, spacing: 1) {
                Text(person.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(person.online ? person.device : "Offline").font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if canShare {
                Button("Share…") { model.app.choose(person) }.help(canShareWindows ? "Choose a window or your whole screen to show \(person.name)" : "Show \(person.name) your whole screen").accessibilityLabel("Share with \(person.name)")
            }
        }
        .foregroundStyle(person.online ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        .padding(.horizontal, 4).padding(.vertical, 6)
    }
}

struct PointerHandle: NSViewRepresentable {
    let app: RelayApp, person: Person, enabled: Bool
    func makeNSView(context: Context) -> Grip { let view = Grip(app); update(view); return view }
    func updateNSView(_ view: Grip, context: Context) { update(view); view.window?.invalidateCursorRects(for: view) }
    private func update(_ view: Grip) { view.person = person; view.enabled = { enabled }; view.click = { if enabled { app.choose(person) } } }
}

// Something to drag onto a window: a person's pointer, or the menu-bar icon. It
// watches the mouse itself, since the menu bar may not pass on a whole drag.
final class Grip: NSView {
    unowned let app: RelayApp
    var person: Person?
    var enabled: () -> Bool = { true }, click: () -> Void = {}
    private enum Phase { case idle, pressed(NSPoint), aiming, cancelled }
    private var phase = Phase.idle
    private var timer: Timer?
    init(_ app: RelayApp) { self.app = app; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("not supported") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { if person != nil, enabled() { addCursorRect(bounds, cursor: .openHand) } }
    override func mouseDown(with event: NSEvent) {
        phase = .pressed(NSEvent.mouseLocation); timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] in
            if let self = self { self.track(NSEvent.mouseLocation, down: NSEvent.pressedMouseButtons & 1 == 1) } else { $0.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    func track(_ mouse: NSPoint, down: Bool) {
        if down {
            if case .pressed(let start) = phase, enabled(), hypot(mouse.x - start.x, mouse.y - start.y) > 6 {
                phase = .aiming; app.startAim(person) { [weak self] in self?.phase = .cancelled }
            }
            if case .aiming = phase { app.aim?.move() }
            return
        }
        timer?.invalidate(); timer = nil
        let was = phase; phase = .idle
        switch was {
        case .pressed: click()
        case .aiming: app.endAim(dropped: true)
        case .idle, .cancelled: break
        }
    }
    // The row may go away meanwhile.
    override func viewDidMoveToWindow() {
        guard window == nil else { return }
        timer?.invalidate(); timer = nil
        if case .aiming = phase { app.endAim(dropped: false) }
        phase = .idle
    }
}

struct ActivityView: View {
    @ObservedObject var model: AppModel
    let height: CGFloat, scroll: (String) -> Void // Of the list on screen.
    private var earlier: [Activity] { model.activity.filter { $0.finished != nil } }
    var body: some View {
        if model.activity.isEmpty && model.incoming.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Nothing yet").fontWeight(.semibold)
                Text("What you ask your teammates’ agents, and what they ask yours, stays here with the answers.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(8)
        } else {
            // Not lazy: a lazy stack guesses the height of rows out of view, and
            // closing a long answer could leave it guessing forever.
            VStack(alignment: .leading, spacing: 18) {
                if !model.incoming.isEmpty { heading("Needs you"); VStack(spacing: 10) { IncomingCards(model: model) } }
                section("Waiting for a teammate", model.activity.filter { $0.finished == nil && !$0.working })
                section("Working now", model.activity.filter { $0.working })
                if !earlier.isEmpty {
                    HStack {
                        heading("Earlier")
                        Spacer()
                        Button("Clear") { model.app.forget(earlier.filter { !$0.unread }) }.disabled(!model.canForget || earlier.allSatisfy { $0.unread })
                            .help(model.canForget ? "Clear these from this Mac. Answers you haven’t read stay." : "You can clear these when your agent is free and you are connected")
                    }
                    ForEach(earlier) { ActivityRow(model: model, item: $0, height: height, scroll: scroll) }
                }
            }.padding(.vertical, 6)
            .onAppear { model.app.sawActivity() }.onChange(of: model.activity) { _ in model.app.sawActivity() }
        }
    }
    private func heading(_ text: String) -> some View { Text(text).font(.callout.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader) }
    @ViewBuilder private func section(_ title: String, _ items: [Activity]) -> some View {
        if !items.isEmpty { heading(title); ForEach(items) { ActivityRow(model: model, item: $0, height: height, scroll: scroll) } }
    }
}

struct ActivityRow: View {
    @ObservedObject var model: AppModel
    let item: Activity, height: CGFloat, scroll: (String) -> Void
    @State private var open = false
    @State private var cut = false
    @State private var copied = false
    @State private var ending = false
    @State private var above = false // Its top is scrolled out of view.
    private var answer: String { item.error.isEmpty ? item.answer : item.error }
    // More than three lines can hold, and quick to lay out for every row.
    private var start: String { String(answer.prefix(2000)) }
    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: Person.color(item.requester))).frame(width: 4)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(item.title).fontWeight(.semibold)
                    if item.unread { Circle().fill(Color.accentColor).frame(width: 7, height: 7).accessibilityLabel("New") }
                }
                (Text((item.sent ? "You asked \(item.requester)" : item.requester) + (item.about.isEmpty ? "" : " about \(item.about)") + ", " + (Calendar.current.isDateInToday(item.started) ? item.started.formatted(date: .omitted, time: .shortened) : item.started.formatted(.dateTime.day().month(.abbreviated).hour().minute())) + ". " + item.summary)).font(.callout).foregroundStyle(.secondary)
                if !answer.isEmpty { Text(open ? answer : start).lineLimit(open ? nil : 3).textSelection(.enabled)
                    // The second choice appears only when the whole answer does not fit.
                    .background { if !open { ViewThatFits(in: .vertical) { Text(start).hidden().onAppear { cut = start != answer }; Color.clear.onAppear { cut = true } } } }.padding(.top, 2) }
                StepsView(steps: item.steps, live: item.working)
                HStack {
                    if item.working { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                    if item.finished == nil {
                        if item.sent { Button("Cancel") { model.app.cancelSent(item) }.disabled(ending) } else { Button(ending ? "Stopping…" : "Stop") { ending = true; model.app.stopRun(item) { ending = false } }.disabled(ending).help("Your agent stops. What it already did stays done.") }
                    }
                    if cut || open { Button(open ? "Show less" : "Full answer") {
                        open.toggle()
                        // Back to where this answer starts, not to whatever moved up in its place.
                        if !open && above { DispatchQueue.main.async { scroll(item.id) } }
                    } }
                    if item.runtime == "claude-code" && !item.session.isEmpty && item.finished != nil { Button(copied ? "Copied. Paste it in Terminal" : "Copy command to continue") { copied = model.app.copyResume(item) }.help("Paste it in Terminal to carry on in your own copy of this Claude Code session. \(item.requester) does not see what you add.") }
                }.padding(.top, 2)
            }.fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .contain)
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        .contextMenu { if item.finished != nil { Button("Remove") { model.app.forget([item]) }.disabled(!model.canForget) } }
        .background { GeometryReader { row in
            let place = row.frame(in: .named("list")), seen = place.maxY > 0 && place.minY < height
            Color.clear.onAppear { above = place.minY < 0; show(seen) }.onChange(of: seen) { show($0) }.onChange(of: place.minY < 0) { above = $0 }
        } }
        .onDisappear { model.onScreen.remove(item.id) }
    }
}

extension ActivityRow {
    private func show(_ seen: Bool) {
        if seen { model.onScreen.insert(item.id); model.app.sawActivity() } else { model.onScreen.remove(item.id) }
    }
}

struct ChooseView: View {
    @ObservedObject var model: AppModel
    let person: Person
    var body: some View {
        HStack {
            Text("What should \(person.name) see?").font(.headline)
            Spacer()
            Button("Cancel") { model.choosing = nil }.keyboardShortcut(.cancelAction)
        }
        if let choices = model.choices {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 10)], spacing: 10) {
                    ForEach(choices) { choice in ChoiceTile(choice: choice) { model.app.share(choice, with: person) } }
                }.padding(2)
            }
        } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
    }
}

struct ChoiceTile: View {
    let choice: Choice, action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let image = choice.image { Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit).padding(5) }
                    else if case .picker = choice.source { Image(systemName: "macwindow.badge.plus").font(.title2).foregroundStyle(.secondary) }
                    else { Image(systemName: "macwindow").font(.title2).foregroundStyle(.secondary) }
                }.frame(height: 84)
                Text(choice.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(choice.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(7).contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(hovering ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: hovering ? 2 : 1))
        }
        .buttonStyle(.plain).onHover { hovering = $0 }.help(choice.title)
    }
}

// MARK: Watching

final class WatchModel: ObservableObject {
    @Published var percent = 100
    @Published var follow = false
    @Published var canFollow = false // Older versions do not send their pointer.
    @Published var visible = true
    let name: String
    weak var view: ScreenView?
    private var hide: DispatchWorkItem?
    init(name: String, view: ScreenView) {
        self.name = name; self.view = view
        view.onChange = { [weak self] in self?.update() }
        wake()
    }
    private func update() {
        guard let view = view else { return }
        let now = Int((view.zoom.scale * 100).rounded())
        if percent != now { percent = now }
        if follow != view.follow { follow = view.follow }
        wake()
    }
    // Out of the way of their screen while the mouse is still.
    func wake() {
        if !visible { visible = true }
        hide?.cancel()
        let work = DispatchWorkItem { [weak self] in if !NSWorkspace.shared.isVoiceOverEnabled { self?.visible = false } }
        hide = work; DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }
}

struct WatchControls: View {
    @ObservedObject var model: WatchModel
    var body: some View {
        HStack(spacing: 2) {
            tool("minus", "Zoom out") { model.view?.zoomOut(nil) }.disabled(model.percent <= 100)
            Button { model.view?.zoomToFit(nil) } label: { Text(model.percent == 100 ? "Fit" : "\(model.percent)%").monospacedDigit().frame(width: 52, height: 28).contentShape(Rectangle()) }
                .help("Show the whole screen").accessibilityLabel("Zoom \(model.percent) percent. Show the whole screen")
            tool("plus", "Zoom in") { model.view?.zoomIn(nil) }.disabled(model.percent >= Int(PictureZoom.range.upperBound * 100))
            if model.canFollow {
                Divider().frame(height: 18).padding(.horizontal, 4)
                Button { model.view?.follow.toggle() } label: {
                    Text("Follow \(model.name)").lineLimit(1).padding(.horizontal, 10).frame(height: 28)
                        .background(model.follow ? Color.white : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(model.follow ? Color.black : .white).contentShape(Rectangle())
                }.help("Keep \(model.name)’s pointer in view").accessibilityAddTraits(model.follow ? .isSelected : [])
            }
        }
        .buttonStyle(.plain).fontWeight(.medium).foregroundStyle(.white)
        .padding(4).background(Color(white: 0.1, opacity: 0.92), in: RoundedRectangle(cornerRadius: 11)).shadow(radius: 8, y: 3)
        .padding(12).fixedSize()
        .opacity(model.visible ? 1 : 0).animation(.easeOut(duration: 0.2), value: model.visible)
        .onHover { if $0 { model.wake() } }
    }
    private func tool(_ image: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: image).frame(width: 34, height: 28).contentShape(Rectangle()) }.help(name).accessibilityLabel(name)
    }
}

// MARK: Shared outline

// Outlines exactly what someone else can see, with Stop beside it. It stays for
// as long as they can see it.
final class SharingFrame {
    private let outline: NSPanel, bar: NSPanel, host: NSHostingView<Bar>
    private let stop: () -> Void
    private let screen: NSScreen, isWindow: Bool
    private let displayID: CGDirectDisplayID, windowID: CGWindowID?
    private var place: CGRect?, observers: [(NotificationCenter, NSObjectProtocol)] = []
    static let blue = NSColor(srgbRed: 0.05, green: 0.38, blue: 0.80, alpha: 1)

    struct Bar: View {
        let text: String, stop: () -> Void
        var body: some View {
            HStack(spacing: 10) {
                Text(text).fontWeight(.medium).foregroundStyle(.white).lineLimit(1).frame(maxWidth: 420)
                Button(action: stop) { Text("Stop").fontWeight(.semibold).foregroundStyle(Color(red: 0.75, green: 0.16, blue: 0.14)).padding(.horizontal, 12).padding(.vertical, 4).background(.white, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Stop sharing")
            }
            .padding(.leading, 14).padding([.vertical, .trailing], 6)
            .background(Color(nsColor: SharingFrame.blue), in: RoundedRectangle(cornerRadius: 11)).fixedSize()
        }
    }
    final class Outline: NSView {
        var radius: CGFloat = 0
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: radius, yRadius: radius)
            path.lineWidth = 4; SharingFrame.blue.setStroke(); path.stroke()
        }
    }

    init(on screen: NSScreen, isWindow: Bool, windowID: CGWindowID?, stop: @escaping () -> Void) {
        self.screen = screen; self.isWindow = isWindow; self.stop = stop; self.windowID = windowID; displayID = screen.displayID
        func panel() -> NSPanel {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hidesOnDeactivate = false
            panel.canHide = false // Hiding the app must not hide that someone is watching.
            panel.level = .statusBar; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return panel
        }
        outline = panel(); outline.ignoresMouseEvents = true; outline.hasShadow = false
        let view = Outline(); view.radius = isWindow ? 14 : 0; outline.contentView = view
        bar = panel(); bar.title = "Team Relay screen share"; bar.isMovableByWindowBackground = true
        host = NSHostingView(rootView: Bar(text: "", stop: stop)); bar.contentView = host
        func watch(_ center: NotificationCenter, _ name: Notification.Name, _ act: @escaping (SharingFrame) -> Void) {
            observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in if let self = self { act(self) } }))
        }
        // The window may be left behind on another Space, or a display may change size.
        watch(NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification) { $0.follow($0.place) }
        watch(.default, NSApplication.didChangeScreenParametersNotification) { frame in
            if !frame.isWindow, let screen = NSScreen.with(frame.displayID) { frame.outline.setFrame(screen.frame, display: true) }
        }
    }
    deinit { for (center, observer) in observers { center.removeObserver(observer) } }
    private var windowIsHere: Bool {
        guard let id = windowID else { return true }
        return DesktopWindow.visibleFrame(of: id) != nil
    }

    func show(_ text: String) {
        host.rootView = Bar(text: text, stop: stop)
        bar.setContentSize(host.fittingSize)
        if !isWindow { outline.setFrame(screen.frame, display: true); outline.orderFrontRegardless() }
        if !bar.isVisible { rest() }
        bar.orderFrontRegardless()
    }
    private func rest() {
        let area = screen.visibleFrame
        bar.setFrameOrigin(NSPoint(x: area.midX - bar.frame.width / 2, y: area.minY + 12))
    }
    // Nil while the window is hidden or minimized.
    func follow(_ window: CGRect?) {
        guard isWindow else { return }
        place = window
        guard let window = window, windowIsHere else { outline.orderOut(nil); rest(); return }
        let frame = window.insetBy(dx: -4, dy: -4)
        outline.setFrame(frame, display: true)
        if !outline.isVisible { outline.orderFrontRegardless() }
        let area = (NSScreen.screens.max { $0.frame.intersection(window).width * $0.frame.intersection(window).height < $1.frame.intersection(window).width * $1.frame.intersection(window).height } ?? screen).visibleFrame
        let size = bar.frame.size
        bar.setFrameOrigin(NSPoint(x: min(max(window.midX - size.width / 2, area.minX + 8), area.maxX - size.width - 8), y: max(window.minY - size.height - 8, area.minY + 8)))
    }
    func close() { outline.close(); bar.close() }
}

// MARK: Dragging a pointer onto a window

enum AimTarget: Equatable { case window(DesktopWindow), display(CGDirectDisplayID) }

struct DesktopWindow: Equatable {
    let id: CGWindowID, title: String, frame: CGRect // From the primary display's top left.
    enum Hit: Equatable { case window(DesktopWindow), own, desktop }

    // What is in front at a point.
    static func at(_ point: CGPoint, in list: [[CFString: Any]], own: pid_t = ProcessInfo.processInfo.processIdentifier) -> Hit {
        for info in list where info[kCGWindowLayer] as? Int == 0 && info[kCGWindowAlpha] as? Double != 0 {
            guard let frame = frame(info), frame.contains(point) else { continue }
            guard info[kCGWindowOwnerPID] as? pid_t != own, let id = info[kCGWindowNumber] as? CGWindowID else { return .own }
            let title = info[kCGWindowName] as? String ?? ""
            return .window(DesktopWindow(id: id, title: title.isEmpty ? info[kCGWindowOwnerName] as? String ?? "Window" : title, frame: frame))
        }
        return .desktop
    }
    // The bare desktop stands for the whole screen; the menu bar, the Dock and
    // this app's own window stand for nothing.
    static func underMouse() -> AimTarget? {
        let mouse = NSEvent.mouseLocation
        guard let point = CGEvent(source: nil)?.location, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(mouse) }), let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        switch at(point, in: list) {
        case .window(let window): return .window(window)
        case .desktop: return .display(screen.displayID)
        case .own: return nil
        }
    }
    // Nil while the window is closed, minimized or on another Space.
    static func visibleFrame(of id: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[CFString: Any]])?.first, info[kCGWindowIsOnscreen] as? Bool == true else { return nil }
        return frame(info)
    }
    private static func frame(_ info: [CFString: Any]) -> CGRect? { (info[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
}

// While someone's pointer is dragged: it follows the mouse, and the window it
// or screen it would share is marked. Nothing is shared until it is let go.
final class PointerAim {
    let person: Person? // Nil when who sees it is still to be chosen.
    private(set) var target: AimTarget?
    private let pointer: NSPanel, mark: NSPanel, view: PointerView, host: NSHostingView<Mark>
    private let cancel: () -> Void
    private var escape: Any?

    struct Mark: View {
        let name: String?, whole: Bool
        private var text: String { "Let go to " + (name.map { "show \($0) " } ?? "share ") + (whole ? "your whole screen" : "this window") }
        var body: some View {
            RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: SharingFrame.blue).opacity(0.12))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color(nsColor: SharingFrame.blue), lineWidth: 4))
                .overlay(Text(text).font(.title3.weight(.semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 9).background(Color(nsColor: SharingFrame.blue), in: RoundedRectangle(cornerRadius: 11)).padding(12))
        }
    }

    init(_ person: Person?, cancel: @escaping () -> Void) {
        self.person = person; self.cancel = cancel
        view = PointerView(name: person?.name ?? "Share", color: person?.color ?? SharingFrame.blue)
        host = NSHostingView(rootView: Mark(name: person?.name, whole: false))
        func panel(_ content: NSView, _ level: NSWindow.Level) -> NSPanel {
            let panel = NSPanel(contentRect: content.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.contentView = content; panel.isReleasedWhenClosed = false; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
            panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false; panel.level = level; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return panel
        }
        pointer = panel(view, .screenSaver); mark = panel(host, .statusBar)
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { if $0.keyCode == 53 { cancel(); return nil }; return $0 }
        move()
    }
    // Another app may have the keyboard while the menu-bar icon is dragged.
    static var escapePressed: Bool { CGEventSource.keyState(.combinedSessionState, key: 53) }
    func move() { if Self.escapePressed { cancel() } else { move(to: NSEvent.mouseLocation, over: DesktopWindow.underMouse()) } }
    func move(to mouse: NSPoint, over now: AimTarget?) {
        pointer.setFrameOrigin(NSPoint(x: mouse.x + 8 - view.tip.x, y: mouse.y - 8 - view.tip.y)); pointer.orderFrontRegardless()
        guard now != target else { return }
        target = now
        let frame: NSRect
        switch now {
        case .window(let window):
            let top = NSScreen.screens.first?.frame.height ?? 0, place = window.frame
            frame = NSRect(x: place.minX, y: top - place.maxY, width: place.width, height: place.height)
        case .display(let id):
            guard let screen = NSScreen.with(id) else { mark.orderOut(nil); return }
            frame = screen.visibleFrame
        case nil: mark.orderOut(nil); return
        }
        if case .display = now { host.rootView = Mark(name: person?.name, whole: true) } else { host.rootView = Mark(name: person?.name, whole: false) }
        mark.setFrame(frame, display: true); mark.orderFrontRegardless()
    }
    func close() { if let escape = escape { NSEvent.removeMonitor(escape) }; escape = nil; pointer.close(); mark.close() }
}

// MARK: Behaviour

extension RelayApp {
    func buildMainWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 500), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Team Relay"; window.isReleasedWhenClosed = false; window.contentMinSize = NSSize(width: 320, height: 380)
        window.contentView = NSHostingView(rootView: MainView(model: model))
        window.center(); window.setFrameAutosaveName("main"); mainWindow = window
    }

    @objc func showMain() {
        guard let window = mainWindow else { return }
        loadPeople(); loadActivity(); NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
    @objc func showWatched() {
        guard let window = viewerWindow else { showMain(); return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func syncModel() {
        model.set(\.enrolled, enrolled); model.set(\.running, running); model.set(\.busy, busy)
        model.set(\.incoming, pending.map {
            let text = $0["prompt_preview"] as? String ?? "", person = $0["requires_person"] as? Bool ?? false
            return Incoming(id: $0["request_id"] as? String ?? "", name: $0["requester_display_name"] as? String ?? "A teammate", title: $0["title"] as? String ?? "Request for your agent", isScreen: person && ScreenInvite(text) != nil, forPerson: person, about: RequestDetails($0["context"]).short)
        })
        if let window = viewerWindow, let watched = watched { model.set(\.watching, Watching(name: watched.name, minimized: window.isMiniaturized, viaRelay: watched.viaRelay)) } else { model.set(\.watching, nil) }
        NSApp.dockTile.badgeLabel = pending.isEmpty ? nil : "\(pending.count)"
    }

    func loadPeople(then done: @escaping () -> Void = {}) {
        afterPeople.append(done)
        guard enrolled, !loadingPeople else { return }
        loadingPeople = true
        call(["teammates"]) { result in
            self.loadingPeople = false
            defer { let waiting = self.afterPeople; self.afterPeople = []; waiting.forEach { $0() } }
            guard case .success(let value) = result else {
                // Nobody can be reached now, so offer no one as if they could.
                if case .failure(let error) = result { self.model.set(\.problem, error.localizedDescription) }
                self.model.set(\.people, self.model.people.map { Person(id: $0.id, name: $0.name, device: $0.device, online: false) }); return
            }
            self.model.set(\.problem, nil); self.model.set(\.peopleLoaded, true)
            self.agents = (value as? [String: Any])?["agents"] as? [[String: Any]] ?? []
            self.model.set(\.people, self.agents.map {
                Person(id: $0["agent_id"] as? String ?? "", name: $0["display_name"] as? String ?? "Teammate", device: $0["device_name"] as? String ?? "", online: $0["online"] as? Bool ?? false)
            }.sorted { ($0.online ? 0 : 1, $0.name, $0.id) < ($1.online ? 0 : 1, $1.name, $1.id) })
        }
    }

    func loadActivity() {
        call(["activity"]) { result in
            guard case .success(let value) = result else { return }
            self.model.set(\.activity, ((value as? [String: Any])?["entries"] as? [[String: Any]] ?? []).compactMap(Activity.init))
            self.sawActivity(); self.announceAnswers()
        }
    }
    var readingActivity: Bool { NSApp.isActive && mainWindow?.isVisible == true && mainWindow?.isMiniaturized == false && model.tab == .activity && model.choosing == nil }
    // An answer counts as read once its row was in view in the front app.
    func sawActivity() {
        guard readingActivity else { return }
        if let stamp = model.activity.first(where: { !$0.sent })?.stamp, stamp != model.seenActivity {
            UserDefaults.standard.set(stamp, forKey: "seenActivity")
            DispatchQueue.main.async { self.model.seenActivity = stamp }
        }
        let ids = model.activity.filter { $0.unread && model.onScreen.contains($0.id) }.map { $0.id }
        guard model.canForget, !markingRead, !ids.isEmpty else { return } // Otherwise at the next refresh.
        markingRead = true
        call(["activity-read"] + ids) { result in
            self.markingRead = false
            if case .success = result { self.loadActivity() }
        }
    }
    func forget(_ items: [Activity]) {
        guard !items.isEmpty else { return }
        call(["activity-remove"] + items.map { $0.id }) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.loadActivity()
        }
    }
    func cancelSent(_ item: Activity) {
        call(["cancel-request", item.id]) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            // The receiver hears of it from the relay a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.loadActivity() }
        }
    }
    func stopRun(_ item: Activity, failed: @escaping () -> Void) {
        call(["stop-request", item.id]) { result in
            if case .failure(let error) = result { failed(); self.showError(error.localizedDescription) }
            self.loadActivity()
        }
    }

    // MARK: Telling the person an answer came

    func announceAnswers() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let told = Set(UserDefaults.standard.stringArray(forKey: "announced") ?? []), unread = model.activity.filter { $0.unread }
        let fresh = unread.filter { !told.contains($0.id) }
        guard !fresh.isEmpty else { return }
        UserDefaults.standard.set(unread.map { $0.id }, forKey: "announced")
        if readingActivity { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in
            guard allowed else { return } // The dot on Activity still shows it.
            let content = UNMutableNotificationContent()
            content.title = fresh.count == 1 ? fresh[0].headline : "\(fresh.count) of your requests finished"
            content.body = fresh.count == 1 ? fresh[0].title : "Open Activity to read them"
            content.sound = .default
            center.add(UNNotificationRequest(identifier: fresh[0].id, content: content, trigger: nil))
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .sound]) }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async { self.model.tab = .activity; self.showMain(); done() }
    }
    func copyResume(_ item: Activity) -> Bool {
        // A fork: the original continues when this teammate asks again, and what
        // is typed here must not reach them. The session ID comes from the runtime; only ever paste a plain one into a shell.
        guard let session = UUID(uuidString: item.session)?.uuidString.lowercased(), let folder = item.folder.isEmpty ? info["work_dir"] as? String : item.folder else { showError("This session cannot be continued from here."); return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("cd '\(folder.replacingOccurrences(of: "'", with: "'\\''"))' && claude --resume \(session) --fork-session", forType: .string)
        return true
    }
    func tell(_ title: String, _ detail: String) { model.choosing = nil; model.notice = Notice(title: title, detail: detail); showMain() }

    func open(_ id: String) {
        guard let notice = pending.first(where: { $0["request_id"] as? String == id }) else { return }
        let invite = notice["requires_person"] as? Bool == true ? ScreenInvite(notice["prompt_preview"] as? String ?? "") : nil
        if let invite = invite { joinScreen(notice, invite, name: notice["requester_display_name"] as? String ?? "A teammate") } else { showApproval(notice) }
    }
    func decline(_ id: String) {
        if let notice = pending.first(where: { $0["request_id"] as? String == id }) { decide(notice, action: ["deny", id]) }
    }

    // MARK: Choosing what to share

    func mayCapture() -> Bool {
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() { return true }
        // The first time, macOS shows its own question.
        if !UserDefaults.standard.bool(forKey: "askedToCapture") {
            UserDefaults.standard.set(true, forKey: "askedToCapture")
            model.notice = Notice(title: "Allow Team Relay to record your screen", detail: "Turn it on in System Settings → Privacy & Security → Screen Recording, then reopen Team Relay.")
            return false
        }
        let alert = NSAlert(); alert.messageText = "Allow Team Relay to record your screen"
        alert.informativeText = "Turn on Team Relay in System Settings, then quit and reopen it. Nothing is shared until you pick a teammate and they join."
        alert.addButton(withTitle: "Open System Settings"); alert.addButton(withTitle: "Not now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
        return false
    }

    func choose(_ person: Person) {
        guard screenHost == nil, mayCapture() else { return }
        model.choices = nil; model.choosing = person
        let displays = NSScreen.screens.map { Choice(id: "display \($0.displayID)", title: NSScreen.screens.count == 1 ? "Entire screen" : $0.localizedName, detail: "Everything on it", source: .display($0.displayID)) }
        guard #available(macOS 14.0, *) else { model.choices = displays; return }
        Task { @MainActor in
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let own = ProcessInfo.processInfo.processIdentifier
            let windows = (content?.windows ?? []).filter { $0.windowLayer == 0 && $0.frame.width >= 120 && $0.frame.height >= 80 && $0.owningApplication?.processID != own && $0.owningApplication != nil }
            var choices = windows.map { window -> Choice in
                let app = window.owningApplication?.applicationName ?? "", title = window.title ?? ""
                return Choice(id: "window \(window.windowID)", title: title.isEmpty ? app : title, detail: app, source: .window(window))
            }
            choices = displays + choices
            choices.append(Choice(id: "picker", title: "Another window…", detail: "Hidden or full screen", source: .picker))
            guard self.model.choosing == person else { return }
            self.model.choices = choices
            for choice in choices {
                let filter: SCContentFilter
                switch choice.source {
                case .window(let window): filter = SCContentFilter(desktopIndependentWindow: window)
                case .display(let id):
                    guard let display = content?.displays.first(where: { $0.displayID == id }) else { continue }
                    filter = SCContentFilter(display: display, excludingWindows: [])
                case .picker: continue
                }
                let config = SCStreamConfiguration(), size = filter.contentRect.size, k = 300 / max(size.width, size.height, 1)
                config.width = max(2, Int(size.width * k)); config.height = max(2, Int(size.height * k)); config.showsCursor = false
                let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard self.model.choosing == person else { return }
                if let index = self.model.choices?.firstIndex(where: { $0.id == choice.id }) { self.model.choices?[index].image = image }
            }
        }
    }

    func share(_ choice: Choice, with person: Person) {
        model.choosing = nil
        guard let agent = agents.first(where: { $0["agent_id"] as? String == person.id }) else { showError("\(person.name) is no longer in your team."); return }
        switch choice.source {
        case .display(let id):
            guard let screen = NSScreen.with(id) else { showError("That display is no longer connected."); return }
            share(with: agent, what: choice.title, display: id, on: screen) { $0.capture(displayID: id) }
        case .window(let window): if #available(macOS 14.0, *) { share(window, title: choice.title, with: agent) }
        case .picker: if #available(macOS 14.0, *) { pickWindow(for: agent) }
        }
    }

    @available(macOS 14.0, *)
    func share(_ window: SCWindow, title: String, with agent: [String: Any]) {
        guard let screen = mainWindow?.screen ?? NSScreen.main else { return }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        share(with: agent, what: title, display: nil, windowID: window.windowID, on: screen) { $0.capture(window: filter) }
    }

    // MARK: Dropping a pointer on a window

    func startAim(_ person: Person?, cancelled: @escaping () -> Void) {
        endAim(dropped: false)
        guard screenHost == nil else { cancelled(); return }
        loadPeople()
        let online = model.people.filter(\.online), person = person ?? (online.count == 1 ? online[0] : nil)
        model.notice = nil; model.aiming = person
        aim = PointerAim(person) { [weak self] in cancelled(); self?.endAim(dropped: false) }
    }

    func endAim(dropped: Bool) {
        guard let aim = aim else { return }
        self.aim = nil; model.aiming = nil; aim.close()
        guard dropped, let target = aim.target, mayCapture() else { return }
        if let person = aim.person { share(target, with: person.id); return }
        loadPeople {
            let online = self.model.people.filter(\.online)
            if online.count == 1 { self.share(target, with: online[0].id); return }
            if online.isEmpty { self.tell("Nobody is online", "You can share once a teammate’s Mac is on and connected."); return }
            let menu = NSMenu(); menu.autoenablesItems = false
            menu.addItem(withTitle: "Who should see it?", action: nil, keyEquivalent: "").isEnabled = false
            for person in online {
                let entry = menu.addItem(withTitle: person.name, action: #selector(RelayApp.pickedPerson), keyEquivalent: "")
                entry.target = self; entry.representedObject = person.id
            }
            self.dropped = target
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
    @objc func pickedPerson(_ sender: NSMenuItem) {
        if let target = dropped, let id = sender.representedObject as? String { dropped = nil; share(target, with: id) }
    }

    func share(_ target: AimTarget, with id: String) {
        guard let agent = agents.first(where: { $0["agent_id"] as? String == id }), agent["online"] as? Bool == true else { showError("That teammate went offline."); return }
        switch target {
        case .display(let id):
            guard let screen = NSScreen.with(id) else { showError("That display is no longer connected."); return }
            share(with: agent, what: "Entire screen", display: id, on: screen) { $0.capture(displayID: id) }
        case .window(let target):
            guard #available(macOS 14.0, *) else { return }
            Task { @MainActor in
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                    guard let window = content.windows.first(where: { $0.windowID == target.id }) else { self.showError("That window has closed."); return }
                    self.share(window, title: target.title, with: agent)
                } catch { self.showError("Could not share that window. \(error.localizedDescription)") }
            }
        }
    }
}
