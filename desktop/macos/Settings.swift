import AppKit
import ServiceManagement
import SwiftUI

// Joining a team, and the settings inside the main window.

struct JoinForm {
    var server = "", invite = "", name = NSFullUserName(), runtime = "", folder = "", permission = "guarded_write", model = "", shareFiles = false, openAtLogin = true
}
// What config.yaml says about the agent that answers teammates.
struct AgentInfo: Equatable {
    var server = "", runtime = "", folder = "", permission = "", model = ""
    init() {}
    init(_ info: [String: Any]) {
        func text(_ key: String) -> String { info[key] as? String ?? "" }
        server = text("server"); runtime = text("runtime"); folder = text("work_dir"); permission = text("permission"); model = text("model")
    }
    var name: String { agentName(runtime) }
}
struct Grant: Identifiable, Equatable {
    let id: String, title: String, detail: String
    init?(_ value: [String: Any]) {
        guard let id = value["grant_id"] as? String else { return nil }
        self.id = id
        let name = value["requester_display_name"] as? String ?? "", person = name.isEmpty ? "A teammate" : name
        let reads = (value["access_ceiling"] as? [String: Any])?["reads_only"] as? Bool == true ? " Only requests that just read." : ""
        switch value["level"] as? String {
        case "all_always": title = "Everyone on your team"; detail = "Always." + reads
        case "teammate_always": title = person; detail = "Always." + reads
        default:
            let until = (value["expires_at"] as? String).flatMap(goDate)
            title = person + ", one conversation"; detail = (until.map { "Until \($0.formatted(date: .omitted, time: .shortened))." } ?? "For 30 minutes.") + reads
        }
    }
}
enum SettingsTab: String, CaseIterable { case general = "General", pet = "Pet", agent = "Agent", approvals = "Approvals", phone = "Phone", connection = "Connection" }

private func permissionText(_ mode: String) -> String {
    mode == "read_only" ? "Your agent can look at files. It can’t change anything or run commands."
        : "Your agent works without asking you again: it can change files, run commands and use the network on this Mac. rm and similar commands are blocked, but this is not a sandbox."
}

struct JoinView: View {
    @ObservedObject var model: AppModel
    @State private var form = JoinForm()
    @State private var more = false
    @State private var trusted = false // The network, for an address without encryption.
    private var plain: Bool { form.server.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://") }
    private var missing: Bool { form.runtime.isEmpty || form.folder.isEmpty || [form.server, form.invite, form.name].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty } || plain && !trusted }
    var body: some View {
        Form {
            Section {
                TextField("Server address", text: $form.server, prompt: Text(verbatim: "https://relay.your-team.com"))
                SecureField("Invitation", text: $form.invite, prompt: Text("Paste the invitation you were sent"))
                TextField("Your name", text: $form.name)
                if plain {
                    Toggle(isOn: $trusted) { Text("I trust this network"); Text("An http:// address sends the invitation, messages and files without encryption.").foregroundStyle(.secondary) }
                }
            } header: { Text("Join your team").font(.title2.weight(.semibold)).foregroundStyle(.primary) }
            Section("Your agent") {
                Picker("Agent", selection: $form.runtime) {
                    if form.runtime.isEmpty { Text("None found").tag("") }
                    ForEach(model.runtimes, id: \.self) { Text(agentName($0)).tag($0) }
                }
                if model.runtimes.isEmpty { Text("Install Claude Code or Codex and sign in, then reopen Team Relay.").foregroundStyle(.secondary) }
                LabeledContent("Folder teammates can ask about") {
                    HStack { Text(form.folder.isEmpty ? "None chosen" : shortPath(form.folder)).lineLimit(1).truncationMode(.middle).help(form.folder); Button("Choose…") { if let folder = chooseFolder() { form.folder = folder } } }
                }
                Picker("An allowed request", selection: $form.permission) {
                    Text("Can edit and run commands").tag("guarded_write")
                    if form.runtime != "codex" { Text("Can only read").tag("read_only") }
                }
                Text(permissionText(form.permission) + " You still allow each request.").foregroundStyle(.secondary)
            }
            Section {
                Toggle("Open Team Relay at login", isOn: $form.openAtLogin)
                DisclosureGroup("More options", isExpanded: $more) {
                    TextField("Model", text: $form.model, prompt: Text("The agent’s default"))
                    Toggle("Let my agent send files from this folder", isOn: $form.shareFiles)
                }
            }
            HStack {
                if model.settingUp { ProgressView().controlSize(.small); Text("Joining, and connecting your agent…").foregroundStyle(.secondary) }
                Spacer()
                Button("Join team") { model.app.join(form) }.buttonStyle(.borderedProminent).controlSize(.large).disabled(missing || model.settingUp)
            }
        }
        .formStyle(.grouped).frame(maxWidth: 620)
        .onAppear { if form.runtime.isEmpty { form.runtime = model.runtimes.first ?? "" } }
        .onChange(of: form.runtime) { if $0 == "codex" { form.permission = "guarded_write" } }
    }
    private func chooseFolder() -> String? {
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.prompt = "Use this folder"
        return picker.runModal() == .OK ? picker.url?.path : nil
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $model.settingsTab) { ForEach(SettingsTab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.top, 16)
            Form {
                switch model.settingsTab {
                case .general: GeneralSettings(model: model)
                case .pet: PetSettings(model: model)
                case .agent: AgentSettings(model: model)
                case .approvals: ApprovalSettings(model: model)
                case .phone: PhoneSettings(model: model)
                case .connection: ConnectionSettings(model: model)
                }
            }.formStyle(.grouped)
        }
    }
}

private struct GeneralSettings: View {
    @ObservedObject var model: AppModel
    @AppStorage("notifyAsks") private var asks = true
    @AppStorage("notifyAnswers") private var answers = true
    @AppStorage("removeNoise") private var removeNoise = false
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var mayRecord = CGPreflightScreenCaptureAccess()
    var body: some View {
        Section("Notify me, with a sound") {
            if model.notificationsOff {
                LabeledContent { Link("Open System Settings", destination: notificationSettings) } label: {
                    Text("macOS is blocking notifications").fontWeight(.semibold)
                    Text("You hear a sound, but see no message when someone asks you.")
                }
            }
            Toggle("When someone asks me", isOn: $asks)
            Toggle("When an answer arrives", isOn: $answers)
            LabeledContent("Sounds") {
                HStack {
                    Button("Play for a request") { model.app.play("request") }
                    Button("Play for a screen") { model.app.play("screen") }
                }
            }
        }
        Section {
            Toggle("Open at login", isOn: Binding(get: { login }, set: { on in
                do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { model.app.showError(error.localizedDescription) }
                login = SMAppService.mainApp.status == .enabled
            }))
            LabeledContent { if !mayRecord { Link("Open System Settings", destination: recordingSettings) } else { Text("Allowed") } } label: {
                Text("Screen Recording"); Text("Needed only to share your screen.")
            }
            Toggle(isOn: $removeNoise) { Text("Remove background noise from my microphone"); Text("For noisy places. Uses more battery while you talk in a screen share.") }
        }
    }
}

private struct AgentSettings: View {
    @ObservedObject var model: AppModel
    @State private var chosen = ""
    private var agent: AgentInfo { model.agent }
    private var known: Bool { ["read_only", "guarded_write"].contains(agent.permission) && agent.runtime != "external" }
    var body: some View {
        Section {
            LabeledContent("Answers with", value: agent.name)
            LabeledContent("Works in") { Text(shortPath(agent.folder)).textSelection(.enabled).help(agent.folder) }
            if !agent.model.isEmpty { LabeledContent("Model", value: agent.model) }
        }
        Section("An allowed request") {
            if known {
                Picker("Access", selection: $chosen) {
                    Text("Can only read").tag("read_only").disabled(agent.runtime == "codex")
                    Text("Can edit and run commands").tag("guarded_write")
                }
                Text(permissionText(chosen)).foregroundStyle(.secondary)
                if chosen != agent.permission {
                    HStack {
                        Text("Your connection restarts, and approvals you saved are cleared.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Save") { model.app.savePermission(chosen) }.buttonStyle(.borderedProminent).disabled(model.settingUp || model.busy)
                    }
                }
            } else { Text("Set in config.yaml.").foregroundStyle(.secondary) }
        }
        .onAppear { chosen = agent.permission }.onChange(of: agent) { chosen = $0.permission }
        Section {
            if model.ownSkills {
                LabeledContent { Button("Use the new ones") { model.app.updateSkills(replacing: true) } } label: {
                    Text("You changed Team Relay’s instructions for your agent"); Text("So they were not updated, and new features may be missing in your chats. The new ones replace yours; a copy of yours is kept beside them.")
                }
            }
            LabeledContent {
                if model.settingUp { ProgressView().controlSize(.small) }
                Button("Finish or repair setup") { model.app.finishSetup() }.disabled(model.settingUp || agent.runtime == "external")
            } label: {
                Text("Something missing in your chats?"); Text("Checks your agent, adds what is missing and starts your connection. Your own changes stay.")
            }
        }
    }
}

private struct ApprovalSettings: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Section {
            if let grants = model.grants {
                if grants.isEmpty { Text("Nobody. You’re asked every time.").foregroundStyle(.secondary) }
                ForEach(grants) { grant in
                    LabeledContent { Button("Remove") { model.app.revoke(grant) }.accessibilityLabel("Remove approval for \(grant.title)") } label: { Text(grant.title); Text(grant.detail) }
                }
            } else { Text(model.locked ? "You can see these when your agent is free." : "You can see these when you’re connected.").foregroundStyle(.secondary) }
        } header: { Text("Allowed without asking you") } footer: { Text("Removing one doesn’t stop work that is already running.").foregroundStyle(.secondary) }
        .onAppear { model.app.loadGrants() }
    }
}

private struct ConnectionSettings: View {
    @ObservedObject var model: AppModel
    @State private var asking: String? // The action that would interrupt a run.
    @State private var changing = false
    var body: some View {
        Section {
            LabeledContent("Server") {
                HStack { Text(verbatim: model.agent.server).textSelection(.enabled); Button(changing ? "Cancel" : "Change…") { changing.toggle() }.disabled(model.settingUp) }
            }
            if changing { ServerForm(model: model) { changing = false } }
            LabeledContent("Status", value: !model.running ? "Disconnected" : model.problem == nil ? "Connected" : "Can’t reach the server")
            if model.running {
                LabeledContent {
                    if model.pause != nil { ResumeButton(model: model) } else { Button("Pause for 1 hour") { model.app.pauseHour() }; Button("Pause until I resume") { model.app.pauseOpen() } }
                } label: { Text(model.pause.map { $0.title } ?? "Requests from teammates"); Text("While paused, nobody can send you requests. You can still ask others, and work in progress goes on.") }
            }
        }
        Section("Something not working?") {
            HStack {
                Button("Check setup") { model.app.showReport("doctor", "Setup check") }
                Button("Show log") { model.app.showReport("logs", "Connection log") }
                Button("Restart connection") { act("restart") }.disabled(!model.running)
                Button(model.running ? "Disconnect" : "Connect") { act(model.running ? "stop" : "start") }
                    .help(model.running ? "Teammates can’t reach you, and you can’t ask them." : "")
            }
            if let report = model.report {
                Text(report.title).fontWeight(.semibold)
                ScrollView { Text(verbatim: report.detail).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 220)
            }
        }
        .confirmationDialog("Your agent is working for a teammate", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })) {
            Button(asking == "stop" ? "Disconnect anyway" : "Restart anyway", role: .destructive) { if let action = asking { model.app.performService(action) } }
        } message: { Text("This may interrupt that work.") }
    }
    private func act(_ action: String) { if model.busy && action != "start" { asking = action } else { model.app.performService(action) } }
}

private struct ServerForm: View {
    @ObservedObject var model: AppModel
    let done: () -> Void
    @State private var address = ""
    @State private var invite = ""
    @State private var trusted = false // The network, for an address without encryption.
    // Never preselected: "the same server" sends it this Mac's sign-in, which
    // another server's owner could use.
    @State private var another: Bool?
    private var plain: Bool { address.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://") }
    private var missing: Bool { another == nil || address.trimmingCharacters(in: .whitespaces).isEmpty || another == true && invite.trimmingCharacters(in: .whitespaces).isEmpty || plain && !trusted }
    var body: some View {
        TextField("New address", text: $address, prompt: Text(verbatim: "https://relay.your-team.com"))
        Picker("This is", selection: $another) {
            Text("The same server at a new address").tag(Bool?.some(false))
            Text("Another server").tag(Bool?.some(true))
        }.pickerStyle(.radioGroup)
        if another == true {
            SecureField("Invitation", text: $invite, prompt: Text("Paste the invitation from its admin"))
            Text("You leave your present server. To return to it, you need a new invitation.").foregroundStyle(.secondary)
        }
        if plain {
            Toggle(isOn: $trusted) { Text("I trust this network"); Text("An http:// address sends your sign-in, messages and files without encryption.").foregroundStyle(.secondary) }
        }
        LabeledContent {
            if model.settingUp { ProgressView().controlSize(.small) }
            Button(another == true ? "Join server" : "Save address") { model.app.changeServer(address, invite: another == true ? invite : "", done: done) }
                .buttonStyle(.borderedProminent).disabled(missing || model.settingUp || model.busy)
        } label: { Text(model.busy ? "You can change it when your agent is free." : "This clears the approvals you saved.").foregroundStyle(.secondary) }
    }
}

let notificationSettings = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")")!
let microphoneSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
let recordingSettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
func agentName(_ runtime: String) -> String { ["claude-code": "Claude Code", "codex": "Codex"][runtime] ?? "Your agent" }
func shortPath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

// MARK: Behaviour

extension RelayApp {
    func take(_ info: [String: Any]) {
        self.info = info; enrolled = info["enrolled"] as? Bool ?? false
        downSince = Date(); watchState() // After a change to the setup the connection starts again.
        model.set(\.agent, AgentInfo(info))
        model.set(\.runtimes, (info["runtimes"] as? [[String: String]] ?? []).filter { !($0["executable"] ?? "").isEmpty }.compactMap { $0["id"] })
    }

    func join(_ form: JoinForm) {
        setUp(["join"], input: ["server": form.server, "invite": form.invite, "name": form.name, "runtime": form.runtime, "work_dir": form.folder, "permission": form.permission, "model": form.model, "share_files": form.shareFiles]) {
            if form.openAtLogin { do { try SMAppService.mainApp.register() } catch { self.showError("You’re connected, but Team Relay could not be set to open at login. \(error.localizedDescription)") } }
        }
    }
    func finishSetup() { setUp(["finish"]) {} }
    // After an update of the app, chats need its instructions too.
    func updateSkills(replacing: Bool = false) {
        call([replacing ? "replace-skills" : "update-skills"]) { result in
            guard case .success(let value) = result, let found = value as? [String: Any] else {
                if replacing, case .failure(let error) = result { self.showError(error.localizedDescription) }
                return
            }
            self.model.set(\.ownSkills, found["edited"] as? Bool ?? false)
            if found["updated"] as? Bool == true, self.model.notice == nil { self.model.notice = Notice(title: "Your agent has new Team Relay instructions", detail: "Start new chats to use them.") }
        }
    }

    private func setUp(_ action: [String], input: [String: Any]? = nil, done: @escaping () -> Void) {
        guard !setupBusy else { return }
        setupBusy = true; model.settingUp = true; model.notice = nil
        call(action, input: input) { result in
            // Joining may have succeeded even if the agent's part failed. Look
            // again, so that a retry never needs another invitation.
            self.call(["info"]) { found in
                self.setupBusy = false; self.model.settingUp = false
                if case .success(let value) = found, let info = value as? [String: Any] { self.take(info) }
                switch result {
                case .success:
                    UserDefaults.standard.set(true, forKey: "setupCompleted")
                    self.model.notice = Notice(title: "You’re connected", detail: "To ask a teammate, start a new chat in \(self.model.agent.name) and say “Find my teammates using Team Relay”.")
                    done(); self.checkNotifications(); self.loadPet()
                case .failure(let error):
                    if self.enrolled { self.model.settingsTab = .agent; self.model.place = .settings }
                    self.showError(error.localizedDescription)
                }
                self.refresh(); self.rebuildMenu(); self.loadPeople()
            }
        }
    }

    func savePermission(_ mode: String) {
        guard !setupBusy else { return }
        setupBusy = true; model.settingUp = true
        call(["permission", mode]) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.call(["info"]) { found in // It shows what was really saved.
                self.setupBusy = false; self.model.settingUp = false
                if case .success(let value) = found, let info = value as? [String: Any] { self.take(info) }
                self.refresh()
            }
        }
    }

    func changeServer(_ address: String, invite: String, done: @escaping () -> Void) {
        guard !setupBusy else { return }
        setupBusy = true; model.settingUp = true; model.notice = nil
        call(["server"], input: ["server": address, "invite": invite]) { result in
            self.call(["info"]) { found in // It shows what was really saved.
                self.setupBusy = false; self.model.settingUp = false
                if case .success(let value) = found, let info = value as? [String: Any] { self.take(info) }
                switch result {
                case .success:
                    self.model.notice = Notice(title: "Your server was changed", detail: "Agent chats that are open still use the old one. Start a new chat to use \(self.model.agent.server).")
                    done()
                case .failure(let error): self.showError(error.localizedDescription)
                }
                self.refresh(); self.loadPeople()
            }
        }
    }

    func loadGrants() {
        call(["approval-grants"]) { result in
            guard case .success(let value) = result else { self.model.grants = nil; return }
            self.model.grants = ((value as? [String: Any])?["grants"] as? [[String: Any]] ?? []).compactMap(Grant.init)
        }
    }
    func revoke(_ grant: Grant) {
        call(["revoke-approval-grant", grant.id]) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.loadGrants()
        }
    }

    func performService(_ action: String) {
        call([action]) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.downSince = Date(); self.refresh() // It takes a moment to start.
        }
    }
    func showReport(_ action: String, _ title: String) {
        model.report = Notice(title: title, detail: "Loading…")
        call([action]) { result in
            switch result {
            case .success(let value):
                let text = (value as? [String: Any])?["text"] as? String ?? (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                self.model.report = Notice(title: title, detail: text)
            case .failure(let error): self.model.report = Notice(title: title, detail: error.localizedDescription)
            }
        }
    }
}
