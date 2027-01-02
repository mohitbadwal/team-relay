import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI
import UserNotifications

// A native, local-only UI. The helper receives structured input over stdin;
// neither invitations nor approval credentials appear in arguments or URLs.
final class RelayApp: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem!
    var timer: Timer?
    var stateWatch: FolderWatch?
    var changeLook: DispatchWorkItem?, lastChange = Date.distantPast
    var requestsSaved = "" // Which version of the file with the waiting requests was seen.
    var lookAgain = false // Something changed during a look.
    var missed = false // A look failed, so what changed is not known yet.
    var peopleAsked = Date.distantPast, downSince = Date()
    var polling = false
    var running = false
    var busy = false
    var locked = false // Busy, and the receiver does not know this app yet.
    let clicks = ClickKey()
    var enrolled = false
    var pause: Pause? // While this person takes no requests.
    var pending: [[String: Any]] = []
    var seen = Set<String>()
    var phonesAsked = Date.distantPast, confirming = false // A phone is being confirmed here.
    var tone: NSSound? // Kept while it plays.
    var toldEarly = Set<String>() // Announced while they could not be answered yet.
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
    let pets = PetScreen()
    lazy var model = AppModel(app: self)
    var agents: [[String: Any]] = []
    var loadingPeople = false
    var afterPeople: [() -> Void] = []
    var markingRead = false
    var watched: (name: String, viaRelay: Bool, microphone: Bool)?
    var windowPicker: NSObject?
    var screenViewer: ScreenViewer?
    var hostTunnel: ScreenTunnel?
    var viewerTunnel: ScreenTunnel?
    var viewerWindow: NSWindow?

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
        item.button?.target = self; item.button?.action = #selector(iconClicked)
        if let button = item.button {
            let grip = Grip(self); grip.frame = button.bounds; grip.autoresizingMask = [.width, .height]
            grip.enabled = { [weak self] in canShareWindows && self?.enrolled == true && self?.screenHost == nil }
            grip.click = { [weak self] in self?.iconClicked() }; grip.rightClick = { [weak self] in self?.openStatusMenu() }
            grip.toolTip = canShareWindows ? "Team Relay. Drag onto a window to share it. Right-click for more." : "Team Relay. Right-click for more."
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
        setUpNotifications()
        model.reminders = UserDefaults.standard.dictionary(forKey: "reminders") as? [String: Date] ?? [:]
        start(atLogin: atLogin)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in self.refresh() }
    }
    // An answer that is open counts as read once someone is here to read it, and
    // they may come from System Settings.
    func applicationDidBecomeActive(_ notification: Notification) { refresh(); if model.loaded { checkNotifications() } }

    // MARK: Hearing of changes

    // The server pushes a request to the receiver, the receiver saves it in its
    // folder, and macOS says that something there changed. So a request shows at
    // once, and nothing runs while nothing happens.
    func watchState() {
        guard let folder = info["state_dir"] as? String, stateWatch?.path != folder || stateWatch?.gone == true else { return }
        stateWatch = FolderWatch(folder) { [weak self] in self?.stateChanged() }
    }
    func stateChanged() {
        // A request that came or went is worth a look at once. An agent at work also
        // saves every step, so look at those only now and then.
        let file = try? FileManager.default.attributesOfItem(atPath: (stateWatch?.path ?? "") + "/pending_requests.json")
        let saved = "\(file?[.systemFileNumber] ?? "") \((file?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        let atOnce = saved != requestsSaved; requestsSaved = saved
        guard atOnce || changeLook == nil else { return }
        changeLook?.cancel()
        let look = DispatchWorkItem { self.changeLook = nil; self.lastChange = Date(); self.refresh() }
        changeLook = look
        DispatchQueue.main.asyncAfter(deadline: .now() + (atOnce ? 0.15 : max(0.15, (busy ? 3 : 1) - Date().timeIntervalSince(lastChange))), execute: look)
    }
    var windowSeen: Bool { mainWindow?.isVisible == true && mainWindow?.occlusionState.contains(.visible) == true }
    // No file says that the receiver crashed, that its lock ended or who is online.
    var nextLook: TimeInterval {
        if stateWatch == nil || missed { return 4 }
        if !running { return Date().timeIntervalSince(downSince) < 60 ? 4 : 30 }
        if busy || model.activity.contains(where: { !$0.sent && $0.working }) { return 4 }
        return windowSeen ? 30 : 60
    }
    func planLook() {
        timer?.invalidate()
        // Also when a pause ends or a reminder is due. One that is due but cannot be told yet waits for a normal look.
        let due = (Array(model.reminders.values) + [pause?.until].compactMap { $0 }).filter { $0 > Date() }.map { $0.timeIntervalSinceNow + 0.5 }.min() ?? .infinity
        let next = Timer(timeInterval: max(0.5, min(nextLook, due)), repeats: false) { [weak self] _ in self?.refresh() }
        next.tolerance = next.timeInterval / 10
        RunLoop.main.add(next, forMode: .common); timer = next
    }

    func start(atLogin: Bool) {
        call(["info"]) { result in
            switch result {
            case .success(let data):
                self.model.startProblem = nil
                self.take(data as? [String: Any] ?? [:])
                if !self.enrolled { self.model.loaded = true } // Otherwise after the first status check.
                self.rebuildMenu()
                let finished = UserDefaults.standard.bool(forKey: "setupCompleted")
                if self.enrolled && !finished {
                    self.model.settingsTab = .agent; self.model.place = .settings
                    self.model.notice = Notice(title: "Finish your setup", detail: "You’ve joined the team. Finish or repair setup below connects your agent.")
                }
                if !self.enrolled || !finished || !atLogin { self.showMain() }
                self.refresh(); self.checkNotifications()
                if self.enrolled { self.updateSkills(); self.loadPet() }
            case .failure(let error): self.model.startProblem = error.localizedDescription; self.showMain()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if viewerWindow?.isMiniaturized == true { showWatched() } else { showMain() }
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
            let signed = ClickKey.actions.contains(arguments[0])
            process.arguments = ["app", "--service-config", configuration] + (signed ? ["click"] : arguments)
            process.standardOutput = output; process.standardError = output
            process.standardInput = stdin
            // Finder does not inherit a shell's PATH. Keep common agent install
            // locations available without executing a login shell or rc files.
            var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TEAM_RELAY_") }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = [home+"/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
            process.environment = env
            do {
                let input = signed ? try self.clicks.sign(arguments, answer: input?["answer"] as? String ?? "") : input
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
        planLook()
        guard enrolled && !setupBusy else { return }
        guard !polling else { lookAgain = true; return }
        polling = true; missed = false; watchState()
        if windowSeen, Date().timeIntervalSince(peopleAsked) > 25 { loadPeople(); checkNotifications() }
        checkPhones()
        loadActivity() // Also with the window closed: it announces answers.
        call(["status"]) { result in
            defer { self.model.set(\.loaded, true) }
            guard case .success(let value) = result, let status = value as? [String: Any] else {
                if self.running { self.downSince = Date() }
                self.running = false; self.rebuildMenu(); self.looked(); return
            }
            let wasRunning = self.running; self.running = status["running"] as? Bool ?? false
            if wasRunning && !self.running { self.downSince = Date() }
            self.pause = Pause(status["pause"]); if self.pause?.over == true { self.pause = nil }
            self.syncModel()
            if !self.running { self.busy = false; self.locked = false; self.pending = []; self.rebuildMenu(); self.looked(); return }
            self.call(["pending"]) { result in
                switch result {
                case .success(let value):
                    // While locked, requests can be seen but not answered.
                    let value = value as? [String: Any] ?? [:], wasLocked = self.locked
                    self.busy = value["busy"] as? Bool ?? false; self.locked = value["locked"] as? Bool ?? false
                    let waiting = (value["requests"] as? [[String: Any]] ?? []).compactMap { record in (record["notice"] as? [String: Any])?.merging(["saved_approval": record["saved_approval"] ?? ""]) { $1 } }.filter {
                        $0["status"] as? String == "awaiting_approval" && self.model.decided[$0["request_id"] as? String ?? ""] == nil && (goDate($0["expires_at"] as? String ?? "") ?? .distantFuture) > Date()
                    }
                    let gone = Set(self.pending.compactMap { $0["request_id"] as? String }).subtracting(waiting.compactMap { $0["request_id"] as? String })
                    if !gone.isEmpty, Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(gone)) }
                    self.pending = waiting; self.syncModel()
                    let kept = self.model.reminders.filter { id, _ in waiting.contains { $0["request_id"] as? String == id } }
                    if kept != self.model.reminders { self.model.reminders = kept }
                    self.announceRequests(); self.keepReminders()
                    if wasLocked && !self.locked && self.model.choosing == nil { self.opened() } // It could not be read until now.
                case .failure: self.missed = true // What was waiting still is.
                }
                self.rebuildMenu(); self.looked()
            }
        }
    }
    private func looked() {
        polling = false; planLook()
        if lookAgain { lookAgain = false; refresh() }
    }

    func rebuildMenu() {
        syncModel(); showPets()
        guard !menuTracking else { return }
        let signature = "\(running)/\(pause?.title ?? "")/\(busy)/\(needingYou)/\(enrolled)/\(screenHost != nil)/\(viewerWindow != nil ? watched?.name ?? "" : "")"
        guard signature != menuSignature else { return }
        menuSignature = signature
        item.button?.title = (needingYou == 0 ? "" : " \(needingYou)") + (screenHost != nil ? " Sharing" : viewerWindow != nil ? " Watching" : busy ? " Working" : running && pause != nil ? " Paused" : "")
        let menu = NSMenu()
        add(menu, "Open Team Relay", #selector(showMain))
        if let watched = watched, viewerWindow != nil { add(menu, "Show \(watched.name)’s screen", #selector(showWatched)) }
        if screenHost != nil { add(menu, "Stop sharing", #selector(stopSharing)) }
        menu.addItem(NSMenuItem.separator())
        if running && pause != nil {
            let state = NSMenuItem(title: pause?.title ?? "", action: nil, keyEquivalent: ""); menu.addItem(state)
            add(menu, "Resume requests", locked ? nil : #selector(resume))
        } else if running {
            let choices = NSMenu(), entry = NSMenuItem(title: "Pause requests", action: nil, keyEquivalent: "")
            add(choices, "For 1 hour", #selector(pauseHour)); add(choices, "Until I resume", #selector(pauseOpen))
            entry.submenu = choices; menu.addItem(entry)
        }
        if enrolled { add(menu, "Settings…", #selector(showSettings)); menu.items.last?.keyEquivalent = "," }
        add(menu, "Quit Team Relay", #selector(quit))
        menu.items.last?.keyEquivalent = "q"
        menu.delegate = self
        statusMenu = menu
        // Expose the same controls to keyboard/accessibility users when a
        // regular window is open, not only through the tiny status-bar icon.
        if let appMenu = NSApp.mainMenu?.items.first { appMenu.submenu = menu.copy() as? NSMenu }
    }

    @objc func iconClicked() {
        // The oldest that needs an answer, else the oldest.
        let waiting = pending.map(Incoming.init)
        if let first = waiting.first(where: { !$0.queued && !model.later($0) }) ?? waiting.first { model.place = .request(first.id) }
        showMain()
    }
    @objc func pauseHour() { change(["pause", "60"]) }
    @objc func pauseOpen() { change(["pause"]) }
    @objc func resume() { change(["resume"]) }
    private func change(_ action: [String]) {
        call(action) { result in
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.refresh()
        }
    }
    @objc func showSettings() { model.place = .settings; showMain() }
    @objc func quit() { NSApp.terminate(nil) }

    // Kept off the icon until a right click, so that a drag can begin there too.
    @objc func openStatusMenu() { item.menu = statusMenu; item.button?.performClick(nil); item.menu = nil }

    func menuWillOpen(_ menu: NSMenu) { menuTracking = true }
    func menuDidClose(_ menu: NSMenu) {
        menuTracking = false
        DispatchQueue.main.async { self.rebuildMenu() }
    }

    func add(_ menu: NSMenu, _ title: String, _ action: Selector?) {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self; menu.addItem(entry)
    }
}

// MARK: Screen sharing

extension RelayApp {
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
        let frame = SharingFrame(on: screen, isWindow: display == nil, windowID: windowID, microphone: { [weak self] in self?.toggleMicrophone() }, mute: { [weak host] in host?.voice.mute($0) }) { [weak self] in self?.stopSharing() }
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
        host.voice.onFailed = { reason in if !over { self.setMicrophone(false); self.tell("\(name) can’t hear you", reason) } }
        host.voice.onTheirs = { if !over { frame.talker = $0 ? name : nil } }
        host.onEnd = { reason in
            over = true; overlay.close(); withdraw(); self.closeWindowPicker(); self.hostTunnel?.stop(); self.hostTunnel = nil
            frame.close(); self.sharingFrame = nil; self.model.sharing = nil; self.screenHost = nil; self.rebuildMenu()
            if let reason = reason { self.tell("You’re no longer sharing", reason) }
        }
        model.notice = nil; screenHost = host; sharingFrame = frame; model.sharing = Sharing(name: name, what: what); rebuildMenu()
        frame.show("Waiting for \(name) to join: \(what)")
        if model.wantsMicrophone { setMicrophone(true) }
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

    // MARK: The microphone while sharing

    @objc func toggleMicrophone() { setMicrophone(!(model.sharing?.microphone ?? false)) }
    func setMicrophone(_ on: Bool) {
        guard model.sharing != nil, let host = screenHost else { return }
        if on { allowMicrophone { if $0, self.screenHost === host { self.showMicrophone(true) } } } else { showMicrophone(false) }
    }
    private func showMicrophone(_ on: Bool) {
        model.sharing?.microphone = on; sharingFrame?.microphone = on; screenHost?.voice.setMicrophone(on, removesNoise: removesNoise); rebuildMenu()
    }
    private var removesNoise: Bool { UserDefaults.standard.bool(forKey: "removeNoise") }
    // macOS asks once. Nothing listens until both are connected.
    func allowMicrophone(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            DispatchQueue.main.async {
                if !allowed { self.tell("Allow Team Relay to use your microphone", "Turn it on in System Settings. Your teammate can’t hear you until then.", link: microphoneSettings) }
                done(allowed)
            }
        }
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

    // Direct first: on the same network it is quicker and costs the relay
    // nothing. Otherwise ask the relay to carry the same encrypted stream.
    func joinScreen(_ notice: [String: Any], _ invite: ScreenInvite, name: String) {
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
            let id = notice["request_id"] as? String ?? ""
            self.decide(id, ["reply", id], input: ["answer": "Joined the screen share."])
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "\(name)’s screen"; window.subtitle = relayPort == nil ? "" : "Via relay"; window.isReleasedWhenClosed = false
            let content = NSView(frame: view.frame), hud = NSHostingView(rootView: WatchControls(model: controls))
            view.autoresizingMask = [.width, .height]; hud.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view); content.addSubview(hud); window.contentView = content
            NSLayoutConstraint.activate([hud.centerXAnchor.constraint(equalTo: content.centerXAnchor), hud.bottomAnchor.constraint(equalTo: content.bottomAnchor)])
            window.contentMinSize = NSSize(width: 520, height: 320)
            window.collectionBehavior = [.fullScreenPrimary]; window.delegate = self
            self.viewerWindow = window; self.watched = (name, relayPort != nil, false)
            window.center(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view); controls.wake()
            self.rebuildMenu()
            if self.model.wantsMicrophone { controls.onMicrophone(true) }
        }
        let show = { [weak viewer] (on: Bool) in
            guard let viewer = viewer, self.screenViewer === viewer, self.viewerWindow != nil else { return }
            controls.microphone = on; controls.wake(); viewer.voice.setMicrophone(on, removesNoise: self.removesNoise)
            self.watched?.microphone = on; self.syncModel()
            self.viewerWindow?.subtitle = [relayPort == nil ? "" : "Via relay", on ? "Your microphone is on" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        controls.onMicrophone = { on in if on { self.allowMicrophone { if $0 { show(true) } } } else { show(false) } }
        controls.onMute = { [weak viewer] in viewer?.voice.mute($0) }
        viewer.voice.onTheirs = { controls.speaking = $0; controls.wake() }
        viewer.voice.onReach = { controls.canTalk = true; controls.wake() }
        viewer.voice.onFailed = { reason in show(false); self.tell("\(name) can’t hear you", reason) }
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
    // Back in view: who is online may have changed meanwhile.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if windowSeen, Date().timeIntervalSince(peopleAsked) > 25 { refresh() }
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === mainWindow, model.pairing != nil { phone(["phone-cancel"]) } // No code stays open unseen.
        guard notification.object as? NSWindow === viewerWindow, let viewer = screenViewer else { return }
        screenViewer = nil; viewerWindow = nil; watched = nil; viewer.stop()
        viewerTunnel?.stop(); viewerTunnel = nil; rebuildMenu()
    }
    func windowDidMiniaturize(_ notification: Notification) { syncModel() }
    func windowDidDeminiaturize(_ notification: Notification) { syncModel() }
}

// macOS says when a file in the folder is written. This costs nothing in between.
final class FolderWatch {
    let path: String
    private(set) var gone = false // Moved or removed, so watch the new one.
    private let source: DispatchSourceFileSystemObject
    init?(_ path: String, changed: @escaping () -> Void) {
        let folder = open(path, O_EVTONLY)
        guard folder >= 0 else { return nil }
        self.path = path
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            if !self.source.data.isDisjoint(with: [.delete, .rename]) { self.gone = true }
            changed()
        }
        source.setCancelHandler { close(folder) }
        source.resume()
    }
    deinit { source.cancel() }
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
