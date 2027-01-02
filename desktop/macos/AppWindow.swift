import AppKit
import ScreenCaptureKit
import SwiftUI
import UserNotifications

// The one window: requests and people on the left, what is open on the right.

struct Person: Identifiable, Equatable {
    let id: String, name: String, device: String, online: Bool
    var paused = false // Online, but takes no requests now.
    var pet: Pet? // Not from an older version, or when they turned it off.
    var reachable: Bool { online && !paused }
    var color: NSColor { Person.color(name) }

    // Each person keeps one colour for their pointer and their row.
    static func color(_ name: String) -> NSColor {
        let palette: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.20, 0.50), (0.08, 0.46, 0.39), (0.48, 0.30, 0.80), (0.70, 0.32, 0.06), (0.20, 0.43, 0.70), (0.38, 0.44, 0.08)]
        let (r, g, b) = palette[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % palette.count]
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}
struct Sharing: Equatable { var name: String, what: String, joined = false, viaRelay = false, microphone = false }
struct Watching: Equatable { var name: String, minimized: Bool, viaRelay: Bool, microphone = false }
struct Incoming: Identifiable, Equatable {
    let id: String, agent: String, name: String, title: String, preview: String, isScreen: Bool, forPerson: Bool, readsOnly: Bool, about: String, project: String, sent: Date?, expires: Date?, saved: String
    private let details: [[String]]
    var facts: [(String, String)] { details.map { ($0[0], $0[1]) } }
    init(_ notice: [String: Any]) {
        id = notice["request_id"] as? String ?? ""; agent = notice["requester_agent_id"] as? String ?? ""; name = notice["requester_display_name"] as? String ?? "A teammate"; title = notice["title"] as? String ?? "Request for your agent"
        preview = notice["prompt_preview"] as? String ?? ""; forPerson = notice["requires_person"] as? Bool ?? false; isScreen = forPerson && ScreenInvite(preview) != nil
        let modes = (notice["requested_access"] as? [[String: Any]] ?? []).map { $0["mode"] as? String }
        readsOnly = !modes.isEmpty && modes.allSatisfy { $0 == "read_only" }
        let context = RequestDetails(notice["context"]); about = context.short; project = context.project; details = context.facts
        sent = goDate(notice["created_at"] as? String ?? ""); expires = goDate(notice["expires_at"] as? String ?? ""); saved = notice["saved_approval"] as? String ?? ""
    }
    var queued: Bool { saved == "queued" } // A saved approval starts it once the agent has room.
}
// The whole request, which the notice only previews.
struct Proposal: Equatable {
    let prompt: String, files: [String], access: [String]
    var continues: AnswerPlace? // Where earlier questions in this conversation were answered.
}
struct AnswerPlace: Equatable { let runtime: String, folder: String }
// One of this person's own chats, and the folders they have them in.
struct OwnChat: Identifiable, Equatable { let id: String, title: String, folder: String, updated: Date }
struct Project: Identifiable, Equatable {
    let name: String, folder: String, repository: String, usual: Bool, chats: [OwnChat]
    var id: String { folder }
    init(folder: String) { self.folder = folder; name = (folder as NSString).lastPathComponent; repository = ""; usual = false; chats = [] }
    init(_ value: [String: Any]) {
        name = value["name"] as? String ?? ""; folder = value["folder"] as? String ?? ""; repository = value["project"] as? String ?? ""; usual = value["usual"] as? Bool ?? false
        chats = (value["chats"] as? [[String: Any]] ?? []).map { OwnChat(id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "", folder: $0["folder"] as? String ?? "", updated: goDate($0["updated_at"] as? String ?? "") ?? .distantPast) }
    }
    // The one a request is about: the same repository, or else the only one of
    // that name, which is usually a fork.
    static func about(_ repository: String, in projects: [Project]) -> Project? {
        guard !repository.isEmpty else { return nil }
        if let same = projects.first(where: { $0.repository.lowercased() == repository.lowercased() }) { return same }
        let name = (repository as NSString).lastPathComponent.lowercased()
        let named = projects.filter { ($0.repository as NSString).lastPathComponent.lowercased() == name }
        return named.count == 1 ? named[0] : nil
    }
}
struct Pause: Equatable {
    let until: Date? // Nil until the person resumes.
    init?(_ value: Any?) { guard let value = value as? [String: Any] else { return nil }; until = goDate(value["until"] as? String ?? "") }
    var over: Bool { until.map { $0 <= Date() } ?? false }
    var title: String { until.map { "Paused until \(clock($0))" } ?? "Paused until you resume" }
}
struct Connecting: Equatable { let id: String, name: String }
struct Notice: Equatable { let title: String, detail: String; var link: URL? }
enum Place: Hashable { case request(String), person(String), settings }
// What a request is about, as its sender's app reported it.
struct RequestDetails {
    let project: String, branch: String, about: String, app: String
    init(_ value: Any?) {
        let value = value as? [String: Any] ?? [:]
        func text(_ key: String) -> String { value[key] as? String ?? "" }
        branch = text("branch"); app = text("app")
        // github.com/owner/name/pull/389 reads better as PR #389, and names the
        // project when the sender's app did not.
        let parts = text("about").split(separator: "/").map(String.init).filter { !["https:", "http:"].contains($0) }
        let kind = parts.lastIndex { ["pull", "issues"].contains($0) }
        if let i = kind, i + 1 < parts.count, let number = Int(parts[i + 1].prefix { $0.isNumber }) { about = (parts[i] == "pull" ? "PR #" : "Issue #") + "\(number)" } else { about = text("about") }
        if text("project").isEmpty, kind == 3 { project = parts[..<3].joined(separator: "/") } else { project = text("project") }
    }
    var short: String { [(project as NSString).lastPathComponent, about].filter { !$0.isEmpty }.joined(separator: ", ") }
    var facts: [[String]] { [["Project", project], ["Branch", branch], ["About", about], ["Sent from", app]].filter { !$0[1].isEmpty } }
}
// Go writes nanoseconds, which the formatter does not accept.
func goDate(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text.replacingOccurrences(of: "\\.[0-9]+", with: "", options: .regularExpression)) }
func clock(_ date: Date) -> String { Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.day().month(.abbreviated).hour().minute()) }
struct Activity: Identifiable, Equatable {
    let sent: Bool, unread: Bool, forPerson: Bool, about: String
    // The requester here is the person on the other side: who asked, or who was asked.
    let id: String, requester: String, title: String, status: String, byPerson: Bool, approval: String, folder: String, policy: String, runtime: String, session: String, answer: String, error: String
    let started: Date, finished: Date?, steps: [Step]

    init?(_ value: [String: Any]) {
        steps = Step.list(value["steps"])
        func text(_ key: String) -> String { value[key] as? String ?? "" }
        guard let started = goDate(text("started_at")), !text("request_id").isEmpty else { return nil }
        id = text("request_id"); title = text("title"); status = text("status")
        sent = value["sent"] as? Bool ?? false
        let other = text(sent ? "recipient" : "requester"); requester = other.isEmpty ? "A teammate" : other
        unread = value["unread"] as? Bool ?? false; forPerson = value["requires_person"] as? Bool ?? false; about = RequestDetails(value["context"]).short
        byPerson = value["answered_by_person"] as? Bool ?? false; approval = text("approval"); runtime = text("runtime"); session = text("session_id"); folder = text("work_dir"); policy = text("policy")
        answer = text("answer"); error = text("error"); self.started = started; finished = goDate(text("finished_at"))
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
    // The same for a request to this Mac, short enough for the list.
    var outcome: String {
        switch status {
        case "rejected": return "You declined"
        case "expired": return "It expired"
        case "cancelled": return "Stopped"
        case "failed": return "Your agent didn’t finish"
        default: return byPerson ? "You replied to \(requester)" : "Your agent answered \(requester)"
        }
    }
    var summary: String {
        if sent { return headline + "." }
        if status == "rejected" { return "You declined it." }
        if status == "expired" { return "It expired before you answered." }
        let agent = ["claude-code": "Claude Code", "codex": "Codex"][runtime] ?? "Your agent"
        if byPerson { return "You replied yourself." }
        let allowed = approval == "ask_always" ? "You allowed it once. " : "Your saved approval allowed it. "
        if status == "accepted" { return allowed + "It starts by itself as soon as \(agent) has room." }
        guard let finished = finished else { return allowed + "\(agent) is working on it." }
        if status == "cancelled" { return allowed + "It was cancelled before \(agent) finished." }
        if status == "failed" { return allowed + "\(agent) did not finish." }
        let seconds = max(1, Int(finished.timeIntervalSince(started).rounded()))
        let time = seconds < 60 ? "\(seconds) second\(seconds == 1 ? "" : "s")" : "\(seconds / 60) minute\(seconds / 60 == 1 ? "" : "s")"
        return allowed + "\(agent) ran for \(time)."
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
    @Published var locked = false // Nothing can be decided until the agent is free.
    @Published var people: [Person] = []
    @Published var peopleLoaded = false
    @Published var problem: String?  // Why teammates could not be listed.
    @Published var connecting: Connecting?
    @Published var sharing: Sharing?
    @AppStorage("shareMicrophone") var wantsMicrophone = false
    @Published var watching: Watching?
    @Published var incoming: [Incoming] = []
    @Published var choosing: Person?
    @Published var choices: [Choice]?
    @Published var aiming: Person? // Their pointer is being dragged to a window now.
    @Published var pause: Pause? // Set while this person takes no requests.
    @Published var reminders: [String: Date] = [:] // Requests to be reminded of, and when.
    @Published var pet: OwnPet?
    var looks: [String: Pet] = [:] // The last known pet of each teammate, by agent and by name.
    var bannered = Set<String>() // Requests that a banner told about, so that no pet says it again.
    @Published var notice: Notice?   // Something ended; stays until dismissed.
    @Published var place: Place? { didSet { if place != oldValue { app.opened() } } }
    @Published var settingsTab = SettingsTab.general
    @Published var agent = AgentInfo()
    @Published var runtimes: [String] = [] // Agents installed on this Mac.
    @Published var settingUp = false
    @Published var ownSkills = false // Edited by this person, so an update left them.
    @Published var startProblem: String?
    @Published var phones: [Phone]? // Nil, like grants, while they cannot be read.
    @Published var pairing: PhonePairing?
    @Published var grants: [Grant]? // Nil while they cannot be read.
    @Published var report: Notice? // The log or the setup check.
    @Published var notificationsOff = false
    @Published var proposals: [String: Proposal] = [:]
    @Published var projects: [Project]? // Nil until read for the first time.
    @Published var unreadable: [String: String] = [:] // Why a whole request could not be loaded.
    @Published var drafts: [String: String] = [:] // Replies being written.
    @Published var decided: [String: Incoming] = [:] // Until the receiver lists them.
    @Published var activity: [Activity] = []
    unowned let app: RelayApp
    init(app: RelayApp) { self.app = app }
    var canForget: Bool { running && !locked } // The receiver keeps the list.
    func later(_ item: Incoming) -> Bool { reminders[item.id] != nil }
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
        Group {
            if let problem = model.startProblem {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Team Relay could not read its settings").font(.title2.weight(.semibold))
                    Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Try again") { model.app.start(atLogin: false) }.buttonStyle(.borderedProminent)
                }.padding(28).frame(maxWidth: 520, maxHeight: .infinity, alignment: .topLeading)
            }
            else if !model.loaded { ProgressView("Checking your connection…").controlSize(.small) }
            else if !model.enrolled { VStack(spacing: 0) { Banners(model: model); JoinView(model: model) } }
            else {
                HStack(spacing: 0) {
                    Sidebar(model: model).frame(width: 240)
                    Divider()
                    VStack(spacing: 0) { Banners(model: model); detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
                }
            }
        }.frame(minWidth: 740, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
    }

    @ViewBuilder private var detail: some View {
        switch model.place {
        case .settings: SettingsView(model: model)
        case .person(let id): if let person = model.people.first(where: { $0.id == id }) { PersonPane(model: model, person: person).id(id) } else { nothing }
        case .request(let id):
            if let item = model.incoming.first(where: { $0.id == id }) { if item.isScreen { InvitePane(model: model, item: item) } else { ApprovePane(model: model, item: item).id(id) } }
            else if let item = model.activity.first(where: { $0.id == id }) { ActivityPane(model: model, item: item).id(id) }
            else if let item = model.decided[id] { Pane(title: item.title, detail: item.name) { ProgressView("Sending your choice…").controlSize(.small) } }
            else { nothing }
        case nil: nothing
        }
    }
    private var nothing: some View {
        VStack(spacing: 4) {
            Text(model.people.isEmpty ? "No teammates yet" : "Nothing selected").font(.title3.weight(.semibold))
            Text(model.people.isEmpty ? "Teammates appear on the left once they connect. To add someone, ask your admin for an invitation." : "Choose a request or a person on the left.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: 340).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// What needs saying whatever is open.
private struct Banners: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 8) {
            if let notice = model.notice {
                banner(notice.title, notice.detail, .secondary) { if let link = notice.link { Link("Open System Settings", destination: link) }; Button("Dismiss") { model.notice = nil } }
            }
            if model.enrolled && !model.running { banner("You’re disconnected", "Teammates can’t reach you.", .orange) { Button("Connect") { model.app.performService("start") }.buttonStyle(.borderedProminent) } }
            else if model.enrolled, let pause = model.pause {
                banner(pause.title, "Teammates can’t send you requests or show you a screen. You can still ask them.", .secondary) { ResumeButton(model: model) }
            }
            if model.enrolled && model.running, let problem = model.problem {
                banner("Can’t reach the server", problem, .orange) { Button("Try again") { model.app.loadPeople() }; Button("Connection…") { model.settingsTab = .connection; model.place = .settings } }
            }
        }.padding(.horizontal, 20).padding(.top, model.notice != nil || model.enrolled && (!model.running || model.pause != nil || model.problem != nil) ? 14 : 0)
    }
    private func banner<Actions: View>(_ title: String, _ detail: String, _ color: Color, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) { Text(title).fontWeight(.semibold); Text(detail).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 8)
            actions()
        }.padding(.horizontal, 12).padding(.vertical, 9).background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8)).accessibilityElement(children: .contain)
    }
}

// MARK: The list on the left

private struct Sidebar: View {
    @ObservedObject var model: AppModel
    private var working: [Activity] { model.activity.filter(\.working) }
    private var waiting: [Activity] { model.activity.filter { $0.finished == nil && !$0.working } }
    private var needsYou: [Incoming] { model.incoming.filter { !$0.queued && !model.later($0) } }
    private var later: [Incoming] { model.incoming.filter { !$0.queued && model.later($0) } }
    private var queued: [Incoming] { model.incoming.filter { $0.queued } }
    private var earlier: [Activity] { model.activity.filter { $0.finished != nil } }
    var body: some View {
        // A row that moves to another section leaves the list for a moment. What
        // is open must stay open then, so only a real choice counts.
        List(selection: Binding(get: { model.place }, set: { if let place = $0 { model.place = place } })) {
            if !needsYou.isEmpty { Section("Needs you") { ForEach(needsYou) { row(.request($0.id), $0.name, $0.isScreen ? "Wants to show you a screen" : $0.title, $0.name + ($0.about.isEmpty ? "" : ", " + $0.about)) } } }
            if !later.isEmpty { Section("Later") { ForEach(later) { item in row(.request(item.id), item.name, item.isScreen ? "Wants to show you a screen" : item.title, "Reminds you at \(clock(model.reminders[item.id] ?? Date()))") } } }
            if !working.isEmpty { Section("Working now") { ForEach(working) { row(.request($0.id), $0.requester, $0.title, $0.sent ? "\($0.requester)’s agent, for you" : $0.status == "accepted" ? "For \($0.requester), starts by itself" : "Your agent, for \($0.requester)", spins: $0.sent || $0.status != "accepted") } } }
            if !waiting.isEmpty || !queued.isEmpty { Section("Waiting") {
                ForEach(queued) { row(.request($0.id), $0.name, $0.title, "\($0.name), starts by itself") }
                ForEach(waiting) { row(.request($0.id), $0.requester, $0.title, "For \($0.requester) to \($0.forPerson ? "answer" : "allow it")") }
            } }
            Section("People") {
                if model.people.isEmpty { Text(model.peopleLoaded ? "Nobody else yet" : "Looking for your teammates…").foregroundStyle(.secondary) }
                ForEach(model.people) { PersonRow(model: model, person: $0).tag(Place.person($0.id)) }
            }
            if !earlier.isEmpty {
                Section { ForEach(earlier) { item in
                    row(.request(item.id), item.requester, item.title, item.sent ? item.headline : item.outcome, unread: item.unread)
                        .contextMenu { Button("Remove") { model.app.forget([item]) }.disabled(!model.canForget) }
                } } header: {
                    HStack {
                        Text("Earlier"); Spacer()
                        Button("Clear") { model.app.forget(earlier.filter { !$0.unread }) }.buttonStyle(.link).disabled(!model.canForget || earlier.allSatisfy(\.unread))
                            .help(model.canForget ? "Clear these from this Mac. Answers you haven’t read stay." : "You can clear these when your agent is free and you are connected")
                            .padding(.trailing, 14)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { bottom }
    }

    private func row(_ place: Place, _ person: String, _ title: String, _ detail: String, spins: Bool = false, unread: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Pointer(person: person, selected: model.place == place).padding(.top, 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                HStack(spacing: 5) { if spins { ProgressView().controlSize(.mini) }; Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
            if unread { Circle().fill(model.place == place ? Color.white : Color.accentColor).frame(width: 7, height: 7).padding(.top, 6).accessibilityLabel("New") }
        }.padding(.vertical, 2).accessibilityElement(children: .combine).help(title).tag(place)
    }

    private var bottom: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if let sharing = model.sharing {
                line(sharing.joined ? "\(sharing.name) can see" : "Waiting for \(sharing.name)", sharing.what + (sharing.microphone ? ", with your voice" : "") + (sharing.viaRelay ? ", via relay" : "")) { Button(sharing.joined ? "Stop" : "Cancel") { model.app.stopSharing() } }
            }
            if let watching = model.watching {
                line("\(watching.name)’s screen", (watching.minimized ? "Minimized, still live" : "Open") + (watching.microphone ? ", with your voice" : "") + (watching.viaRelay ? ", via relay" : "")) { Button("Show") { model.app.showWatched() } }
            }
            if model.notificationsOff {
                line("Notifications are off", "macOS blocks them") { Link("Fix…", destination: notificationSettings) }
            }
            HStack {
                Button { model.place = .settings } label: { Label("Settings", systemImage: "gearshape").padding(.horizontal, 8).padding(.vertical, 5).background(model.place == .settings ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityAddTraits(model.place == .settings ? .isSelected : [])
                Spacer()
                Circle().fill(model.running && model.problem == nil && model.pause == nil ? Color.green : .orange).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(!model.running ? "Disconnected" : model.problem != nil ? "Server away" : model.pause != nil ? "Paused" : "Connected").font(.callout).foregroundStyle(.secondary)
            }.padding(.leading, 6).padding(.trailing, 14)
        }.padding(.bottom, 9).background(.bar)
    }
    private func line<Action: View>(_ title: String, _ detail: String, @ViewBuilder action: () -> Action) -> some View {
        HStack { VStack(alignment: .leading, spacing: 0) { Text(title).fontWeight(.semibold).lineLimit(1); Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1) }; Spacer(minLength: 4); action() }.padding(.horizontal, 14).accessibilityElement(children: .contain)
    }
}

private struct Pointer: View {
    let person: String, selected: Bool
    var online = true
    @Environment(\.controlActiveState) private var window
    var body: some View { PointerShape().fill(selected && window == .key ? Color.white : online ? Color(nsColor: Person.color(person)) : Color.secondary.opacity(0.5)).frame(width: 13, height: 16).accessibilityHidden(true) }
}

private struct PersonRow: View {
    @ObservedObject var model: AppModel
    let person: Person
    private var canShare: Bool { canShareWindows && person.reachable && model.sharing == nil }
    var body: some View {
        HStack(spacing: 8) {
            Pointer(person: person.name, selected: model.place == .person(person.id), online: person.online)
                .opacity(model.aiming == person ? 0.2 : 1) // It is with the mouse now.
                .overlay { PointerHandle(app: model.app, person: person, enabled: canShare).padding(-5).help(canShare ? "Drag onto a window to show it to \(person.name)" : "") }
            Text(person.name).lineLimit(1)
            Spacer(minLength: 0)
            if !person.reachable { Text(person.online ? "Paused" : "Offline").font(.callout).foregroundStyle(.secondary) }
        }.padding(.vertical, 2).accessibilityElement(children: .combine)
    }
}

// MARK: What is open on the right

// A title, what is under it, and buttons that stay in view.
private struct Pane<Content: View, Footer: View>: View {
    let title: String, detail: String
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.title2.weight(.semibold)).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                        if !detail.isEmpty { Text(detail).foregroundStyle(.secondary) }
                    }
                    content
                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: 640, alignment: .leading).padding(22).frame(maxWidth: .infinity, alignment: .leading)
            }
            if Footer.self != EmptyView.self { Divider(); footer.padding(.horizontal, 22).padding(.vertical, 12) }
        }
    }
}
extension Pane where Footer == EmptyView {
    init(title: String, detail: String, @ViewBuilder content: () -> Content) { self.title = title; self.detail = detail; self.content = content(); footer = EmptyView() }
}

private struct Quote: View {
    let text: String, person: String
    var body: some View {
        Text(verbatim: text).textSelection(.enabled).padding(.leading, 13)
            .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: Person.color(person))).frame(width: 3) }
    }
}

private struct Facts: View {
    let facts: [(String, String)]
    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 4) {
            ForEach(facts.filter { !$0.1.isEmpty }, id: \.0) { fact in GridRow { Text(fact.0).foregroundStyle(.secondary); Text(verbatim: fact.1).textSelection(.enabled) } }
        }
    }
}

private struct RemindMenu: View {
    @ObservedObject var model: AppModel
    let item: Incoming
    // None after it expires.
    private var choices: [(String, TimeInterval)] { [("In 15 minutes", 900), ("In 1 hour", 3600), ("In 3 hours", 10800)].filter { Date().addingTimeInterval($0.1 + 60) < item.expires ?? .distantFuture } }
    var body: some View {
        // One that starts by itself does not wait for this person.
        if !item.queued, model.later(item) || !choices.isEmpty {
            Menu("Remind me") {
                ForEach(choices, id: \.1) { choice in Button(choice.0) { model.app.remind(item.id, at: Date().addingTimeInterval(choice.1)) } }
                if model.later(item) { Divider(); Button("Don’t remind me") { model.app.remind(item.id, at: nil) } }
            }.fixedSize().help("\(item.name) isn’t told, and still waits for you.")
        }
    }
}

struct ResumeButton: View {
    @ObservedObject var model: AppModel
    var body: some View {
        // Only this app may undo the pause during a run, not the run itself.
        Button("Resume") { model.app.resume() }.disabled(model.locked).help(model.locked ? "You can resume when your agent has finished its current work." : "Take requests again")
    }
}

// The receiver takes no decision that a teammate's run could have made. It learns
// to know this app while nothing runs, so this shows only until then.
private struct AfterThisRun: View {
    var body: some View { Text("Your agent was already working when you opened Team Relay. This once, you can choose only when it finishes.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

private struct ApprovePane: View {
    @ObservedObject var model: AppModel
    let item: Incoming
    @State private var level = "ask_always"
    @State private var replying: Bool
    @State private var project: Project? // Set once, so that it never changes under a click.
    @State private var runtime = ""
    @State private var ownChat = false
    @State private var chat: OwnChat?
    @State private var search = ""
    @State private var elsewhere = false // Leaves the chat this conversation was in.
    init(model: AppModel, item: Incoming) { self.model = model; self.item = item; _replying = State(initialValue: item.forPerson || model.drafts[item.id]?.isEmpty == false) }

    private var proposal: Proposal? { model.proposals[item.id] }
    private var reply: String { model.drafts[item.id] ?? "" }
    private var readOnly: Bool { model.agent.permission == "read_only" || item.readsOnly }
    private var mayEdit: Bool { !readOnly && model.agent.permission == "guarded_write" }
    private var usual: Project { model.projects?.first { $0.usual } ?? Project(folder: model.agent.folder) }
    private var continues: AnswerPlace? { elsewhere ? nil : proposal?.continues }
    // Codex cannot promise that it only reads.
    private var agents: [String] { ["claude-code", "codex"].contains(model.agent.runtime) ? model.runtimes.filter { $0 == model.agent.runtime || $0 != "codex" || !readOnly } : [] }
    private var copies: Bool { ownChat && runtime == "claude-code" && continues == nil }
    private var folder: String { continues?.folder ?? (copies ? chat?.folder : nil) ?? project?.folder ?? usual.folder }
    // Longer approvals are only for the usual project and agent.
    private var once: Bool {
        if let continues { return continues.runtime != model.agent.runtime || ![usual.folder, model.agent.folder].contains(continues.folder) }
        return copies || runtime != model.agent.runtime || project != nil && project?.folder != usual.folder
    }
    private var approval: [String] {
        let base = ["approve", item.id, once ? "ask_always" : level]
        if continues != nil || !once && proposal?.continues == nil { return base }
        return base + [copies ? chat?.id ?? "" : "new", runtime, folder]
    }
    private var ready: Bool { !model.locked && proposal != nil && (continues != nil || project != nil && (!copies || chat != nil)) }
    private func settle() {
        guard project == nil, let projects = model.projects else { return }
        runtime = model.agent.runtime
        project = agents.isEmpty ? usual : Project.about(item.project, in: projects) ?? usual
    }

    var body: some View {
        Pane(title: item.title, detail: (item.forPerson ? "\(item.name) sent this to you" : "\(item.name) wants to ask your agent") + (item.sent.map { ", " + clock($0) } ?? "")) {
            Quote(text: proposal?.prompt ?? item.preview + (item.preview.utf8.count < 240 ? "" : "…"), person: item.name)
            // The preview is cut short, so nobody may allow it unread.
            if proposal == nil && !model.locked {
                if let problem = model.unreadable[item.id] {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) { Text("This is only the start of the request").fontWeight(.semibold); Text("The rest could not be loaded, so you can’t allow it yet. \(problem)").foregroundStyle(.secondary).textSelection(.enabled) }
                        Button("Try again") { model.app.loadRequest(item.id) }
                    }
                } else { ProgressView("Loading the whole request…").controlSize(.small) }
            }
            Facts(facts: item.facts + [("Files", (proposal?.files ?? []).joined(separator: "\n")), ("Asks for", (proposal?.access ?? []).joined(separator: "\n"))])
            if item.saved == "too_old" { Text("Your saved approval only starts requests less than 30 minutes old, so please choose.").fixedSize(horizontal: false, vertical: true) }
            if replying {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your reply").fontWeight(.semibold)
                    TextEditor(text: Binding(get: { reply }, set: { model.drafts[item.id] = $0 })).font(.body).frame(height: 110).padding(4).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary)).accessibilityLabel("Your reply")
                    Text("Your agent does not run. \(item.name) sees that you wrote this yourself.").foregroundStyle(.secondary)
                }
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                    if let before = proposal?.continues, !agents.isEmpty {
                        GridRow {
                            Text("Answer in")
                            Picker("Answer in", selection: $elsewhere) { Text("The same chat, in \((before.folder as NSString).lastPathComponent)").tag(false); Text("Somewhere else").tag(true) }.labelsHidden().fixedSize()
                        }
                    }
                    if continues == nil && !agents.isEmpty {
                        if project == nil { GridRow { Text("Answer in"); ProgressView().controlSize(.small) } } else { choices }
                    }
                    GridRow {
                        Text("Allow")
                        if once { Text("Just this once. Longer is only for a new chat with your usual project and agent.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        else {
                            Picker("Allow", selection: $level) {
                                Text("Just this once").tag("ask_always"); Text("This conversation, for 30 minutes").tag("conversation_30m")
                                Text("Always for \(item.name)").tag("teammate_always"); Text("Always for my whole team").tag("all_always")
                            }.labelsHidden().fixedSize()
                        }
                    }
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 10) {
                if item.queued { Text("You allowed \(item.name) before, so this starts by itself when your agent has finished its current work.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } else if model.locked { AfterThisRun() } else if !replying {
                    summary.fixedSize(horizontal: false, vertical: true)
                    if model.busy { Text("Your agent is working on something else. This runs at the same time, or starts by itself as soon as there is room.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                HStack {
                    Button("Decline") { model.app.decline(item.id) }.disabled(model.locked)
                    Button(replying ? "Let my agent answer" : "Reply myself") { replying.toggle() }
                    RemindMenu(model: model, item: item)
                    Spacer()
                    if replying {
                        Button("Send reply") { model.app.decide(item.id, ["reply", item.id], input: ["answer": reply]) }.buttonStyle(.borderedProminent).disabled(model.locked || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        // Never plain Return: this may open while someone types.
                        Button(once || !level.hasSuffix("always") || level == "ask_always" ? "Allow" : "Always allow") { model.app.decide(item.id, approval) }
                            .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).disabled(!ready).help("Command-Return")
                    }
                }
            }
        }.onAppear { settle() }.onChange(of: model.projects == nil) { _ in settle() }
    }

    @ViewBuilder private var choices: some View {
        GridRow {
            Text(proposal?.continues == nil ? "Answer in" : "Project")
            VStack(alignment: .leading, spacing: 4) {
                Picker("Project", selection: Binding(get: { project?.folder ?? "" }, set: pick)) {
                    ForEach(shown) { Text($0.usual ? "\($0.name) (usual)" : $0.name).tag($0.folder) }
                    Divider()
                    Text("Other folder…").tag("")
                }.labelsHidden().fixedSize()
                if let reason { Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
        if agents.count > 1 {
            GridRow {
                Text("Agent")
                Picker("Agent", selection: $runtime) { ForEach(agents, id: \.self) { Text(agentName($0)).tag($0) } }.labelsHidden().fixedSize()
            }
        }
        if runtime == "claude-code", let project, !project.chats.isEmpty {
            GridRow {
                Text("Chat")
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Chat", selection: $ownChat) { Text("A new chat").tag(false); Text("A copy of one of my chats").tag(true) }.labelsHidden().fixedSize()
                    if ownChat { ChatList(chats: project.chats, chosen: $chat, search: $search) }
                }
            }
        }
    }
    private var shown: [Project] {
        let known = model.projects ?? []
        return known + [usual, project].compactMap { $0 }.reduce(into: [Project]()) { extra, one in if !(known + extra).contains(where: { $0.folder == one.folder }) { extra.append(one) } }
    }
    private var reason: String? {
        guard let project, !item.project.isEmpty else { return nil }
        let name = (item.project as NSString).lastPathComponent
        guard let match = Project.about(item.project, in: model.projects ?? []) else { return project.folder == usual.folder ? "\(item.name) asks about \(name), which you have not used Claude Code in on this Mac." : nil }
        return match.folder == project.folder ? "\(item.name) asks about this project." : "\(item.name) asks about \(match.name)."
    }
    private func pick(_ folder: String) {
        var next = shown.first { $0.folder == folder }
        if folder.isEmpty {
            let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.prompt = "Use this folder"
            guard panel.runModal() == .OK, let path = panel.url?.path else { return }
            next = shown.first { $0.folder == path } ?? Project(folder: path)
        }
        guard let next, next.folder != project?.folder else { return }
        project = next; ownChat = false; chat = nil; search = ""
    }

    private var summary: Text {
        var text = Text("\(agentName(continues?.runtime ?? (runtime.isEmpty ? model.agent.runtime : runtime))) answers in ") + Text(verbatim: shortPath(folder)).fontWeight(.semibold) + Text(". ")
        if readOnly { text = text + Text("It can read files, not change them.") }
        else if mayEdit { text = text + Text("It can change files and run commands.").fontWeight(.semibold).foregroundColor(.orange) }
        else { text = text + Text("Your rules in config.yaml apply.") }
        if copies { return text + Text(" Anything in that chat can end up in the answer, now and later in this conversation.").foregroundColor(.orange) }
        if once { return text }
        switch level {
        case "conversation_30m": return text + Text(" For 30 minutes, more questions in this conversation start without asking you.").foregroundColor(.orange)
        case "teammate_always": return text + Text(" \(item.name)’s future questions start without asking you.").foregroundColor(.orange)
        case "all_always": return text + Text(" Anyone on your team can ask without you being asked.").foregroundColor(.orange)
        default: return text
        }
    }
}

private struct ChatList: View {
    let chats: [OwnChat]
    @Binding var chosen: OwnChat?
    @Binding var search: String
    private var found: [OwnChat] { search.isEmpty ? chats : chats.filter { $0.title.localizedCaseInsensitiveContains(search) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if chats.count > 5 { TextField("Search your chats", text: $search).textFieldStyle(.roundedBorder) }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(found) { chat in
                        Button { chosen = chat } label: {
                            HStack(spacing: 8) {
                                Image(systemName: chosen == chat ? "checkmark.circle.fill" : "circle").foregroundStyle(chosen == chat ? Color.accentColor : .secondary)
                                Text(verbatim: chat.title).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(chat.updated, format: .relative(presentation: .named)).foregroundStyle(.secondary).fixedSize()
                            }.padding(.horizontal, 9).padding(.vertical, 5).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(chosen == chat ? .isSelected : []).help(chat.title)
                    }
                    if found.isEmpty { Text("No chat with that name").foregroundStyle(.secondary).padding(9) }
                }
            }.frame(height: min(CGFloat(max(found.count, 1)) * 27 + 4, 166)).overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        }.frame(maxWidth: 460)
    }
}

private struct InvitePane: View {
    @ObservedObject var model: AppModel
    let item: Incoming
    private var joining: Bool { model.connecting?.id == item.id }
    var body: some View {
        Pane(title: "\(item.name) wants to show you a screen", detail: "") {
            Text("It opens in its own window. \(item.name) sees where you point. You can’t click or type on their Mac.")
            if model.locked && !joining { AfterThisRun() }
            if joining { ProgressView("Connecting. This can take up to 20 seconds on another network.").controlSize(.small) }
        } footer: {
            HStack {
                if joining { Button("Cancel") { model.app.cancelJoin() } } else { Button("Decline") { model.app.decline(item.id) }.disabled(model.locked) }
                Spacer()
                Toggle("Share my microphone", isOn: $model.wantsMicrophone).toggleStyle(.checkbox).padding(.trailing, 8).disabled(joining)
                    .help("\(item.name) hears you once you join. You can turn it off at any time.")
                Button("Join") { model.app.open(item.id) }.buttonStyle(.borderedProminent).disabled(model.locked || model.connecting != nil)
            }
        }
    }
}

private struct ActivityPane: View {
    @ObservedObject var model: AppModel
    let item: Activity
    @State private var copied = false
    @State private var ending = false
    private var resumable: Bool { item.runtime == "claude-code" && !item.session.isEmpty && item.finished != nil }
    var body: some View {
        Pane(title: item.title, detail: (item.sent ? "You asked \(item.requester), " : "\(item.requester) asked, ") + clock(item.started)) {
            if let asked = model.proposals[item.id]?.prompt { Quote(text: asked, person: item.requester) }
            HStack(spacing: 7) { if item.working && (item.sent || item.status != "accepted") { ProgressView().controlSize(.small) }; Text(item.summary).fontWeight(.semibold) }
            Facts(facts: [("About", item.about)] + (item.sent || item.folder.isEmpty ? [] : [("Folder", shortPath(item.folder)), ("Access", item.policy == "read_only" ? "Read-only" : "Could change files and run commands")]))
            if !item.error.isEmpty { Text(verbatim: item.error).textSelection(.enabled) }
            else if !item.answer.isEmpty { Text(formatted(item.answer)).lineSpacing(2).textSelection(.enabled) }
            StepsView(steps: item.steps, live: item.working)
        } footer: {
            HStack {
                if item.finished == nil {
                    if item.sent { Button("Cancel request") { model.app.cancelSent(item) } }
                    else { Button(ending ? "Stopping…" : "Stop") { ending = true; model.app.stopRun(item) { ending = false } }.disabled(ending).help("Your agent stops. What it already did stays done."); Text("You can open this chat when it finishes.").foregroundStyle(.secondary) }
                    Spacer()
                } else {
                    Button("Remove") { model.app.forget([item]) }.disabled(!model.canForget)
                    Spacer()
                    if resumable { Button(copied ? "Copied. Paste it in Terminal" : "Copy command to open this chat") { copied = model.app.copyResume(item) }.help("Opens your own copy of this chat in Terminal. \(item.requester) does not see what you add.") }
                }
            }
        }.onAppear { model.app.readOpen() }
    }
}

private struct PersonPane: View {
    @ObservedObject var model: AppModel
    let person: Person
    @State private var copied = false
    @State private var chosen: String?
    private var example: String { "Ask \(person.name)’s agent how their login check works" }
    private let grid = [GridItem(.adaptive(minimum: 150), spacing: 10)]
    var body: some View {
        Pane(title: person.name, detail: person.paused && person.online ? "Paused, takes no requests now" : person.online ? "Online, \(person.device)" : "Offline") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Ask \(person.name)’s agent").font(.headline)
                Text("Ask from any of your chats, so your agent can add the details:").foregroundStyle(.secondary)
                HStack {
                    Text(example).textSelection(.enabled); Spacer()
                    Button(copied ? "Copied" : "Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(example, forType: .string); copied = true }
                }.padding(.horizontal, 11).padding(.vertical, 8).overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Show \(person.name) something").font(.headline)
                if let sharing = model.sharing { Text(sharing.joined ? "\(sharing.name) can see \(sharing.what)." : "Waiting for \(sharing.name) to join. They will see \(sharing.what).").foregroundStyle(.secondary) }
                else if person.online && person.paused { Text("You can share once \(person.name) takes requests again.").foregroundStyle(.secondary) }
                else if !person.online { Text("You can share once \(person.name)’s Mac is on and connected.").foregroundStyle(.secondary) }
                else if model.choosing != person {
                    Button(canShareWindows ? "Choose a window or screen…" : "Choose a screen…") { chosen = nil; model.app.choose(person) }
                    Text((canShareWindows ? "Or drag \(person.name)’s arrow from the list onto a window. " : "") + "They can point at it, but can’t click or type.").foregroundStyle(.secondary)
                } else if let choices = model.choices {
                    LazyVGrid(columns: grid, spacing: 10) { ForEach(choices) { choice in ChoiceTile(choice: choice, chosen: chosen == choice.id) { chosen = choice.id } } }
                } else { ProgressView().controlSize(.small) }
            }
        } footer: {
            if model.choosing == person {
                HStack {
                    Button("Cancel") { model.choosing = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Toggle("Share my microphone", isOn: $model.wantsMicrophone).toggleStyle(.checkbox).padding(.trailing, 8)
                        .help("\(person.name) hears you once they join. You can turn it off at any time.")
                    Button("Show to \(person.name)") { if let choice = model.choices?.first(where: { $0.id == chosen }) { model.app.share(choice, with: person) } }
                        .buttonStyle(.borderedProminent).disabled(!(model.choices ?? []).contains { $0.id == chosen })
                }
            }
        }
    }
}

struct ChoiceTile: View {
    let choice: Choice, chosen: Bool, action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let image = choice.image { Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit).padding(5) }
                    else { Image(systemName: "macwindow").font(.title2).foregroundStyle(.secondary) }
                }.frame(height: 84)
                Text(choice.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(choice.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(7).contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(chosen ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: chosen ? 2 : 1))
        }
        .buttonStyle(.plain).help(choice.title).accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

struct PointerHandle: NSViewRepresentable {
    let app: RelayApp, person: Person, enabled: Bool
    func makeNSView(context: Context) -> Grip { let view = Grip(app); update(view); return view }
    func updateNSView(_ view: Grip, context: Context) { update(view); view.window?.invalidateCursorRects(for: view) }
    private func update(_ view: Grip) { view.person = person; view.enabled = { enabled }; view.click = { app.model.place = .person(person.id) } }
}

// Something to drag onto a window: a person's pointer, or the menu-bar icon. It
// watches the mouse itself, since the menu bar may not pass on a whole drag.
final class Grip: NSView {
    unowned let app: RelayApp
    var person: Person?
    var enabled: () -> Bool = { true }, click: () -> Void = {}, rightClick: (() -> Void)?
    private enum Phase { case idle, pressed(NSPoint), aiming, cancelled }
    private var phase = Phase.idle
    private var timer: Timer?
    init(_ app: RelayApp) { self.app = app; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("not supported") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { if person != nil, enabled() { addCursorRect(bounds, cursor: .openHand) } }
    override func rightMouseDown(with event: NSEvent) { if let act = rightClick { act() } else { super.rightMouseDown(with: event) } }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let act = rightClick { act(); return }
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

// MARK: Watching

final class WatchModel: ObservableObject {
    @Published var percent = 100
    @Published var follow = false
    @Published var canFollow = false // Older versions do not send their pointer.
    @Published var canTalk = false // Older versions cannot play a voice while sharing.
    @Published var microphone = false
    var onMicrophone: (Bool) -> Void = { _ in }
    @Published var speaking = false // Their microphone is on.
    @Published var muted = false { didSet { onMute(muted) } }
    var onMute: (Bool) -> Void = { _ in }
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
            if model.canTalk || model.microphone {
                Divider().frame(height: 18).padding(.horizontal, 4)
                Button { model.onMicrophone(!model.microphone) } label: {
                    Label(model.microphone ? "Mic on" : "Mic off", systemImage: model.microphone ? "mic.fill" : "mic.slash.fill").padding(.horizontal, 10).frame(height: 28)
                        .background(model.microphone ? Color.white : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(model.microphone ? Color.black : .white).contentShape(Rectangle())
                }.help(model.microphone ? "Turn your microphone off" : "Turn your microphone on").accessibilityLabel(model.microphone ? "Turn your microphone off" : "Turn your microphone on")
            }
            if model.speaking {
                Divider().frame(height: 18).padding(.horizontal, 4)
                tool(model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", model.muted ? "Hear \(model.name)" : "Mute \(model.name)") { model.muted.toggle() }
            }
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
    private let stop: () -> Void, toggle: () -> Void, mute: (Bool) -> Void
    private var text = "", muted = false
    var talker: String? { didSet { if talker != oldValue { show(text) } } } // Who can be heard here now.
    var microphone = false { didSet { if microphone != oldValue { show(text) } } }
    private let screen: NSScreen, isWindow: Bool
    private let displayID: CGDirectDisplayID, windowID: CGWindowID?
    private var place: CGRect?, observers: [(NotificationCenter, NSObjectProtocol)] = []
    static let blue = NSColor(srgbRed: 0.05, green: 0.38, blue: 0.80, alpha: 1)

    struct Bar: View {
        let text: String, microphone: Bool, talker: String?, muted: Bool, toggle: () -> Void, mute: () -> Void, stop: () -> Void
        var body: some View {
            HStack(spacing: 10) {
                Text(text).fontWeight(.medium).foregroundStyle(.white).lineLimit(1).frame(maxWidth: 420)
                Button(action: toggle) {
                    Label(microphone ? "Mic on" : "Mic off", systemImage: microphone ? "mic.fill" : "mic.slash.fill").fontWeight(.semibold).foregroundStyle(microphone ? Color(nsColor: SharingFrame.blue) : .white)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(microphone ? Color.white : .white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }.buttonStyle(.plain).help(microphone ? "Turn your microphone off" : "Turn your microphone on").accessibilityLabel(microphone ? "Turn your microphone off" : "Turn your microphone on")
                if let talker = talker {
                    Button(action: mute) {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").fontWeight(.semibold).foregroundStyle(.white).frame(width: 34, height: 24)
                            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(muted ? "Hear \(talker)" : "Mute \(talker)").accessibilityLabel(muted ? "Hear \(talker)" : "Mute \(talker)")
                }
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

    init(on screen: NSScreen, isWindow: Bool, windowID: CGWindowID?, microphone toggle: @escaping () -> Void, mute: @escaping (Bool) -> Void, stop: @escaping () -> Void) {
        self.mute = mute; self.screen = screen; self.isWindow = isWindow; self.stop = stop; self.toggle = toggle; self.windowID = windowID; displayID = screen.displayID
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
        host = NSHostingView(rootView: Bar(text: "", microphone: false, talker: nil, muted: false, toggle: toggle, mute: {}, stop: stop)); bar.contentView = host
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
        self.text = text
        host.rootView = Bar(text: text, microphone: microphone, talker: talker, muted: muted, toggle: toggle, mute: { [weak self] in
            guard let self = self else { return }
            self.muted.toggle(); self.mute(self.muted); self.show(self.text)
        }, stop: stop)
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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Team Relay"; window.isReleasedWhenClosed = false; window.contentMinSize = NSSize(width: 740, height: 460)
        window.contentView = NSHostingView(rootView: MainView(model: model))
        window.center(); window.setFrameAutosaveName("window"); mainWindow = window; window.delegate = self
    }

    @objc func showMain() {
        guard let window = mainWindow else { return }
        loadPeople(); loadActivity(); checkNotifications(); NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
    @objc func showWatched() {
        guard let window = viewerWindow else { showMain(); return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    var needingYou: Int { model.incoming.filter { !$0.queued && !model.later($0) }.count }
    func syncModel() {
        model.set(\.enrolled, enrolled); model.set(\.running, running); model.set(\.busy, busy); model.set(\.locked, locked); model.set(\.pause, pause)
        model.set(\.incoming, pending.map(Incoming.init))
        if model.place == nil, let first = model.incoming.first.map({ Place.request($0.id) }) ?? model.people.first.map({ Place.person($0.id) }) { model.place = first }
        if let window = viewerWindow, let watched = watched { model.set(\.watching, Watching(name: watched.name, minimized: window.isMiniaturized, viaRelay: watched.viaRelay, microphone: watched.microphone)) } else { model.set(\.watching, nil) }
        NSApp.dockTile.badgeLabel = needingYou == 0 ? nil : "\(needingYou)"
    }

    func loadPeople(then done: @escaping () -> Void = {}) {
        afterPeople.append(done)
        guard enrolled, !loadingPeople else { return }
        loadingPeople = true; peopleAsked = Date()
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
                Person(id: $0["agent_id"] as? String ?? "", name: $0["display_name"] as? String ?? "Teammate", device: $0["device_name"] as? String ?? "", online: $0["online"] as? Bool ?? false, paused: $0["accepting_requests"] as? Bool == false, pet: Pet(capabilities: $0["capabilities"]))
            }.sorted { ($0.online ? 0 : 1, $0.name, $0.id) < ($1.online ? 0 : 1, $1.name, $1.id) })
            for person in self.model.people { self.model.looks[person.id] = person.pet; self.model.looks[person.name] = person.pet }
            self.syncModel(); self.showPets()
        }
    }

    func loadActivity() {
        call(["activity"]) { result in
            guard case .success(let value) = result else { self.missed = true; self.planLook(); return }
            self.model.set(\.activity, ((value as? [String: Any])?["entries"] as? [[String: Any]] ?? []).compactMap(Activity.init))
            for item in self.model.activity where self.model.decided[item.id] != nil { self.model.decided[item.id] = nil }
            self.readOpen(); self.announceAnswers(); self.showPets()
        }
    }
    // What is open: load the whole request, and count an answer as read.
    func opened() {
        model.choosing = nil
        guard case .request(let id) = model.place else { return }
        readOpen()
        loadRequest(id)
    }
    func loadRequest(_ id: String) {
        guard model.proposals[id] == nil, pending.contains(where: { $0["request_id"] as? String == id }) else { return }
        model.unreadable[id] = nil
        loadProjects()
        call(["inspect", id]) { result in
            guard case .success(let value) = result, let proposal = value as? [String: Any], let prompt = proposal["prompt"] as? String else {
                if case .failure(let error) = result { self.model.unreadable[id] = error.localizedDescription } else { self.model.unreadable[id] = "The answer could not be read." }
                return
            }
            self.model.unreadable[id] = nil
            self.model.proposals[id] = Proposal(prompt: prompt, files: (proposal["attachments"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "File" },
                access: (proposal["requested_access"] as? [[String: Any]] ?? []).map { "\($0["workspace_alias"] as? String ?? "Workspace"): \(["read_only": "read only", "guarded_write": "edit and run commands"][$0["mode"] as? String ?? ""] ?? "your rules")" },
                continues: (proposal["continues"] as? [String: Any]).map { AnswerPlace(runtime: $0["runtime"] as? String ?? "", folder: $0["work_dir"] as? String ?? "") })
        }
    }
    func loadProjects() {
        call(["chats"]) { result in
            if case .success(let value) = result, let found = (value as? [String: Any])?["projects"] as? [[String: Any]] { self.model.set(\.projects, found.map(Project.init)) }
            else if self.model.projects == nil { self.model.projects = [] } // The usual project still works.
        }
    }
    func inFront(_ id: String) -> Bool { NSApp.isActive && mainWindow?.isVisible == true && mainWindow?.isMiniaturized == false && model.place == .request(id) }
    func readOpen() {
        guard case .request(let id) = model.place, inFront(id), model.canForget, !markingRead, model.activity.first(where: { $0.id == id })?.unread == true else { return } // Otherwise at the next refresh.
        markingRead = true
        call(["activity-read", id]) { result in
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

    // MARK: Telling the person

    func checkNotifications() {
        guard Bundle.main.bundleIdentifier != nil, enrolled else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined { center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in DispatchQueue.main.async { self.model.set(\.notificationsOff, !allowed) } } }
            else { DispatchQueue.main.async { self.model.set(\.notificationsOff, settings.authorizationStatus == .denied) } }
        }
    }
    func wants(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    // One request at a time, so that each notification opens its own.
    func announceRequests() {
        for item in pending.map(Incoming.init) where !item.queued {
            if let at = model.reminders[item.id] {
                if at > Date() { continue }
                model.reminders[item.id] = nil; seen.remove(item.id) // Told like a new one, also during a pause.
            } else if pause != nil { continue } // What came just before it is told when it ends.
            let new = seen.insert(item.id).inserted, kind = item.isScreen ? "screen" : "request"
            guard wants("notifyAsks") else { continue }
            if new {
                if locked { toldEarly.insert(item.id) }
                tellPerson(item.id, item.isScreen ? "\(item.name) wants to show you a screen" : item.forPerson ? "\(item.name) sent you a message" : "\(item.name) is asking your agent",
                    (item.isScreen ? "" : item.title + "\n") + (locked ? "You can answer when your agent finishes its current work." : item.isScreen ? "Join to see it" : ""), kind: kind, canAnswer: !locked)
            } else if !locked && toldEarly.remove(item.id) != nil { tellPerson(item.id, "You can answer \(item.name) now", item.title, kind: kind) }
        }
    }
    func remind(_ id: String, at: Date?) {
        model.reminders[id] = at; keepReminders()
        // The next request that needs an answer, or the same one if there is none.
        if at != nil, let next = model.incoming.first(where: { !$0.queued && !model.later($0) }) { model.place = .request(next.id) }
        rebuildMenu(); planLook()
    }
    func keepReminders() { UserDefaults.standard.set(model.reminders, forKey: "reminders") }
    func announceAnswers() {
        let told = Set(UserDefaults.standard.stringArray(forKey: "announced") ?? []), unread = model.activity.filter { $0.unread }
        let fresh = unread.filter { !told.contains($0.id) }
        guard !fresh.isEmpty else { return }
        UserDefaults.standard.set(unread.map { $0.id }, forKey: "announced")
        guard wants("notifyAnswers") else { return }
        tellPerson(fresh[0].id, fresh.count == 1 ? fresh[0].headline : "\(fresh.count) of your requests finished", fresh.count == 1 ? fresh[0].title : "Open Team Relay to read them", kind: "answer")
    }
    private func tellPerson(_ id: String, _ title: String, _ body: String, kind: String, canAnswer: Bool = true) {
        guard Bundle.main.bundleIdentifier != nil, !inFront(id) else { return }
        // Either the pet or a banner. With the pet, the notification goes to the list
        // in silence, and the tone comes from here.
        model.bannered.remove(id); showPets()
        let pet = pets.tells(id)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else {
                // Someone may be waiting, so never stay silent. The menu bar shows the count.
                DispatchQueue.main.async { self.play(kind); if !pet { NSApp.requestUserAttention(.informationalRequest) } }
                return
            }
            DispatchQueue.main.async {
                if pet { if settings.soundSetting != .disabled { self.play(kind) } }
                else if settings.alertStyle != .none { self.model.bannered.insert(id); self.showPets() }
            }
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body; content.categoryIdentifier = canAnswer ? kind : "" // No buttons that would be refused.
            // macOS plays the tone, so that Focus and the volume of alerts apply.
            if pet { content.interruptionLevel = .passive } else { content.sound = self.toneFile(kind) == nil ? .default : UNNotificationSound(named: UNNotificationSoundName("\(kind).caf")) }
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
    // One tone for a request, two for a screen, where someone waits.
    private func toneFile(_ kind: String) -> URL? { Bundle.main.url(forResource: kind, withExtension: "caf") }
    func play(_ kind: String) {
        tone?.stop()
        tone = toneFile(kind).flatMap { NSSound(contentsOf: $0, byReference: true) } ?? NSSound(named: "Glass")
        tone?.play()
    }
    func setUpNotifications() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current(), decline = UNNotificationAction(identifier: "decline", title: "Decline")
        center.delegate = self
        // No Allow here: the folder and the access are not in view.
        center.setNotificationCategories([UNNotificationCategory(identifier: "request", actions: [decline], intentIdentifiers: []),
            UNNotificationCategory(identifier: "screen", actions: [UNNotificationAction(identifier: "join", title: "Join", options: .foreground), decline], intentIdentifiers: [])])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done(notification.request.content.interruptionLevel == .passive ? .list : [.banner, .sound]) }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let id = response.notification.request.identifier, action = response.actionIdentifier
        DispatchQueue.main.async {
            switch action {
            case "decline": self.decline(id)
            case "join": self.model.place = .request(id); self.open(id)
            case UNNotificationDefaultActionIdentifier: self.model.place = .request(id); self.showMain()
            default: break
            }
            done()
        }
    }
    func copyResume(_ item: Activity) -> Bool {
        // A fork: the original continues when this teammate asks again, and what
        // is typed here must not reach them. The session ID comes from the runtime; only ever paste a plain one into a shell.
        guard let session = UUID(uuidString: item.session)?.uuidString.lowercased(), let folder = item.folder.isEmpty ? info["work_dir"] as? String : item.folder else { showError("This session cannot be continued from here."); return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("cd '\(folder.replacingOccurrences(of: "'", with: "'\\''"))' && claude --resume \(session) --fork-session", forType: .string)
        return true
    }
    func tell(_ title: String, _ detail: String, link: URL? = nil) { model.choosing = nil; model.notice = Notice(title: title, detail: detail, link: link); showMain() }
    func showError(_ text: String) { tell("That didn’t work", text) }

    func open(_ id: String) {
        guard let notice = pending.first(where: { $0["request_id"] as? String == id }), let invite = ScreenInvite(notice["prompt_preview"] as? String ?? "") else { return }
        joinScreen(notice, invite, name: notice["requester_display_name"] as? String ?? "A teammate")
    }
    func decline(_ id: String) { decide(id, ["deny", id]) }

    // The request keeps its place in the window while the receiver acts on it.
    func decide(_ id: String, _ action: [String], input: [String: Any]? = nil) {
        guard let item = model.incoming.first(where: { $0.id == id }), let index = pending.firstIndex(where: { $0["request_id"] as? String == id }) else { return }
        let notice = pending.remove(at: index)
        tone?.stop()
        model.decided[id] = item; rebuildMenu()
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id]) }
        call(action, input: input) { result in
            if case .failure(let error) = result {
                // Back in the list now: while locked, it cannot be read again.
                if !self.pending.contains(where: { $0["request_id"] as? String == id }) { self.pending.insert(notice, at: min(index, self.pending.count)) }
                self.model.decided[id] = nil; self.rebuildMenu(); self.showError(error.localizedDescription)
            } else { self.model.drafts[id] = nil }
            self.refresh(); self.loadActivity()
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if self.model.decided.removeValue(forKey: id) != nil { self.refresh() } }
        }
    }

    // MARK: Choosing what to share

    func mayCapture() -> Bool {
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() { return true }
        tell("Allow Team Relay to record your screen", "Turn it on in System Settings, then quit and reopen Team Relay. Nothing is shared until you pick a window and a teammate joins.", link: recordingSettings)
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
        let online = model.people.filter(\.reachable), person = person ?? (online.count == 1 ? online[0] : nil)
        model.notice = nil; model.aiming = person
        aim = PointerAim(person) { [weak self] in cancelled(); self?.endAim(dropped: false) }
    }

    func endAim(dropped: Bool) {
        guard let aim = aim else { return }
        self.aim = nil; model.aiming = nil; aim.close()
        guard dropped, let target = aim.target, mayCapture() else { return }
        if let person = aim.person { share(target, with: person.id); return }
        loadPeople {
            let online = self.model.people.filter(\.reachable)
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
