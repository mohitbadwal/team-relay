import AppKit
import SwiftUI

// Each person has a pet. It carries their request to the teammate's screen, waits
// there and brings the answer back. It shows what is going on and opens it, and
// never decides anything.

struct Pet: Hashable {
    static let animals = ["cat", "fox", "bunny", "bear", "owl", "frog"], markings = ["none", "patch", "stripes", "spots", "socks"]
    static let clothes = ["scarf", "bow", "cap", "glasses", "flower", "bandana", "headphones"]
    let animal: String, marking: String, wears: String, color: Int, accent: Int

    // A teammate's look comes from their device, so only known words are drawn.
    init?(_ animal: String, _ marking: String, _ wears: String, _ color: Int, _ accent: Int) {
        guard Pet.animals.contains(animal), Pet.markings.contains(marking), Pet.clothes.contains(wears), 0..<360 ~= color, 0..<360 ~= accent else { return nil }
        self.animal = animal; self.marking = marking; self.wears = wears; self.color = color; self.accent = accent
    }
    init?(look: Any?) {
        guard let look = look as? [String: Any] else { return nil }
        self.init(look["animal"] as? String ?? "", look["marking"] as? String ?? "", look["wears"] as? String ?? "", look["color"] as? Int ?? -1, look["accent"] as? Int ?? -1)
    }
    init?(capabilities: Any?) {
        guard let parts = (capabilities as? [String])?.first(where: { $0.hasPrefix("pet:") })?.split(separator: ":").map(String.init), parts.count == 6 else { return nil }
        self.init(parts[1], parts[2], parts[3], Int(parts[4]) ?? -1, Int(parts[5]) ?? -1)
    }

    enum Holding: Hashable { case nothing, note, answer }
    private struct Drawing: Hashable { let pet: Pet, asleep: Bool, holding: Holding }
    private static var drawn: [Drawing: NSImage] = [:]
    func image(asleep: Bool = false, holding: Holding = .nothing) -> NSImage {
        let key = Drawing(pet: self, asleep: asleep, holding: holding)
        if let image = Pet.drawn[key] { return image }
        let image = NSImage(data: Data(svg(asleep: asleep, holding: holding).utf8)) ?? NSImage()
        Pet.drawn[key] = image; return image
    }

    private static func hex(_ hue: Int, _ saturation: Double, _ lightness: Double) -> String {
        func part(_ n: Double) -> Int {
            let k = (n + Double(hue) / 30).truncatingRemainder(dividingBy: 12)
            let most: Double = saturation * min(lightness, 1 - lightness), share: Double = max(-1, min(k - 3, 9 - k, 1))
            return Int((255 * (lightness - most * share)).rounded())
        }
        return String(format: "#%02x%02x%02x", part(0), part(8), part(4))
    }
    func svg(asleep: Bool, holding: Holding) -> String {
        let coat = Pet.hex(color, 0.52, 0.62), dark = Pet.hex(color, 0.45, 0.44), light = Pet.hex(color, 0.60, 0.91), cloth = Pet.hex(accent, 0.68, 0.48), ink = "#28242c"
        let frog = animal == "frog", eyeY = frog ? 21 : 46, eyeX = frog ? 18 : 17, left = 60 - eyeX, right = 60 + eyeX
        func ear(_ a: String, _ b: String, _ c: String) -> String { "<path d=\"M\(a) L\(b) L\(c)Z\" fill=\"\(coat)\" stroke=\"\(coat)\" stroke-width=\"5\" stroke-linejoin=\"round\"/>" }
        var ears = "", tail = "", mark = ""
        switch animal {
        case "cat":
            ears = ear("31 34", "33 10", "52 24") + ear("89 34", "87 10", "68 24") + "<path d=\"M36 27L37 17L45 24ZM84 27L83 17L75 24Z\" fill=\"\(light)\"/>"
            tail = "<path d=\"M82 98Q112 100 104 74\" fill=\"none\" stroke=\"\(dark)\" stroke-width=\"9\" stroke-linecap=\"round\"/>"
        case "fox":
            ears = ear("28 36", "25 4", "52 24") + ear("92 36", "95 4", "68 24") + "<path d=\"M27 14L25 4L35 11ZM93 14L95 4L85 11Z\" fill=\"\(ink)\"/>"
            tail = "<path d=\"M80 100Q122 104 110 66Q92 74 80 100\" fill=\"\(coat)\"/><path d=\"M110 66Q100 71 95 78Q106 80 113 82Q114 73 110 66\" fill=\"\(light)\"/>"
        case "bunny":
            ears = [(coat, 9, 25), (light, 4, 17)].map { "<g fill=\"\($0.0)\"><ellipse cx=\"45\" cy=\"8\" rx=\"\($0.1)\" ry=\"\($0.2)\" transform=\"rotate(-8 45 20)\"/><ellipse cx=\"75\" cy=\"8\" rx=\"\($0.1)\" ry=\"\($0.2)\" transform=\"rotate(10 75 20)\"/></g>" }.joined()
            tail = "<circle cx=\"88\" cy=\"100\" r=\"9\" fill=\"\(light)\"/>"
        case "bear": ears = [(coat, 12), (light, 6)].map { "<circle cx=\"33\" cy=\"22\" r=\"\($0.1)\" fill=\"\($0.0)\"/><circle cx=\"87\" cy=\"22\" r=\"\($0.1)\" fill=\"\($0.0)\"/>" }.joined()
        case "owl":
            ears = ear("30 32", "24 12", "50 20") + ear("90 32", "96 12", "70 20")
            tail = "<ellipse cx=\"33\" cy=\"92\" rx=\"8\" ry=\"17\" fill=\"\(dark)\" transform=\"rotate(14 33 92)\"/><ellipse cx=\"87\" cy=\"92\" rx=\"8\" ry=\"17\" fill=\"\(dark)\" transform=\"rotate(-14 87 92)\"/>"
        default: ears = "<circle cx=\"42\" cy=\"21\" r=\"13\" fill=\"\(coat)\"/><circle cx=\"78\" cy=\"21\" r=\"13\" fill=\"\(coat)\"/>"
        }
        switch marking {
        case "patch": mark = "<ellipse cx=\"\(right)\" cy=\"\(frog ? 58 : 46)\" rx=\"13\" ry=\"14\" fill=\"\(dark)\" opacity=\".75\"/>"
        case "stripes": mark = "<path d=\"M60 18V29M50 20L52 29M70 20L68 29\" stroke=\"\(dark)\" stroke-width=\"4.5\" stroke-linecap=\"round\"/>"
        case "spots": mark = "<g fill=\"\(dark)\" opacity=\".8\"><circle cx=\"60\" cy=\"24\" r=\"4\"/><circle cx=\"73\" cy=\"28\" r=\"3\"/><circle cx=\"32\" cy=\"58\" r=\"3.4\"/><circle cx=\"86\" cy=\"62\" r=\"3.4\"/></g>"
        default: break
        }
        func eye(_ x: Int) -> String {
            if asleep { return "<path d=\"M\(x - 6) \(eyeY)Q\(x) \(eyeY + 5) \(x + 6) \(eyeY)\" fill=\"none\" stroke=\"\(ink)\" stroke-width=\"3\" stroke-linecap=\"round\"/>" }
            return (animal == "owl" ? "<circle cx=\"\(x)\" cy=\"\(eyeY)\" r=\"12\" fill=\"#ffffff\"/>" : "") + "<ellipse cx=\"\(x)\" cy=\"\(eyeY)\" rx=\"5\" ry=\"6.2\" fill=\"\(ink)\"/><circle cx=\"\(Double(x) + 1.8)\" cy=\"\(Double(eyeY) - 2.2)\" r=\"1.8\" fill=\"#ffffff\"/>"
        }
        let mouth = animal == "owl" ? "<path d=\"M55 53H65L60 62Z\" fill=\"#e9a23b\"/>"
            : frog ? "<path d=\"M42 54Q60 68 78 54\" fill=\"none\" stroke=\"\(ink)\" stroke-width=\"2.8\" stroke-linecap=\"round\"/>"
            : "<ellipse cx=\"60\" cy=\"59\" rx=\"14\" ry=\"10\" fill=\"\(light)\"/><path d=\"M56 55H64L60 59Z\" fill=\"\(ink)\" stroke=\"\(ink)\" stroke-linejoin=\"round\"/><path d=\"M54 62Q57 65 60 61Q63 65 66 62\" fill=\"none\" stroke=\"\(ink)\" stroke-width=\"2\" stroke-linecap=\"round\"/>"
        let worn: String
        switch wears {
        case "scarf": worn = "<path d=\"M37 73Q60 86 83 73L82 82Q60 94 38 82Z\" fill=\"\(cloth)\"/><path d=\"M69 83L80 82L79 102L69 101Z\" fill=\"\(cloth)\"/>"
        case "bow": worn = "<path d=\"M60 80L45 72V89ZM60 80L75 72V89Z\" fill=\"\(cloth)\" stroke=\"\(cloth)\" stroke-width=\"3\" stroke-linejoin=\"round\"/><circle cx=\"60\" cy=\"80\" r=\"4.5\" fill=\"\(light)\"/>"
        case "cap": worn = "<path d=\"M36 23Q38 1 61 2Q83 3 84 23Z\" fill=\"\(cloth)\"/><path d=\"M60 19H99Q98 26 90 26H60Z\" fill=\"\(cloth)\"/>"
        case "glasses": worn = "<g fill=\"none\" stroke=\"\(cloth)\" stroke-width=\"3.6\"><circle cx=\"\(left)\" cy=\"\(eyeY)\" r=\"13.5\"/><circle cx=\"\(right)\" cy=\"\(eyeY)\" r=\"13.5\"/><path d=\"M\(left + 13) \(eyeY)H\(right - 13)\"/></g>"
        case "flower": worn = "<g transform=\"translate(83 25)\">" + [0, 72, 144, 216, 288].map { "<circle cx=\"0\" cy=\"-6.5\" r=\"5.2\" fill=\"\(cloth)\" transform=\"rotate(\($0))\"/>" }.joined() + "<circle r=\"4\" fill=\"#ffd65a\"/></g>"
        case "bandana": worn = "<path d=\"M38 74Q60 84 82 74L60 101Z\" fill=\"\(cloth)\"/><g fill=\"\(light)\"><circle cx=\"54\" cy=\"84\" r=\"2\"/><circle cx=\"65\" cy=\"83\" r=\"2\"/><circle cx=\"60\" cy=\"92\" r=\"2\"/></g>"
        default: worn = "<path d=\"M27 47Q25 9 60 9Q95 9 93 47\" fill=\"none\" stroke=\"\(cloth)\" stroke-width=\"6\"/><rect x=\"19\" y=\"38\" width=\"13\" height=\"23\" rx=\"6\" fill=\"\(cloth)\"/><rect x=\"88\" y=\"38\" width=\"13\" height=\"23\" rx=\"6\" fill=\"\(cloth)\"/>"
        }
        let paw = marking == "socks" ? light : coat
        let sheet = holding == .nothing ? "" : "<g transform=\"translate(60 97)\"><rect x=\"-17\" y=\"-11\" width=\"34\" height=\"23\" rx=\"3\" fill=\"#ffffff\" stroke=\"#c9c4bb\"/>"
            + (holding == .answer ? "<path d=\"M-7 0L-2 6L8 -5\" fill=\"none\" stroke=\"#2b9a57\" stroke-width=\"4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>" : "<path d=\"M-11 -4H11M-11 1H11M-11 6H3\" stroke=\"#8d8a86\" stroke-width=\"2\"/>")
            + "</g><circle cx=\"41\" cy=\"99\" r=\"6\" fill=\"\(paw)\"/><circle cx=\"79\" cy=\"99\" r=\"6\" fill=\"\(paw)\"/>"
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"132\" height=\"154\" viewBox=\"0 -20 120 140\">\(tail)<ellipse cx=\"60\" cy=\"93\" rx=\"27\" ry=\"23\" fill=\"\(coat)\"/><ellipse cx=\"60\" cy=\"98\" rx=\"16\" ry=\"15\" fill=\"\(light)\"/><ellipse cx=\"46\" cy=\"114\" rx=\"11\" ry=\"6\" fill=\"\(paw)\"/><ellipse cx=\"74\" cy=\"114\" rx=\"11\" ry=\"6\" fill=\"\(paw)\"/>\(ears)<ellipse cx=\"60\" cy=\"46\" rx=\"36\" ry=\"31\" fill=\"\(coat)\"/>\(mark)\(eye(left))\(eye(right))\(mouth)\(worn)\(sheet)</svg>"
    }
}
// This person's own, and what its look comes from.
struct OwnPet: Equatable {
    struct Bar: Hashable { let name: String, count: Int, won: Bool }
    struct Reason: Hashable { let trait: String, habit: String, proof: String, bars: [Bar] }
    let pet: Pet, off: Bool, fromHabits: Bool, why: [Reason]
    // What it is good at, by what it wears.
    var title: String { (["glasses": "Scout", "headphones": "Captain", "flower": "Artist", "cap": "Builder"][pet.wears] ?? "") + " " + pet.animal.capitalized }
    init?(_ value: Any?) {
        guard let value = value as? [String: Any], let pet = Pet(look: value["look"]) else { return nil }
        self.pet = pet; off = value["off"] as? Bool ?? false; fromHabits = value["from"] as? String == "habits"
        why = (value["why"] as? [[String: Any]] ?? []).map { reason in
            func text(_ key: String) -> String { reason[key] as? String ?? "" }
            return Reason(trait: text("trait"), habit: text("habit"), proof: text("proof"), bars: (reason["bars"] as? [[String: Any]] ?? []).map { Bar(name: $0["name"] as? String ?? "", count: $0["count"] as? Int ?? 0, won: $0["won"] as? Bool ?? false) })
        }
    }
}

// What one pet on the screen shows.
struct PetScene: Equatable {
    let pet: Pet
    var asleep = false, holding = Pet.Holding.nothing
    var request: String?      // Opened by a click.
    var title = "", detail = "" // Said once, when it arrives or when this changes.
    var quiet = false         // Such notifications are off, or a banner told it.
}

final class PetState: ObservableObject {
    @Published var scene: PetScene
    @Published var walking = false
    @Published var talking = false
    init(_ scene: PetScene) { self.scene = scene }
}
private struct PetView: View {
    @ObservedObject var state: PetState
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var hop = false
    var body: some View {
        VStack(spacing: 4) {
            Spacer(minLength: 0)
            if state.talking {
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.scene.title).fontWeight(.semibold).lineLimit(2)
                    if !state.scene.detail.isEmpty { Text(state.scene.detail).foregroundStyle(.secondary).lineLimit(1) }
                }
                .font(.callout).padding(.horizontal, 11).padding(.vertical, 8).frame(maxWidth: 220, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor))).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
            }
            Image(nsImage: state.scene.pet.image(asleep: state.scene.asleep, holding: state.scene.holding)).resizable().frame(width: 72, height: 84)
                .offset(y: state.walking && !still && hop ? -7 : 0)
                .animation(state.walking && !still ? .easeOut(duration: 0.18).repeatForever(autoreverses: true) : .default, value: hop).padding(.bottom, 8)
        }
        .frame(width: PetWindow.size.width, height: PetWindow.size.height).contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onChange(of: state.walking) { hop = $0 }.onAppear { hop = state.walking }
        .accessibilityElement(children: .ignore).accessibilityLabel(state.scene.title.isEmpty ? "Your pet" : "\(state.scene.title). \(state.scene.detail)")
        .accessibilityAddTraits(.isButton).accessibilityAction(.default, open)
    }
}

final class PetWindow {
    static let size = NSSize(width: 230, height: 180)
    let state: PetState, click: () -> Void
    private let panel: NSPanel
    private var leaving = false, quiet: DispatchWorkItem?

    init(_ scene: PetScene, open: @escaping (PetScene) -> Void) {
        let state = PetState(scene), click = { open(state.scene) }
        self.state = state; self.click = click
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: PetWindow.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.sharingType = .none // Newer versions of macOS may still show it in a call.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: PetView(state: state, open: click))
    }
    // On the desktop, windows cover it. It comes to the front only to say something.
    private func settle() { state.talking = false; panel.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopIconWindow)) + 1); panel.orderFrontRegardless() }
    private func talk() {
        quiet?.cancel()
        guard !leaving else { return }
        guard !state.scene.title.isEmpty, !state.scene.quiet else { settle(); return }
        state.talking = true; panel.level = .floating; panel.orderFrontRegardless()
        let quiet = DispatchWorkItem { [weak self] in self?.settle() }
        self.quiet = quiet; DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: quiet)
    }
    func show(_ scene: PetScene) { let news = (scene.title, scene.request) != (state.scene.title, state.scene.request) && !leaving; state.scene = scene; if news && !state.walking { talk() } else if scene.quiet && state.talking { settle() } }
    func appear(at point: NSPoint, from start: NSPoint?) {
        guard let start = start else { panel.setFrameOrigin(point); talk(); return }
        panel.setFrameOrigin(start); panel.level = .floating; panel.orderFrontRegardless()
        walk(to: point) { [weak self] in self?.talk() }
    }
    func move(to point: NSPoint) { if !state.walking && !leaving && panel.frame.origin != point { panel.setFrameOrigin(point) } }
    func leave(to point: NSPoint?, then done: @escaping () -> Void) {
        leaving = true; quiet?.cancel(); state.talking = false
        guard let point = point else { close(); done(); return }
        walk(to: point) { self.close(); done() }
    }
    var view: NSView? { panel.contentView }
    // It says something now or on arrival, where the person is. That includes full-screen apps.
    var tells: Bool { !leaving && !state.scene.quiet && !state.scene.title.isEmpty && (state.talking || state.walking) && panel.isOnActiveSpace }
    var frame: NSRect { panel.frame }
    var shown: Bool { panel.isVisible }
    func close() { quiet?.cancel(); panel.orderOut(nil) }
    private func walk(to point: NSPoint, then done: @escaping () -> Void) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { panel.setFrameOrigin(point); done(); return }
        state.walking = true
        NSAnimationContext.runAnimationGroup({ context in
            let far: Double = abs(Double(point.x - panel.frame.minX)); context.duration = min(3.5, max(1, far / 380)); context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(NSRect(origin: point, size: panel.frame.size), display: true) // Its origin alone does not animate.
        }, completionHandler: { [state] in state.walking = false; done() })
    }
}

// Which pets are on this screen follows from the requests, so there is nothing to
// keep in step.
final class PetScreen {
    static let own = "own", most = 3 // Visitors at once; the list has the rest.
    private(set) var windows: [String: PetWindow] = [:]
    private(set) var leaving: [PetWindow] = [] // Still walking off.
    private var started = false
    var ground: NSRect { NSScreen.screens.first?.visibleFrame ?? .zero }

    // Whether the person sees a pet bring this, so that nothing else has to tell them.
    func tells(_ request: String) -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] == nil && windows.values.contains { $0.state.scene.request == request && $0.tells }
    }

    static func scenes(_ model: AppModel, visible: Bool) -> [(id: String, scene: PetScene)] {
        guard visible, model.enrolled, model.loaded, let mine = model.pet, !mine.off else { return [] }
        var scenes: [(String, PetScene)] = []
        let sent = model.activity.filter(\.sent)
        if let back = sent.first(where: { $0.unread && $0.finished != nil }) {
            scenes.append((own, PetScene(pet: mine.pet, holding: back.status == "completed" ? .answer : .nothing, request: back.id, title: back.headline, detail: back.title, quiet: !model.app.wants("notifyAnswers") || model.bannered.contains(back.id))))
        } else if !model.running || !sent.contains(where: { $0.finished == nil }) { // Otherwise it is out with a request.
            scenes.append((own, PetScene(pet: mine.pet, asleep: !model.running || model.pause != nil)))
        }
        guard model.running else { return scenes }
        let asks = model.app.wants("notifyAsks") // Also of teammates who went offline while they wait.
        var guests: [(String, PetScene)] = []
        for item in model.incoming where !model.later(item) && model.pause == nil {
            guard let pet = model.looks[item.agent] else { continue }
            guests.append((item.id, PetScene(pet: pet, holding: .note, request: item.id, title: item.isScreen ? "\(item.name) wants to show you a screen" : item.title, detail: "From \(item.name)" + (item.queued ? ", starts when your agent has room" : ""), quiet: !asks || model.bannered.contains(item.id))))
        }
        for item in model.activity where !item.sent && item.finished == nil {
            guard let pet = model.looks[item.requester] else { continue }
            let waits = item.status == "accepted" // Allowed, but there is no room yet.
            guests.append((item.id, PetScene(pet: pet, holding: waits ? .note : .nothing, request: item.id, title: waits ? "\(item.requester)’s request starts by itself soon" : "Your agent is working for \(item.requester)", detail: item.title, quiet: !asks)))
        }
        return scenes + guests.prefix(most)
    }
    func update(_ model: AppModel, visible: Bool, open: @escaping (PetScene) -> Void) {
        let scenes = PetScreen.scenes(model, visible: visible), ground = self.ground, size = PetWindow.size
        let home = NSPoint(x: ground.maxX - size.width - 8, y: ground.minY)
        let right = NSPoint(x: ground.maxX + 4, y: home.y), left = NSPoint(x: ground.minX - size.width - 4, y: home.y)
        for (id, window) in windows where !scenes.contains(where: { $0.id == id }) {
            windows[id] = nil; leaving.append(window)
            window.leave(to: !visible || model.pet?.off != false ? nil : id == PetScreen.own ? right : left) { [weak self] in self?.leaving.removeAll { $0 === window } }
        }
        if !visible { leaving.forEach { $0.close() }; leaving = [] }
        for (place, entry) in scenes.filter({ $0.id != PetScreen.own }).enumerated() { put(entry, NSPoint(x: home.x - CGFloat(place + 1) * (size.width - 60), y: home.y), from: left, open) }
        // Its first look after the app starts is no news.
        if let mine = scenes.first(where: { $0.id == PetScreen.own }) { put(mine, home, from: started ? right : nil, open) }
        started = started || model.loaded && model.pet != nil
        if !visible { started = false }
    }
    private func put(_ entry: (id: String, scene: PetScene), _ point: NSPoint, from start: NSPoint?, _ open: @escaping (PetScene) -> Void) {
        if let window = windows[entry.id] {
            if window.state.scene != entry.scene { window.show(entry.scene) }
            window.move(to: point)
        } else {
            let window = PetWindow(entry.scene, open: open); windows[entry.id] = window; window.appear(at: point, from: start)
        }
    }
}

extension RelayApp {
    // Never while this screen is shared: a request is between two people.
    func showPets() {
        // Teammates are otherwise listed only while the window is open.
        func known(_ key: String) -> Bool { model.looks[key] != nil || model.people.contains { $0.id == key || $0.name == key } }
        let unknown = model.incoming.contains { !known($0.agent) } || model.activity.contains { !$0.sent && $0.finished == nil && !known($0.requester) }
        if model.pet?.off == false, unknown, Date().timeIntervalSince(peopleAsked) > 60 { loadPeople() }
        pets.update(model, visible: enrolled && screenHost == nil) { scene in
            if let request = scene.request { self.model.place = .request(request) } else { self.model.settingsTab = .pet; self.model.place = .settings } // Its card.
            self.showMain()
        }
    }
    func loadPet(_ change: String? = nil, failed: @escaping (String) -> Void = { _ in }) {
        call(["pet"] + (change.map { [$0] } ?? [])) { result in
            switch result {
            case .success(let value): self.model.set(\.pet, OwnPet(value)); self.showPets()
            case .failure(let error): failed(error.localizedDescription)
            }
        }
    }
}

// Why it looks the way it does. Only its owner sees this.
struct PetCard: View {
    let mine: OwnPet
    @Environment(\.colorScheme) private var scheme
    private var coat: Color { Color(hue: Double(mine.pet.color) / 360, saturation: 0.55, brightness: 0.82) }
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 2) {
                Image(nsImage: mine.pet.image()).resizable().frame(width: 120, height: 140).accessibilityLabel("Your pet, a \(mine.pet.animal)")
                Text(mine.fromHabits ? mine.title : mine.pet.animal.capitalized).font(.title2.weight(.semibold)).padding(.top, 6)
                Text(mine.fromHabits ? "Made from your last 30 days" : "A random one. Nobody else in your team has the same.").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 16).background(coat.opacity(scheme == .dark ? 0.22 : 0.18))
            if mine.fromHabits { ForEach(mine.why, id: \.self) { why in Divider(); row(why) } }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(coat.opacity(0.6), lineWidth: 1.5))
    }
    private func row(_ why: OwnPet.Reason) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(why.trait).fontWeight(.semibold).frame(width: 92, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(why.habit)
                Text(why.proof).font(.callout).foregroundStyle(.secondary)
                if !why.bars.isEmpty {
                    let most = max(1, why.bars.map(\.count).max() ?? 1), percent = why.trait == mine.why.first?.trait
                    VStack(spacing: 4) {
                        ForEach(why.bars, id: \.self) { bar in
                            HStack(spacing: 8) {
                                Text(bar.name).foregroundColor(bar.won ? .primary : .secondary).frame(width: 112, alignment: .leading)
                                GeometryReader { space in Capsule().fill(bar.won ? coat : Color.secondary.opacity(0.35)).frame(width: max(4, space.size.width * CGFloat(bar.count) / CGFloat(most))) }.frame(height: 6)
                                Text(percent ? "\(bar.count)%" : bar.count.formatted()).monospacedDigit().foregroundColor(bar.won ? .primary : .secondary).frame(width: 48, alignment: .trailing)
                            }.accessibilityElement(children: .combine)
                        }
                    }.font(.callout).padding(.top, 5)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }
}

struct PetSettings: View {
    @ObservedObject var model: AppModel
    @State private var working = false
    @State private var problem = ""
    private func change(_ to: String) { working = true; problem = ""; model.app.loadPet(to) { problem = $0; working = false } }
    var body: some View {
        Section {
            if let mine = model.pet {
                Toggle(isOn: Binding(get: { !mine.off }, set: { change($0 ? "on" : "off") })) { Text("Show pets"); Text("Yours carries your requests to teammates and brings the answers back. Off, you see none and teammates don’t see yours.") }
                if !mine.off {
                    PetCard(mine: mine)
                    Picker("Its look comes from", selection: Binding(get: { mine.fromHabits }, set: { change($0 ? "habits" : "random") })) {
                        Text("Chance").tag(false); Text("How I use my agent").tag(true)
                    }
                    Text("How you use your agent is counted on this Mac, from the times and tool names in your saved chats of the last 30 days. Teammates see only the look, but it can hint at when you work.").foregroundStyle(.secondary)
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
                }
            } else { Text("Your pet arrives once you’re connected.").foregroundStyle(.secondary) }
        }
        .disabled(working).onChange(of: model.pet) { _ in working = false }
    }
}
