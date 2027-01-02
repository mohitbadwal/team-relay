import CryptoKit
import Foundation

// Signs what the person clicks. While an agent works here, the receiver takes no
// decision, because that agent has the same user and could decide for itself. This
// key exists only in the memory of this app, so the receiver knows a click from
// the person, and they can allow another request at any time.
struct ClickKey {
    private let key = Curve25519.Signing.PrivateKey()
    // What the receiver only does for the person.
    static let actions: Set<String> = ["pending", "inspect", "approve", "reply", "deny", "activity-read", "activity-remove", "approval-grants", "revoke-approval-grant", "pause", "resume", "phones", "phone-pair", "phone-cancel", "phone-confirm", "phone-remove"]

    func sign(_ action: [String], answer: String) throws -> [String: Any] {
        let click: [String: Any] = ["id": UUID().uuidString, "at": Int(Date().timeIntervalSince1970), "action": action, "answer": answer]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: click), as: UTF8.self)
        return ["click": text, "signature": try key.signature(for: Data(text.utf8)).base64EncodedString(), "key": key.publicKey.rawRepresentation.base64EncodedString()]
    }
}
