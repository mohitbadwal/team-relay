import CoreImage.CIFilterBuiltins
import SwiftUI

// The person's own phones, which answer for this Mac when they are away from it.

struct Phone: Identifiable, Equatable {
    let id: String, key: String, name: String, connected: Bool, added: Date?
    init?(_ value: [String: Any]) {
        guard let id = value["id"] as? String, let name = value["name"] as? String else { return nil }
        self.id = id; self.name = name; key = value["key"] as? String ?? id; connected = value["connected"] as? Bool ?? false; added = (value["added_at"] as? String).flatMap(goDate)
    }
}

struct PhonePairing: Equatable {
    let url: String, name: String, code: String, problem: String
    init?(_ value: [String: Any]?) {
        guard let value = value, let url = value["url"] as? String else { return nil }
        self.url = url; name = value["name"] as? String ?? ""; code = value["code"] as? String ?? ""; problem = value["problem"] as? String ?? ""
    }
    var spaced: String { code.prefix(3) + " " + code.dropFirst(3) }
}

extension RelayApp {
    func loadPhones() {
        call(["phones"]) { result in
            guard case .success(let value) = result, let value = value as? [String: Any] else { self.model.set(\.phones, nil); self.model.set(\.pairing, nil); return }
            let phones = (value["phones"] as? [[String: Any]] ?? []).compactMap(Phone.init)
            self.model.set(\.phones, phones); self.notePhones(phones)
            self.model.set(\.pairing, PhonePairing(value["pairing"] as? [String: Any]))
        }
    }
    // A program on this Mac could add a phone behind the person's back. They hear of each one
    // that they did not confirm in this app.
    private func notePhones(_ phones: [Phone]) {
        let known = UserDefaults.standard.stringArray(forKey: "phones") ?? [], new = phones.filter { !known.contains($0.key) }
        if confirming || new.isEmpty { return }
        UserDefaults.standard.set(known + new.map(\.key), forKey: "phones")
        tell("A phone was added: \(new.map(\.name).joined(separator: ", "))", "It can see your teammates’ requests and answer for you. If you didn’t add it, remove it in Settings, Phone.")
    }
    func checkPhones() { if running, Date().timeIntervalSince(phonesAsked) > 60 { phonesAsked = Date(); loadPhones() } }
    func phone(_ action: [String], done: @escaping () -> Void = {}) {
        if action[0] == "phone-confirm" { confirming = true }
        call(action) { result in
            if action[0] == "phone-confirm" {
                self.confirming = false
                if case .success(let value) = result, let key = (value as? [String: Any])?["key"] as? String { UserDefaults.standard.set((UserDefaults.standard.stringArray(forKey: "phones") ?? []) + [key], forKey: "phones") }
            }
            if case .failure(let error) = result { self.showError(error.localizedDescription) }
            self.loadPhones(); done()
        }
    }
}

struct PhoneSettings: View {
    @ObservedObject var model: AppModel
    @State private var working = false
    @State private var removing: Phone?
    private func act(_ action: [String]) { working = true; model.app.phone(action) { working = false } }
    var body: some View {
        Group {
            if let phones = model.phones {
                if let pairing = model.pairing { if pairing.code.isEmpty { scan(pairing) } else { compare(pairing) } }
                else {
                    Section {
                        ForEach(phones) { phone in
                            LabeledContent { Button("Remove…") { removing = phone }.accessibilityLabel("Remove \(phone.name)") } label: {
                                Text(phone.name); Text(phone.connected ? "Connected now" : phone.added.map { "Added \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "Not connected now")
                            }
                        }
                        LabeledContent { Button(phones.isEmpty ? "Connect a phone" : "Connect another phone") { act(["phone-pair"]) } } label: {
                            Text(phones.isEmpty ? "Answer teammates from your phone" : "Another phone")
                            if phones.isEmpty { Text("See who asks, allow or decline, and reply when you’re away from this Mac. Your agent still works here, so this Mac must be awake.") }
                        }
                    } footer: { Text("What your phone and this Mac say to each other is encrypted. The server can’t read it.").foregroundStyle(.secondary) }
                }
            } else { Section { Text("You can connect a phone once you’re connected.").foregroundStyle(.secondary) } }
        }
        .disabled(working)
        .task { while !Task.isCancelled { if model.app.mainWindow?.isVisible == true { model.app.loadPhones() }; try? await Task.sleep(nanoseconds: 1_000_000_000) } }
        .onDisappear { if model.pairing != nil { model.app.phone(["phone-cancel"]) } } // No code stays open unseen.
        .confirmationDialog("Remove \(removing?.name ?? "this phone")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) { if let phone = removing { act(["phone-remove", phone.id]) } }
        } message: { Text("It can no longer see or answer requests. You can connect it again.") }
    }

    private func scan(_ pairing: PhonePairing) -> some View {
        Section {
            VStack(spacing: 14) {
                Text("Scan this with Team Relay on your phone").font(.title3.weight(.semibold))
                if let code = qrCode(pairing.url) {
                    Image(nsImage: code).interpolation(.none).resizable().frame(width: 220, height: 220).padding(14)
                        .background(.white, in: RoundedRectangle(cornerRadius: 14)).accessibilityLabel("Code for your phone’s camera")
                }
                if pairing.problem.isEmpty { Text("It works once, for 5 minutes.").foregroundStyle(.secondary) }
                else { Text(pairing.problem.contains("404") || pairing.problem.contains("not found") ? "Your server can’t connect phones yet. It needs the newest Team Relay." : "Can’t reach the server: \(pairing.problem)").foregroundStyle(.orange).multilineTextAlignment(.center) }
                Button("Cancel") { act(["phone-cancel"]) }.keyboardShortcut(.cancelAction)
            }.frame(maxWidth: .infinity).padding(.vertical, 12)
        }
    }

    private func compare(_ pairing: PhonePairing) -> some View {
        Section {
            VStack(spacing: 14) {
                Text("Does your phone show this number?").font(.title3.weight(.semibold))
                Text(verbatim: pairing.spaced).font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit()).accessibilityLabel(pairing.code.map(String.init).joined(separator: " "))
                Text("\(pairing.name) will see your teammates’ requests and can answer them for you.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack {
                    Button("No, cancel") { act(["phone-cancel"]) }.keyboardShortcut(.cancelAction)
                    Button("Yes, connect it") { act(["phone-confirm", pairing.code]) }.buttonStyle(.borderedProminent)
                }.controlSize(.large)
            }.frame(maxWidth: .infinity).padding(.vertical, 12)
        }
    }
}

func qrCode(_ text: String) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8); filter.correctionLevel = "M"
    guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
    return NSImage(cgImage: image, size: output.extent.size)
}
