import AppKit
import AVFoundation
import ScreenCaptureKit
import ServiceManagement
import SwiftUI
import UserNotifications

// A native, local-only UI. The helper receives structured input over stdin;
// neither invitations nor approval credentials appear in arguments or URLs.
final class RelayApp: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem!
    var setupWindow: NSWindow?
    var textWindows: [String: NSWindow] = [:]
    var popup: NSPanel?
    var displayedRequestID: String?
    var timer: Timer?
    var polling = false
    var running = false
    var busy = false
    var enrolled = false
    var pending: [[String: Any]] = []
    var seen = Set<String>()
    var info: [String: Any] = [:]
    var setupBusy = false
    var menuTracking = false
    var menuSignature = ""
    var screenHost: ScreenHost?
    var sharingFrame: SharingFrame?
    var mainWindow: NSWindow?
    var aim: PointerAim?
    var dropped: AimTarget? // Until someone is picked to see it.
    var statusMenu: NSMenu?
    lazy var model = AppModel(app: self)
    var agents: [[String: Any]] = []
    var loadingPeople = false
    var afterPeople: [() -> Void] = []
    var ticks = 0
    var markingRead = false
    var watched: (name: String, viaRelay: Bool)?
    var windowPicker: NSObject?
    var screenViewer: ScreenViewer?
    var hostTunnel: ScreenTunnel?
    var viewerTunnel: ScreenTunnel?
    var viewerWindow: NSWindow?
    var joinPage: NSStackView?
    var agentPage: NSStackView?
    var advancedPage: NSStackView?

    let serverField = NSTextField(string: "")
    let inviteField = NSSecureTextField(string: "")
    let nameField = NSTextField(string: "")
    let runtimeChoice = NSPopUpButton()
    let folderField = NSTextField(string: "")
    let permissionChoice = NSPopUpButton()
    let modelField = NSTextField(string: "")
    let filesCheck = NSButton(checkboxWithTitle: "Let my agent send files from this folder", target: nil, action: nil)
    let loginCheck = NSButton(checkboxWithTitle: "Open Team Relay at login", target: nil, action: nil)
    let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    let setupMessage = NSTextField(wrappingLabelWithString: "")

    var helper: String { Bundle.main.resourceURL!.appendingPathComponent("team-relay").path }
    var serviceConfig: String { Bundle.main.object(forInfoDictionaryKey: "TeamRelayServiceConfig") as? String ?? "" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Finder/open should reveal the existing app, not create another poller.
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "io.teamrelay.desktop").first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            other.activate(options: [.activateAllWindows]); NSApp.terminate(nil); return
        }
        // At login, connect quietly; when a person opens the app, show it.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == AEEventID(kAEOpenApplication) && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = menuBarLogo(); item.button?.imagePosition = .imageLeading
        item.button?.target = self; item.button?.action = #selector(openStatusMenu)
        if let button = item.button {
            let grip = Grip(self); grip.frame = button.bounds; grip.autoresizingMask = [.width, .height]
            grip.enabled = { [weak self] in canShareWindows && self?.enrolled == true && self?.screenHost == nil }
            grip.click = { [weak self] in self?.openStatusMenu() }
            grip.toolTip = canShareWindows ? "Team Relay. Drag onto a window to share it." : "Team Relay"
            button.addSubview(grip)
        }
        let mainMenu = NSMenu(), applicationMenu = NSMenu(), rootItem = NSMenuItem()
        let quitItem = NSMenuItem(title: "Quit Team Relay", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self; applicationMenu.addItem(quitItem); rootItem.submenu = applicationMenu; mainMenu.addItem(rootItem)
        // Text fields get ⌘V and friends only from an Edit menu, even an unseen one.
        let editMenu = NSMenu(title: "Edit"), editItem = NSMenuItem()
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu; mainMenu.addItem(editItem)
        // The front window's screen view answers these; otherwise they are off.
        let viewMenu = NSMenu(title: "View"), viewItem = NSMenuItem()
        viewMenu.addItem(withTitle: "Zoom In", action: #selector(ScreenView.zoomIn(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Zoom Out", action: #selector(ScreenView.zoomOut(_:)), keyEquivalent: "-")
        viewMenu.addItem(withTitle: "Zoom to Fit", action: #selector(ScreenView.zoomToFit(_:)), keyEquivalent: "0")
        viewItem.submenu = viewMenu; mainMenu.addItem(viewItem)
        let windowMenu = NSMenu(title: "Window"), windowItem = NSMenuItem()
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(NSMenuItem.separator())
        let mainItem = windowMenu.addItem(withTitle: "Team Relay", action: #selector(showMain), keyEquivalent: "1"); mainItem.target = self
        windowItem.submenu = windowMenu; mainMenu.addItem(windowItem); NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = mainMenu
        buildMainWindow(); rebuildMenu()
        UNUserNotificationCenter.current().delegate = self
        start(atLogin: atLogin)
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in self.refresh() }
    }

    func start(atLogin: Bool) {
        call(["info"]) { result in
            switch result {
            case .success(let data):
                self.info = data as? [String: Any] ?? [:]
                self.enrolled = self.info["enrolled"] as? Bool ?? false
                if !self.enrolled { self.model.loaded = true } // Otherwise after the first status check.
                self.rebuildMenu()
                if !self.enrolled || !UserDefaults.standard.bool(forKey: "setupCompleted") { self.showSetup() } else if !atLogin { self.showMain() }
                self.refresh()
            case .failure(let error):
                if self.confirm("Team Relay could not read its settings", error.localizedDescription, button: "Try again") { self.start(atLogin: atLogin) } else { NSApp.terminate(nil) }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !(enrolled && UserDefaults.standard.bool(forKey: "setupCompleted")) { showSetup() }
        else if viewerWindow?.isMiniaturized == true { showWatched() }
        else { showMain() }
        return false
    }
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if let watched = watched, viewerWindow != nil { add(menu, "Show \(watched.name)’s screen", #selector(showWatched)) }
        if screenHost != nil { add(menu, "Stop sharing", #selector(stopSharing)) }
        return menu
    }

    func call(_ arguments: [String], input: [String: Any]? = nil, completion: @escaping (Result<Any, Error>) -> Void) {
        let executable = helper, configuration = serviceConfig
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process(), output = Pipe(), stdin = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["app", "--service-config", configuration] + arguments
            process.standardOutput = output; process.standardError = output
            process.standardInput = stdin
            // Finder does not inherit a shell's PATH. Keep common agent install
            // locations available without executing a login shell or rc files.
            var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TEAM_RELAY_") }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = [home+"/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
            process.environment = env
            do {
                try process.run()
                if let input = input { stdin.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: input)) }
                try stdin.fileHandleForWriting.close()
                let payload = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard let reply = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                    throw NSError(domain: "TeamRelay", code: 1, userInfo: [NSLocalizedDescriptionKey: String(data: payload, encoding: .utf8) ?? "Team Relay could not read the helper response."])
                }
                guard reply["ok"] as? Bool == true else {
                    throw NSError(domain: "TeamRelay", code: 1, userInfo: [NSLocalizedDescriptionKey: reply["error"] as? String ?? "Team Relay could not complete the action."])
                }
                DispatchQueue.main.async { completion(.success(reply["data"] ?? [:])) }
            } catch { DispatchQueue.main.async { completion(.failure(error)) } }
        }
    }

    func refresh() {
        // A removed disposable test bundle or uninstalled app must not remain
        // behind as a menu-bar poller with no working helper.
        if !FileManager.default.fileExists(atPath: helper) { NSApp.terminate(nil); return }
        guard enrolled && !polling && !setupBusy else { return }
        polling = true; ticks += 1
        if ticks % 3 == 0, mainWindow?.isVisible == true { loadPeople() }
        loadActivity() // Also with the window closed: it announces answers.
        call(["status"]) { result in
            defer { self.model.set(\.loaded, true) }
            guard case .success(let value) = result, let status = value as? [String: Any] else {
                self.polling = false; self.running = false; self.rebuildMenu(); return
            }
            self.running = status["running"] as? Bool ?? false
            self.syncModel()
            if !self.running { self.polling = false; self.busy = false; self.pending = []; self.popup?.close(); self.rebuildMenu(); return }
            self.call(["pending"]) { result in
                self.polling = false
                switch result {
                case .success(let value):
                    self.busy = false
                    let records = (value as? [String: Any])?["requests"] as? [[String: Any]] ?? []
                    self.pending = records.compactMap { $0["notice"] as? [String: Any] }.filter { $0["status"] as? String == "awaiting_approval" }
                    if let shown = self.displayedRequestID, !self.pending.contains(where: { $0["request_id"] as? String == shown }) { self.popup?.close(); self.displayedRequestID = nil }
                    if self.popup?.isVisible != true, let notice = self.pending.first(where: { !self.seen.contains($0["request_id"] as? String ?? "") }) {
                        self.seen.insert(notice["request_id"] as? String ?? "")
                        self.showApproval(notice)
                    }
                    if self.pending.isEmpty { self.popup?.close() }
                case .failure(let error):
                    // The daemon intentionally locks sensitive approval reads
                    // during execution; don't bypass that guard for the UI.
                    self.busy = error.localizedDescription.contains("while a teammate runtime is active")
                    if self.busy { self.pending = []; self.popup?.close() }
                }
                self.rebuildMenu()
            }
        }
    }

    func rebuildMenu() {
        syncModel()
        guard !menuTracking else { return }
        let signature = "\(running)/\(busy)/\(pending.count)/\(enrolled)/\(screenHost != nil)/\(viewerWindow != nil ? watched?.name ?? "" : "")"
        guard signature != menuSignature else { return }
        menuSignature = signature
        let state = pending.isEmpty ? (screenHost != nil ? " Sharing" : (viewerWindow != nil ? " Watching" : (busy ? " Working" : ""))) : " \(pending.count)"
        item.button?.title = state
        let menu = NSMenu()
        let status = busy ? "Working on a teammate request" : (running ? "Connection running" : (enrolled ? "Connection stopped" : "Not connected to a team"))
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        add(menu, "Open Team Relay", #selector(showMain))
        if let watched = watched, viewerWindow != nil { add(menu, "Show \(watched.name)’s screen", #selector(showWatched)) }
        add(menu, screenHost == nil ? canShareWindows ? "Share a window or screen…" : "Share my screen…" : "Stop sharing", screenHost == nil ? #selector(shareFromMenu) : #selector(stopSharing))
        menu.addItem(NSMenuItem.separator())
        add(menu, "Requests\(pending.isEmpty ? "" : " (\(pending.count))")…", #selector(showRequests))
        add(menu, "How to send a request…", #selector(showSendHelp))
        add(menu, "Approvals I’ve saved…", #selector(showGrants))
        menu.addItem(NSMenuItem.separator())
        add(menu, running ? "Stop connection…" : "Start connection", running ? #selector(stopConnection) : #selector(startConnection))
        add(menu, "Restart connection…", #selector(restartConnection))
        add(menu, "Connection log…", #selector(showLogs))
        add(menu, "Check setup…", #selector(checkSetup))
        add(menu, enrolled ? "Setup and repair…" : "Connect to your team…", #selector(showSetup))
        menu.addItem(NSMenuItem.separator())
        add(menu, "Quit Team Relay", #selector(quit))
        menu.items.last?.keyEquivalent = "q"
        menu.delegate = self
        statusMenu = menu
        // Expose the same controls to keyboard/accessibility users when a
        // regular window is open, not only through the tiny status-bar icon.
        if let appMenu = NSApp.mainMenu?.items.first { appMenu.submenu = menu.copy() as? NSMenu }
    }

    // Kept off the icon until a click, so that a drag can begin there too.
    @objc func openStatusMenu() { item.menu = statusMenu; item.button?.performClick(nil); item.menu = nil }

    func menuWillOpen(_ menu: NSMenu) { menuTracking = true }
    func menuDidClose(_ menu: NSMenu) {
        menuTracking = false
        DispatchQueue.main.async { self.rebuildMenu() }
    }

    func add(_ menu: NSMenu, _ title: String, _ action: Selector) {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self; menu.addItem(entry)
    }

    func label(_ value: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, secondary: Bool = false) -> NSTextField {
        let text = NSTextField(wrappingLabelWithString: value)
        text.font = NSFont.systemFont(ofSize: size, weight: weight)
        text.textColor = secondary ? .secondaryLabelColor : .labelColor
        text.isSelectable = true
        return text
    }

    func stack(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
        let result = NSStackView(views: views)
        result.orientation = .vertical; result.alignment = .leading; result.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: result.widthAnchor).isActive = true }
        return result
    }

    func row(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let result = NSStackView(views: views)
        result.orientation = .horizontal; result.alignment = .centerY; result.spacing = spacing
        return result
    }

    func field(_ name: String, _ view: NSView, hint: String = "") -> NSStackView {
        var views: [NSView] = [label(name, weight: .medium), view]
        if !hint.isEmpty { views.append(label(hint, size: 11, secondary: true)) }
        return stack(views, spacing: 5)
    }

    func mount(_ content: NSView, in window: NSWindow, inset: CGFloat = 24) {
        let parent = NSView()
        window.contentView = parent; content.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            content.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            content.bottomAnchor.constraint(lessThanOrEqualTo: parent.bottomAnchor, constant: -inset)
        ])
    }

    @objc func showSetup() {
        if let window = setupWindow { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 570, height: 680), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Team Relay"; window.isReleasedWhenClosed = false
        serverField.placeholderString = "https://relay.your-team.com or http://192.168.1.4:8080"
        inviteField.placeholderString = "Paste the invitation your admin sent you"
        nameField.stringValue = info["name"] as? String ?? NSFullUserName()
        folderField.placeholderString = "Choose the folder your agent usually works in"
        folderField.isEditable = false
        modelField.placeholderString = "Agent default (optional override)"
        runtimeChoice.removeAllItems(); runtimeChoice.addItems(withTitles: ["Choose your agent", "Claude Code", "Codex"])
        runtimeChoice.target = self; runtimeChoice.action = #selector(runtimeChanged)
        permissionChoice.autoenablesItems = false
        permissionChoice.addItems(withTitles: ["Choose permissions", "Read-only: looks at files, changes nothing", "Auto: edits files and runs commands"])
        permissionChoice.item(at: 0)?.isEnabled = false; permissionChoice.selectItem(at: 2)
        permissionChoice.target = self; permissionChoice.action = #selector(permissionChanged)
        loginCheck.state = .on
        let browse = NSButton(title: "Choose…", target: self, action: #selector(chooseFolder)); browse.bezelStyle = .rounded
        connectButton.target = self; connectButton.action = #selector(connect); connectButton.bezelStyle = .rounded; connectButton.bezelColor = .systemBlue
        connectButton.keyEquivalent = "\r"; connectButton.controlSize = .large
        setupMessage.font = .systemFont(ofSize: 12); setupMessage.textColor = .secondaryLabelColor; setupMessage.maximumNumberOfLines = 5
        setupMessage.stringValue = "Connect installs the MCP and both skills in your agent and starts your connection. You approve incoming work here."
        let next = ActionButton("Continue") { [weak self] in
            guard let self = self else { return }
            if self.serverField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty || self.inviteField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
                self.showError("Paste the relay address and invitation your admin sent you."); return
            }
            self.joinPage?.isHidden = true; self.agentPage?.isHidden = false
            self.connectButton.keyEquivalent = "\r"
        }
        next.bezelStyle = .rounded; next.bezelColor = .systemBlue; next.controlSize = .large
        let first = stack([
            label("Join your team", size: 25, weight: .semibold),
            label("Your admin runs the relay. You just connect your agent.", secondary: true),
            field("Relay address", serverField),
            field("Invitation", inviteField),
            field("Your name", nameField),
            label("No Docker, server setup or extra account needed on your computer.", secondary: true), next
        ], spacing: 18)
        joinPage = first
        let advanced = stack([field("Model", modelField), filesCheck], spacing: 10)
        advanced.isHidden = true; advancedPage = advanced
        let advancedToggle = ActionButton("Model and file-sharing options…") { [weak self] in self?.advancedPage?.isHidden.toggle() }
        advancedToggle.bezelStyle = .rounded
        let back = ActionButton("Back") { [weak self] in self?.agentPage?.isHidden = true; self?.joinPage?.isHidden = false; self?.connectButton.keyEquivalent = "" }; back.bezelStyle = .rounded
        let second = stack([
            label(enrolled ? "Your agent connection" : "Make it your agent", size: 25, weight: .semibold),
            label("Send requests from your usual chat. Approve incoming work from the Team Relay icon in the menu bar.", secondary: true),
            field("Agent for sending and receiving", runtimeChoice),
            field("Working folder", row([folderField, browse])),
            field("What an allowed request may do", permissionChoice, hint: "You still allow each request. On Auto, your agent then works without asking again: it can change files, run commands and use the network on this Mac. rm and similar commands are blocked, but this is not a sandbox. Codex works only on Auto."),
            advancedToggle, advanced, loginCheck,
            setupMessage, row(enrolled ? [connectButton] : [back, connectButton])
        ], spacing: 12)
        agentPage = second; second.isHidden = !enrolled; first.isHidden = enrolled
        if !enrolled { connectButton.keyEquivalent = "" }
        mount(stack([first, second], spacing: 0), in: window)
        setupWindow = window
        if enrolled { applyEnrolledState() }
        window.center(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }

    func applyEnrolledState() {
        joinPage?.isHidden = true; agentPage?.isHidden = false
        serverField.stringValue = info["server"] as? String ?? serverField.stringValue
        folderField.stringValue = info["work_dir"] as? String ?? folderField.stringValue
        runtimeChoice.selectItem(at: (info["runtime"] as? String == "codex") ? 2 : 1)
        if let runtime = info["runtime"] as? String, runtime != "codex" && runtime != "claude-code" {
            runtimeChoice.addItem(withTitle: "External adapter (configured outside the app)")
            runtimeChoice.selectItem(at: runtimeChoice.numberOfItems - 1)
        }
        inviteField.stringValue = ""; inviteField.placeholderString = "Already joined — no new invitation needed"
        for control in [serverField, inviteField, nameField, folderField, modelField] { control.isEnabled = false }
        runtimeChoice.isEnabled = false; filesCheck.isEnabled = false
        let current = ["read_only", "guarded_write"].firstIndex(of: info["permission"] as? String ?? "")
        if current == nil && permissionChoice.numberOfItems == 3 { permissionChoice.addItem(withTitle: "Custom: set in config.yaml") }
        permissionChoice.selectItem(at: current.map { $0 + 1 } ?? 3)
        permissionChoice.isEnabled = current != nil && info["runtime"] as? String != "external"
        permissionChoice.item(at: 1)?.isEnabled = info["runtime"] as? String != "codex"
        modelField.stringValue = info["model"] as? String ?? ""
        permissionChanged()
        setupMessage.stringValue = "Your enrollment is saved. Finish setup checks the agent, installs missing MCP/skills and starts the connection. Existing integrations and customized skills are not overwritten. Other runtime settings remain in config.yaml for this preview."
    }

    var chosenPermission: String { permissionChoice.indexOfSelectedItem == 1 ? "read_only" : "guarded_write" }
    var permissionEdited: Bool { enrolled && permissionChoice.isEnabled && chosenPermission != info["permission"] as? String }

    @objc func permissionChanged() {
        guard enrolled else { return }
        connectButton.title = permissionEdited ? "Save and restart connection" : info["runtime"] as? String == "external" ? "Check receiving agent" : "Finish setup / repair integration"
    }

    @objc func runtimeChanged() {
        let index = runtimeChoice.indexOfSelectedItem
        permissionChoice.item(at: 1)?.isEnabled = index != 2
        // A switch to Codex must not silently grant broader tool authority.
        if index == 2 && permissionChoice.indexOfSelectedItem == 1 { permissionChoice.selectItem(at: 0) }
        let id = index == 1 ? "claude-code" : "codex"
        let available = (info["runtimes"] as? [[String: String]] ?? []).first { $0["id"] == id }?["executable"] ?? ""
        if index > 0 && available.isEmpty { setupMessage.stringValue = "Install and sign into \(index == 1 ? "Claude Code" : "Codex") first, then reopen Team Relay. Your subscription stays with your agent." }
    }

    @objc func chooseFolder() {
        guard !enrolled else { return }
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.allowsMultipleSelection = false
        picker.prompt = "Use this folder"
        if picker.runModal() == .OK, let url = picker.url { folderField.stringValue = url.path }
    }

    @objc func connect() {
        guard !setupBusy else { return }
        if enrolled && info["runtime"] as? String == "external" { checkSetup(); return }
        if !enrolled && (runtimeChoice.indexOfSelectedItem == 0 || permissionChoice.indexOfSelectedItem == 0 || folderField.stringValue.isEmpty) {
            setupMessage.stringValue = "Choose your agent, working folder and tool permissions first."; return
        }
        if !enrolled && serverField.stringValue.lowercased().hasPrefix("http://") {
            if !confirm("Use an unencrypted connection?", "HTTP sends invitation tokens, messages and files without encryption. Use this only on a trusted test LAN. Use HTTPS for a shared deployment.", button: "Use this test connection") { return }
        }
        if permissionEdited { savePermission(); return }
        setupBusy = true; connectButton.isEnabled = false
        setupMessage.stringValue = "Connecting your agent… Enrolling, installing MCP and skills, checking the runtime, and starting your connection."
        let input: [String: Any] = ["server": serverField.stringValue, "invite": inviteField.stringValue, "name": nameField.stringValue,
            "runtime": runtimeChoice.indexOfSelectedItem == 1 ? "claude-code" : "codex", "work_dir": folderField.stringValue,
            "permission": chosenPermission, "model": modelField.stringValue,
            "share_files": filesCheck.state == .on]
        var connected = false
        call([enrolled ? "finish" : "join"], input: enrolled ? nil : input) { result in
            self.setupBusy = false; self.connectButton.isEnabled = true
            switch result {
            case .success:
                self.inviteField.stringValue = ""
                UserDefaults.standard.set(true, forKey: "setupCompleted")
                if self.loginCheck.state == .on {
                    do { try SMAppService.mainApp.register() } catch { self.showError("Connected, but opening at login needs attention in System Settings → General → Login Items. \(error.localizedDescription)") }
                }
                self.setupWindow?.close()
                self.model.notice = Notice(title: "You’re connected", detail: "To ask a teammate’s agent for help, start a new chat in Claude Code or Codex and say “Find my teammates using Team Relay”.")
                connected = true
            case .failure(let error): self.setupMessage.stringValue = error.localizedDescription; self.showError(error.localizedDescription)
            }
            // Enrollment may have succeeded even if runtime or integration
            // failed. Re-discover it so Retry never consumes another invite.
            self.call(["info"]) { result in
                if case .success(let value) = result, let info = value as? [String: Any] {
                    self.info = info; self.enrolled = info["enrolled"] as? Bool ?? false
                    if self.enrolled { self.applyEnrolledState() }
                    if connected && self.enrolled { self.model.loaded = false } // Until the first status check.
                    self.refresh(); self.rebuildMenu()
                }
                if connected { self.showMain() }
            }
        }
    }

    func savePermission() {
        let mode = chosenPermission
        if mode == "guarded_write" && !confirm("Let allowed requests change files and run commands?", "Your agent will then work on them without asking you again. You still allow each request, and approvals you saved before are cleared.", button: "Use Auto") { return }
        setupBusy = true; connectButton.isEnabled = false
        setupMessage.stringValue = "Changing permissions and restarting your connection…"
        call(["permission", mode]) { result in
            self.setupBusy = false; self.connectButton.isEnabled = true
            switch result {
            case .success: self.setupMessage.stringValue = mode == "read_only" ? "Saved. Allowed requests can now only read." : "Saved. Allowed requests can now change files and run commands."
            case .failure(let error): self.setupMessage.stringValue = error.localizedDescription; self.showError(error.localizedDescription)
            }
            let message = self.setupMessage.stringValue
            self.call(["info"]) { result in // It shows what was really saved.
                if case .success(let value) = result, let info = value as? [String: Any] { self.info = info; self.applyEnrolledState(); self.setupMessage.stringValue = message }
                self.refresh()
            }
        }
    }

    func showApproval(_ notice: [String: Any]) {
        if notice["requires_person"] as? Bool == true, let invite = ScreenInvite(notice["prompt_preview"] as? String ?? "") { showScreenInvite(notice, invite); return }
        popup?.close()
        displayedRequestID = notice["request_id"] as? String
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 385), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Team Relay request"; panel.level = .floating; panel.isReleasedWhenClosed = false
        let name = notice["requester_display_name"] as? String ?? "A teammate"
        let title = notice["title"] as? String ?? "Request for your agent"
        let preview = label(notice["prompt_preview"] as? String ?? "Open the full request to read more.")
        preview.maximumNumberOfLines = 4
        let scope = ActionPopup(); scope.addItems(withTitles: ["Ask every time", "Allow this conversation for 30 minutes", "Always allow this teammate", "Always allow everyone in my team"])
        let allow = PrimaryButton("Allow once") { [weak self] in
            let levels = ["ask_always", "conversation_30m", "teammate_always", "all_always"]
            let level = levels[scope.indexOfSelectedItem]
            if level != "ask_always", !(self?.confirm("Save this allowance?", "\(scope.titleOfSelectedItem ?? ""). Future matching requests can start without another approval. You can revoke this from Approvals I’ve saved.", button: "Allow and save") ?? false) { return }
            allowAction(self, notice, level)
        }
        allow.bezelStyle = .rounded; allow.bezelColor = .systemBlue; allow.controlSize = .large
        scope.onChange = { [weak scope, weak allow] in allow?.title = scope?.indexOfSelectedItem == 0 ? "Allow once" : "Allow and save" }
        let deny = ActionButton("Deny") { [weak self] in self?.decide(notice, action: ["deny", notice["request_id"] as? String ?? ""]) }
        deny.bezelStyle = .rounded
        let inspect = ActionButton("Read full request…") { [weak self] in self?.inspect(notice) }; inspect.bezelStyle = .rounded
        let reply = ActionButton("Reply myself…") { [weak self] in
            guard let self = self, let text = self.ask("Reply to \(name)", "Your agent does not run. \(name) sees that you wrote this yourself.", button: "Send reply", height: 90) else { return }
            self.decide(notice, action: ["reply", notice["request_id"] as? String ?? ""], input: ["answer": text])
        }
        reply.bezelStyle = .rounded
        let session = ActionButton("Allow with my session…") { [weak self] in
            guard let self = self, let id = self.ask("Continue from one of your sessions", "Paste a Claude Code session ID (run /status in that session). Your agent answers from a copy of it. Anything in that session can end up in the answer, now and in later approved turns of this conversation.", button: "Allow once", height: 24) else { return }
            self.decide(notice, action: ["approve", notice["request_id"] as? String ?? "", "ask_always", id])
        }
        session.bezelStyle = .rounded
        session.isHidden = !(info["runtime"] as? String ?? "").hasPrefix("claude")
        let forPerson = notice["requires_person"] as? Bool ?? false
        let details = label(RequestDetails(notice["context"]).full, size: 12, secondary: true)
        details.maximumNumberOfLines = 6; details.isHidden = details.stringValue.isEmpty
        let attachments = notice["attachments"] as? [Any] ?? []
        let modes = (notice["requested_access"] as? [[String: Any]] ?? []).map { $0["mode"] as? String }
        let permission = info["permission"] as? String
        let rules = permission == "read_only" || !modes.isEmpty && modes.allSatisfy { $0 == "read_only" } ? "Read-only: no changes, no commands"
            : permission == "guarded_write" ? "Auto: can change files and run commands" : "Your local tool rules still apply"
        let body = stack([label(forPerson ? "\(name) sent this to you" : "\(name) is asking your agent", size: 17, weight: .semibold), label(title, weight: .medium), preview, details,
            label("\(attachments.count) file(s) · \(rules)", size: 11, secondary: true), row([inspect, reply]), scope, session, row([deny, allow])])
        mount(body, in: panel, inset: 18)
        placeBelowIcon(panel)
        popup = panel; panel.orderFrontRegardless()
    }

    func placeBelowIcon(_ panel: NSPanel) {
        guard let button = item.button, let window = button.window, let screen = window.screen else { panel.center(); return }
        let rect = window.convertToScreen(button.frame), size = panel.contentLayoutRect.size
        panel.setFrameOrigin(NSPoint(x: min(max(rect.midX-size.width/2, screen.visibleFrame.minX+8), screen.visibleFrame.maxX-size.width-8), y: screen.visibleFrame.maxY-size.height-8))
    }

    func decide(_ notice: [String: Any], action: [String], input: [String: Any]? = nil) {
        popup?.close()
        call(action, input: input) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.refresh()
        }
    }

    func inspect(_ notice: [String: Any]) {
        call(["inspect", notice["request_id"] as? String ?? ""]) { result in
            switch result {
            case .success(let data):
                let proposal = data as? [String: Any] ?? [:], details = RequestDetails(notice["context"]).full
                let files = (proposal["attachments"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "File" }.joined(separator: "\n")
                let access = (proposal["requested_access"] as? [[String: Any]] ?? []).map { "\($0["workspace_alias"] as? String ?? "Workspace"): \($0["mode"] as? String ?? "local policy")" }.joined(separator: "\n")
                self.showText("Full request", "From: \(proposal["requester_display_name"] as? String ?? "Teammate")\n\(proposal["title"] as? String ?? "")\n\n\(proposal["prompt"] as? String ?? "")\n\n\(details.isEmpty ? "" : "About this request, as the sender’s app reported it\n" + details + "\n\n")Requested workspaces\n\(access.isEmpty ? "Your configured default folder and policy" : access)\n\nFiles\n\(files.isEmpty ? "None" : files)\n\nNo file contents are downloaded until you approve.")
            case .failure(let error): self.showError(error.localizedDescription)
            }
        }
    }

    @objc func showRequests() {
        if let notice = pending.first { showApproval(notice) }
        else { showText("Requests", busy ? "Your agent is working on an approved request. The Activity tab shows its answer when it finishes. Further approval controls are locked until the active runtime finishes." : "No requests waiting. When a teammate asks your agent for help, a compact approval window appears below the Team Relay icon in the menu bar.") }
    }
    @objc func showSendHelp() {
        showText("Send your first request", "Team Relay sends requests from your usual agent chat.\n\nAfter setup, start a NEW chat in your selected Claude Code or Codex client so it loads the MCP and skills.\n\nTry:\n\n  Find my available teammates using Team Relay.\n\nThen:\n\n  Ask <teammate>’s agent to explain how their repository handles authentication. Ask for a short summary and relevant file paths.\n\nYour agent finds the exact teammate and sends the request through the Team Relay MCP. Your teammate approves it here; the answer and any returned files come back to your agent.\n\nYou do not need to run a separate sender command or install a server.\n\nStopping the connection stops incoming work. Your agent’s outgoing MCP remains available. Quitting Team Relay leaves the connection running.")
    }
    @objc func showGrants() {
        call(["approval-grants"]) { result in
            switch result {
            case .success(let data):
                let grants = (data as? [String: Any])?["grants"] as? [[String: Any]] ?? []
                if grants.isEmpty { self.showText("Saved approvals", "No saved allowances. You are asked for each incoming request."); return }
                let menu = NSMenu()
                for grant in grants {
                    let id = grant["id"] as? String ?? grant["grant_id"] as? String ?? ""
                    let entry = NSMenuItem(title: "Revoke \(grant["level"] as? String ?? "allowance") · \(grant["requester_display_name"] as? String ?? "team")", action: #selector(self.revokeGrant(_:)), keyEquivalent: "")
                    entry.target = self; entry.representedObject = id; menu.addItem(entry)
                }
                menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            case .failure(let error): self.showError(error.localizedDescription)
            }
        }
    }
    @objc func revokeGrant(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, !id.isEmpty else { return }
        if confirm("Revoke this allowance?", "New matching requests will need approval again. Work already running is not cancelled.", button: "Revoke") {
            call(["revoke-approval-grant", id]) { result in if case .failure(let error) = result { self.showError(error.localizedDescription) } }
        }
    }
    @objc func showLogs() { presentAction("logs", title: "Connection log") }
    @objc func checkSetup() { presentAction("doctor", title: "Setup check") }
    func presentAction(_ action: String, title: String) {
        call([action]) { result in
            switch result {
            case .success(let value): self.showText(title, (value as? [String: Any])?["text"] as? String ?? self.pretty(value), refresh: { self.presentAction(action, title: title) })
            case .failure(let error): self.showError(error.localizedDescription)
            }
        }
    }
    @objc func startConnection() { performService("start") }
    @objc func stopConnection() { if confirm("Stop incoming requests?", "This stops the local connection and may interrupt active work. Your outgoing MCP remains installed. You can start it again from this menu.", button: "Stop connection") { performService("stop") } }
    @objc func restartConnection() { if confirm("Restart your connection?", "Any active teammate work may be interrupted. Saved enrollment and permissions are kept.", button: "Restart") { performService("restart") } }
    func performService(_ action: String) {
        call([action]) { result in if case .failure(let error) = result { self.showError(error.localizedDescription) }; self.refresh() }
    }
    @objc func quit() { NSApp.terminate(nil) }

    func pretty(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return String(describing: value) }
        return String(data: data, encoding: .utf8) ?? ""
    }
    func showText(_ title: String, _ text: String, refresh: (() -> Void)? = nil) {
        let window = textWindows[title] ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 510), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title; window.isReleasedWhenClosed = false
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let view = NSTextView(); view.isEditable = false; view.isRichText = false; view.font = .systemFont(ofSize: 13)
        view.string = text; view.textContainerInset = NSSize(width: 14, height: 14)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]; view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 390).isActive = true
        var elements: [NSView] = [scroll]
        if let refresh = refresh { let button = ActionButton("Refresh", action: refresh); button.bezelStyle = .rounded; elements.append(button) }
        mount(stack(elements), in: window)
        if textWindows[title] == nil { window.center() }
        textWindows[title] = window
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }
    func showError(_ text: String) {
        let alert = NSAlert(); alert.messageText = "Team Relay needs attention"; alert.informativeText = text; alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
    func ask(_ title: String, _ body: String, button: String, height: CGFloat) -> String? {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = body
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: height))
        field.setAccessibilityLabel(title)
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.addButton(withTitle: button); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
    func confirm(_ title: String, _ body: String, button: String) -> Bool {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = body
        alert.addButton(withTitle: button); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true); return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: Screen sharing

extension RelayApp {
    @objc func shareFromMenu() {
        model.tab = .people; showMain()
        loadPeople {
            let online = self.model.people.filter { $0.online }
            if online.count == 1 { self.choose(online[0]) }
            else if online.isEmpty, self.model.problem == nil { self.model.notice = Notice(title: "Nobody is online", detail: "You can share once a teammate’s Mac is on and connected.") }
        }
    }

    // The invitation goes out only after a window is chosen.
    @available(macOS 14.0, *)
    func pickWindow(for agent: [String: Any]) {
        guard screenHost == nil else { return }
        closeWindowPicker()
        let picker = WindowPicker { result in
            switch result {
            case .success(let filter?):
                guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
                var id: CGWindowID?
                if #available(macOS 15.2, *) { id = filter.includedWindows.first?.windowID }
                self.share(with: agent, what: "One window", display: nil, windowID: id, on: screen) { $0.capture(window: filter) }
            case .success(nil): self.closeWindowPicker()
            case .failure(let error): self.closeWindowPicker(); self.showError("Could not open the window picker. \(error.localizedDescription)")
            }
        }
        windowPicker = picker; picker.present()
    }

    func closeWindowPicker() {
        if #available(macOS 14.0, *) { (windowPicker as? WindowPicker)?.close() }
        windowPicker = nil
    }

    func share(with agent: [String: Any], what: String, display: CGDirectDisplayID?, windowID: CGWindowID? = nil, on screen: NSScreen, capture: @escaping (ScreenHost) -> Void) {
        guard screenHost == nil, let target = agent["agent_id"] as? String else { return }
        let invite: ScreenInvite
        do { invite = try ScreenInvite() } catch { closeWindowPicker(); showError(error.localizedDescription); return }
        let name = agent["display_name"] as? String ?? "Teammate"
        let host = ScreenHost(invite: invite), overlay = PointerOverlay(name: name, color: Person.color(name), displayID: display, windowID: windowID)
        let frame = SharingFrame(on: screen, isWindow: display == nil, windowID: windowID) { [weak self] in self?.stopSharing() }
        var requestID: String?, joined = false, over = false
        let withdraw = { if let id = requestID, !joined { self.call(["cancel-request", id]) { _ in } } }
        host.onReady = { port in
            self.call(["share-screen"], input: ["target_agent_id": target, "invite": invite.text]) { result in
                switch result {
                case .success(let value):
                    requestID = (value as? [String: Any])?["request_id"] as? String
                    if over { withdraw() } else if let id = requestID { self.openHostTunnel(id, port: port) }
                case .failure(let error): host.stop(); self.showError(error.localizedDescription)
                }
            }
        }
        host.onJoined = { throughRelay in
            joined = true
            if !throughRelay { self.hostTunnel?.stop(); self.hostTunnel = nil }
            self.model.sharing?.joined = true; self.model.sharing?.viaRelay = throughRelay
            frame.show("\(name) can see this \(display == nil ? "window" : "screen")\(throughRelay ? ", via relay" : "")")
            capture(host)
        }
        host.onPointer = { if !over { overlay.show($0, in: $1) } }
        let outline = { (place: CGRect?) in
            let top = NSScreen.screens.first?.frame.height ?? 0
            frame.follow(place.map { CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height) })
        }
        host.onMoved = { if !over { outline($0?.onScreen) } }
        host.onEnd = { reason in
            over = true; overlay.close(); withdraw(); self.closeWindowPicker(); self.hostTunnel?.stop(); self.hostTunnel = nil
            frame.close(); self.sharingFrame = nil; self.model.sharing = nil; self.screenHost = nil; self.rebuildMenu()
            if let reason = reason { self.tell("You’re no longer sharing", reason) }
        }
        model.notice = nil; screenHost = host; sharingFrame = frame; model.sharing = Sharing(name: name, what: what); rebuildMenu()
        frame.show("Waiting for \(name) to join: \(what)")
        if let id = windowID { // Shows a wrong choice before anyone sees it.
            var last: CGRect?
            let look = { let now = DesktopWindow.visibleFrame(of: id); if now != last { last = now; outline(now) } }
            look()
            // Once they join, the picture itself says where the window is.
            Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { if joined || over { $0.invalidate() } else { look() } }
        }
        host.start()
        // The invitation expires at the relay after ten minutes too.
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak host] in if !joined { host?.stop() } }
    }

    // Waits at the relay for a teammate on another network. Without it, sharing
    // still works on this one. A viewer who fails to join uses up the stream, so
    // open another while the invitation is waiting.
    func openHostTunnel(_ requestID: String, port: UInt16) {
        weak var current: ScreenTunnel?
        let tunnel = ScreenTunnel(helper: helper, serviceConfig: serviceConfig, arguments: [requestID, String(port)], ready: { _ in }, ended: {
            guard let ended = current, self.hostTunnel === ended, !ended.stopped else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self.hostTunnel === ended { self.openHostTunnel(requestID, port: port) } }
        })
        current = tunnel; hostTunnel = tunnel
    }

    @objc func stopSharing() { screenHost?.stop() }

    func showScreenInvite(_ notice: [String: Any], _ invite: ScreenInvite) {
        popup?.close()
        displayedRequestID = notice["request_id"] as? String
        let name = notice["requester_display_name"] as? String ?? "A teammate"
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 135), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Team Relay screen share"; panel.level = .floating; panel.isReleasedWhenClosed = false
        let join = PrimaryButton("Join") { [weak self] in self?.joinScreen(notice, invite, name: name) }
        let decline = ActionButton("Decline") { [weak self] in self?.decide(notice, action: ["deny", notice["request_id"] as? String ?? ""]) }
        decline.bezelStyle = .rounded
        mount(stack([label("\(name) wants to show you their screen", size: 17, weight: .semibold),
            label("\(name) sees where you point. You can’t click or type on their Mac.", size: 11, secondary: true), row([decline, join])]), in: panel, inset: 18)
        placeBelowIcon(panel)
        popup = panel; panel.orderFrontRegardless()
    }

    // Direct first: on the same network it is quicker and costs the relay
    // nothing. Otherwise ask the relay to carry the same encrypted stream.
    func joinScreen(_ notice: [String: Any], _ invite: ScreenInvite, name: String) {
        popup?.close()
        guard model.connecting == nil else { return }
        guard screenViewer == nil, viewerTunnel == nil else { showError("Close the screen you are already viewing first."); return }
        model.choosing = nil; model.connecting = Connecting(id: notice["request_id"] as? String ?? "", name: name)
        showMain()
        let failed = { (reason: String) in
            self.cancelJoin()
            self.tell("Could not reach \(name)’s Mac", "They may have stopped sharing. Through the relay: \(reason)\nOn the same network, also check System Settings → Privacy & Security → Local Network on both Macs.")
        }
        watch(notice, invite, name: name, relayPort: nil) {
            var tunnel: ScreenTunnel?
            tunnel = ScreenTunnel(helper: self.helper, serviceConfig: self.serviceConfig, arguments: [notice["request_id"] as? String ?? ""], ready: { result in
                guard let opened = tunnel, self.viewerTunnel === opened else { return }
                tunnel = nil
                switch result {
                case .success(let port): self.watch(notice, invite, name: name, relayPort: port) { failed("their Mac did not answer.") }
                case .failure(let error): failed(error.localizedDescription)
                }
            })
            self.viewerTunnel = tunnel
        }
    }

    func cancelJoin() {
        let viewer = screenViewer
        model.connecting = nil; screenViewer = nil; viewer?.stop()
        viewerTunnel?.stop(); viewerTunnel = nil
    }

    func watch(_ notice: [String: Any], _ invite: ScreenInvite, name: String, relayPort: UInt16?, unreachable: @escaping () -> Void) {
        let viewer = ScreenViewer(invite: invite, relayPort: relayPort)
        let view = ScreenView(frame: NSRect(x: 0, y: 0, width: 1100, height: 688))
        let controls = WatchModel(name: name, view: view)
        view.onPointer = { [weak viewer] in viewer?.send($0) }
        viewer.onTheirPointer = { [weak view] in
            if !controls.canFollow { controls.canFollow = true }
            view?.theirPointer($0)
        }
        viewer.onJoined = { [weak viewer] in
            guard let viewer = viewer, self.screenViewer === viewer else { return } // Cancelled meanwhile.
            self.model.connecting = nil
            // Closes the invitation; the key has now been used.
            self.decide(notice, action: ["reply", notice["request_id"] as? String ?? ""], input: ["answer": "Joined the screen share."])
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "\(name)’s screen"; window.subtitle = relayPort == nil ? "" : "Via relay"; window.isReleasedWhenClosed = false
            let content = NSView(frame: view.frame), hud = NSHostingView(rootView: WatchControls(model: controls))
            view.autoresizingMask = [.width, .height]; hud.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view); content.addSubview(hud); window.contentView = content
            NSLayoutConstraint.activate([hud.centerXAnchor.constraint(equalTo: content.centerXAnchor), hud.bottomAnchor.constraint(equalTo: content.bottomAnchor)])
            window.contentMinSize = NSSize(width: 420, height: 260)
            window.collectionBehavior = [.fullScreenPrimary]; window.delegate = self
            self.viewerWindow = window; self.watched = (name, relayPort != nil)
            window.center(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view); controls.wake()
            self.rebuildMenu()
        }
        viewer.onSample = { [weak viewer, weak view] sample in
            guard let view = view else { return }
            if let format = CMSampleBufferGetFormatDescription(sample) {
                let size = CMVideoFormatDescriptionGetDimensions(format)
                view.videoSize = CGSize(width: Int(size.width), height: Int(size.height))
            }
            if view.failed { view.flush(); viewer?.requestKeyframe() }
            view.enqueue(sample)
        }
        viewer.onEnd = { [weak viewer] joined in
            // Already nil or replaced when the person closed the window here.
            guard let viewer = viewer, self.screenViewer === viewer else { return }
            self.screenViewer = nil; self.viewerWindow?.close(); self.viewerWindow = nil; self.watched = nil; self.rebuildMenu()
            if !joined { unreachable(); return }
            self.viewerTunnel?.stop(); self.viewerTunnel = nil
            self.tell("The screen share has ended", "\(name) or you stopped it, or the connection was lost")
        }
        screenViewer = viewer; viewer.start()
    }
}

extension RelayApp: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === viewerWindow, let viewer = screenViewer else { return }
        screenViewer = nil; viewerWindow = nil; watched = nil; viewer.stop()
        viewerTunnel?.stop(); viewerTunnel = nil; rebuildMenu()
    }
    func windowDidMiniaturize(_ notification: Notification) { syncModel() }
    func windowDidDeminiaturize(_ notification: Notification) { syncModel() }
}

private func allowAction(_ app: RelayApp?, _ notice: [String: Any], _ level: String) {
    app?.decide(notice, action: ["approve", notice["request_id"] as? String ?? "", level])
}

class ActionButton: NSButton {
    let handler: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        handler = action; super.init(frame: .zero); self.title = title; self.target = self; self.action = #selector(invokeAction)
    }
    required init?(coder: NSCoder) { fatalError("not supported") }
    @objc func invokeAction() { handler() }
}

// AppKit dims ordinary default-button bezels in a non-activating panel. Draw
// this explicit action ourselves so approval remains blue without taking focus
// or assigning Return to an unsolicited incoming request.
final class PrimaryButton: ActionButton {
    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: max(110, size.width + 24), height: 32)
    }
    override func draw(_ dirtyRect: NSRect) {
        (isHighlighted ? NSColor.systemBlue.blended(withFraction: 0.16, of: .black)! : NSColor.systemBlue).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        let text = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width-size.width)/2, y: (bounds.height-size.height)/2))
    }
}

final class ActionPopup: NSPopUpButton {
    var onChange: (() -> Void)?
    init() { super.init(frame: .zero, pullsDown: false); target = self; action = #selector(changed) }
    required init?(coder: NSCoder) { fatalError("not supported") }
    @objc func changed() { onChange?() }
}

// The app icon's two pointers. A template, so macOS colours it for the menu bar.
func menuBarLogo() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
        let pointer = NSBezierPath(), points: [(CGFloat, CGFloat)] = [(60, 62), (145, 126), (107, 131), (126, 165), (105, 174), (88, 138), (60, 160)]
        for (index, point) in points.enumerated() {
            let place = NSPoint(x: (point.0 - 128) / 8.6 + 8.1, y: (point.1 - 128) / 8.6 + 8.3)
            if index == 0 { pointer.move(to: place) } else { pointer.line(to: place) }
        }
        pointer.close(); pointer.fill()
        let turn = NSAffineTransform(); turn.translateX(by: 18, yBy: 18); turn.rotate(byDegrees: 180)
        let other = turn.transform(pointer)
        // One colour, so a gap keeps the two apart.
        NSGraphicsContext.current?.compositingOperation = .clear
        other.lineWidth = 1.8; other.stroke()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        other.fill()
        return true
    }
    image.isTemplate = true; image.accessibilityDescription = "Team Relay"
    return image
}

@main
enum Main {
    static let delegate = RelayApp()
    static func main() {
        let application = NSApplication.shared
        application.delegate = delegate
        application.run()
    }
}
