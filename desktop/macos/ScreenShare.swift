import AppKit
import AVFoundation
import Network
import ScreenCaptureKit
import VideoToolbox

// Live view of one display or window between two Macs. The relay delivers the
// invitation. Video, voice and pointer positions go directly between Macs on the same
// network, or else through the relay, inside the same TLS connection between
// the Macs, authenticated by the one-use key in that invitation. The
// viewer can point but has no message that could click, type or read files.

struct ScreenInvite: Equatable {
    static let prefix = "team-relay-screen:v2:" // Same as protocol.ScreenInvitePrefix.
    let service: String
    let key: Data

    init() throws {
        func random(_ count: Int) throws -> Data {
            var bytes = [UInt8](repeating: 0, count: count)
            guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw screenError("Could not create a private key.") }
            return Data(bytes)
        }
        service = hex(try random(8)); key = try random(32)
    }

    // The invitation is a teammate's text. Accept only the exact shape; it has
    // no address, so it cannot point this Mac at a host of the sender's choice.
    init?(_ text: String) {
        guard text.hasPrefix(Self.prefix) else { return nil }
        let line = text.prefix { !$0.isNewline }.dropFirst(Self.prefix.count)
        let parts = line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, unhex(parts[0])?.count == 8, let key = unhex(parts[1]), key.count == 32 else { return nil }
        service = parts[0]; self.key = key
    }

    var text: String { Self.prefix + service + ":" + hex(key) }

    var parameters: NWParameters {
        let tls = NWProtocolTLS.Options(), options = tls.securityProtocolOptions
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(service.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        // ECDHE: a recorded stream stays unreadable even to someone who has the key.
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true; tcp.connectionTimeout = 10
        tcp.enableKeepalive = true; tcp.keepaliveIdle = 5; tcp.keepaliveInterval = 2; tcp.keepaliveCount = 3
        return NWParameters(tls: tls, tcp: tcp)
    }
}

let screenServiceType = "_teamrelay-scr._tcp" // Also listed in Info.plist.

func screenError(_ text: String) -> NSError { NSError(domain: "TeamRelay.Screen", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
private func unhex(_ text: String) -> Data? {
    let digits = Array(text.utf8)
    guard digits.count % 2 == 0, digits.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
    let value = { (c: UInt8) -> UInt8 in c < 58 ? c - 48 : c - 87 }
    return Data(stride(from: 0, to: digits.count, by: 2).map { value(digits[$0]) << 4 | value(digits[$0 + 1]) })
}

struct PointerUpdate: Equatable {
    var x: UInt16, y: UInt16 // 0...65535 across the shared picture, from its top left.
    var visible: Bool, pressed: Bool
    var data: Data { Data([UInt8(x >> 8), UInt8(x & 255), UInt8(y >> 8), UInt8(y & 255), (visible ? 1 : 0) | (pressed ? 2 : 0)]) }
    init(x: UInt16, y: UInt16, visible: Bool, pressed: Bool) { self.x = x; self.y = y; self.visible = visible; self.pressed = pressed }
    init?(_ data: Data) {
        let b = [UInt8](data)
        guard b.count == 5, b[4] < 4 else { return nil }
        self.init(x: UInt16(b[0]) << 8 | UInt16(b[1]), y: UInt16(b[2]) << 8 | UInt16(b[3]), visible: b[4] & 1 != 0, pressed: b[4] & 2 != 0)
    }
}

// Where the sharing person points, carried in front of a picture as an H.264
// note (SEI). Decoders skip notes, so a viewer that predates this still works.
enum PointerNote {
    private static let start = Data([6, 5, 24]) + Data("team-relay-point".utf8)
    static func add(_ pointer: PointerUpdate, to picture: Data) -> Data {
        let note = start + Data(hex(pointer.data.prefix(4)).utf8) + Data([0x80])
        return bigEndian(note.count) + note + picture
    }
    static func take(from body: Data) -> (picture: Data, pointer: PointerUpdate?) {
        let count = start.count + 9
        guard body.count > count + 4, body.prefix(4) == bigEndian(count), body.dropFirst(4).starts(with: start),
              let spot = unhex(String(decoding: body.dropFirst(4 + start.count).prefix(8), as: UTF8.self)) else { return (body, nil) }
        return (Data(body.dropFirst(count + 4)), PointerUpdate(spot + Data([1])))
    }
}

// One type byte, a four-byte length, then the body.
final class ScreenLink {
    enum Kind: UInt8 { case format = 1, frame, pointer, needKeyframe, received, voice }
    // Sent with needKeyframe by a viewer that can play a voice. An older sharing
    // Mac ignores it, and an older viewer, which would hang up on a voice, never
    // sends it.
    static let hears = Data([1])
    let connection: NWConnection
    let limit: Int
    init(_ connection: NWConnection, limit: Int) { self.connection = connection; self.limit = limit }

    func send(_ kind: Kind, _ body: Data = Data(), done: @escaping () -> Void = {}) {
        var packet = Data([kind.rawValue]); packet.append(bigEndian(body.count)); packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { _ in done() })
    }

    // Any malformed message ends the session; there is nothing to resync to.
    func receive(_ handler: @escaping (Kind, Data) -> Bool) {
        connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] header, _, _, _ in
            guard let self = self else { return }
            guard let header = header.map({ [UInt8]($0) }), header.count == 5, let kind = Kind(rawValue: header[0]) else { self.connection.cancel(); return }
            let length = header[1...].reduce(0) { $0 << 8 | Int($1) }
            guard length <= self.limit else { self.connection.cancel(); return }
            let deliver = { (body: Data) in
                if handler(kind, body) { self.receive(handler) } else { self.connection.cancel() }
            }
            if length == 0 { deliver(Data()); return }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                guard let body = body, body.count == length else { self.connection.cancel(); return }
                deliver(body)
            }
        }
    }
}

private func bigEndian(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }

// Sends as much detail as the connection carries without building up delay:
// back off quickly when pictures arrive late, then climb again slowly.
struct BitratePace {
    private(set) var bitrate: Int
    let picturesInTransit: Int // More over the relay, where each takes longer to arrive.
    private let highest: Int
    private var quickest = Double.infinity, slowest = 0.0, checkedAt = 0.0

    init(throughRelay: Bool) { highest = throughRelay ? 8_000_000 : 30_000_000; bitrate = throughRelay ? 3_000_000 : highest; picturesInTransit = throughRelay ? 8 : 4 }

    // Returns true when the bitrate changed.
    mutating func delivered(after delay: Double, at now: Double) -> Bool {
        quickest = min(quickest, delay); slowest = max(slowest, delay)
        guard now - checkedAt >= 1 else { return false }
        let next = slowest > quickest + 0.2 ? max(400_000, bitrate * 6 / 10) : min(highest, bitrate * 12 / 10)
        checkedAt = now; slowest = 0
        defer { bitrate = next }
        return next != bitrate
    }
}

// Where a shared window is now. It can move, and after a resize the picture may
// briefly have an empty margin, so a pointer is placed through both rectangles.
struct WindowPlacement: Equatable {
    var picture: CGSize  // Whole video picture, in points.
    var content: CGRect  // The window inside that picture, from its top left.
    var onScreen: CGRect // The window on the desktop, from the primary display's top left.

    init(picture: CGSize, content: CGRect, onScreen: CGRect) { self.picture = picture; self.content = content; self.onScreen = onScreen }
    init?(_ sample: CMSampleBuffer, pixels: CGSize) {
        guard #available(macOS 13.1, *), let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let scale = info[.scaleFactor] as? CGFloat, scale > 0,
              let content = Self.rect(info[.contentRect]), let onScreen = Self.rect(info[.screenRect]),
              content.width > 0, content.height > 0 else { return nil }
        self.init(picture: CGSize(width: pixels.width / scale, height: pixels.height / scale), content: content, onScreen: onScreen)
    }
    private static func rect(_ value: Any?) -> CGRect? {
        guard let value = value, CFGetTypeID(value as CFTypeRef) == CFDictionaryGetTypeID() else { return nil }
        return CGRect(dictionaryRepresentation: value as! CFDictionary)
    }
    // The other way round: a desktop point (from the top left) as a spot in the picture.
    func spot(_ point: CGPoint) -> PointerUpdate? {
        guard onScreen.contains(point), picture.width > 0, picture.height > 0 else { return nil }
        let x = (content.minX + (point.x - onScreen.minX) / onScreen.width * content.width) / picture.width
        let y = (content.minY + (point.y - onScreen.minY) / onScreen.height * content.height) / picture.height
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return PointerUpdate(x: UInt16(x * 65535), y: UInt16(y * 65535), visible: true, pressed: false)
    }
    func location(_ update: PointerUpdate, primaryHeight: CGFloat) -> NSPoint? {
        let x = (CGFloat(update.x) / 65535 * picture.width - content.minX) / content.width
        let y = (CGFloat(update.y) / 65535 * picture.height - content.minY) / content.height
        guard update.visible, (0...1).contains(x), (0...1).contains(y) else { return nil }
        return NSPoint(x: onScreen.minX + x * onScreen.width, y: primaryHeight - onScreen.minY - y * onScreen.height)
    }
}

// Sharing side. All mutable state belongs to `queue`; callbacks arrive on main.
final class ScreenHost: NSObject, SCStreamOutput, SCStreamDelegate {
    let invite: ScreenInvite
    var onReady: (UInt16) -> Void = { _ in } // Local port, for the relay helper.
    var onJoined: (_ throughRelay: Bool) -> Void = { _ in }
    // The placement is nil for a display, and for a window that is not on screen.
    var onPointer: (PointerUpdate, WindowPlacement?) -> Void = { _, _ in }
    var onMoved: (WindowPlacement?) -> Void = { _ in }
    var onVoiceFailed: (String) -> Void = { _ in } // The microphone is off then.
    var onEnd: (String?) -> Void = { _ in }

    private let queue = DispatchQueue(label: "io.teamrelay.screen.host", qos: .userInteractive)
    private var listener: NWListener?
    private var handshakes: [NWConnection] = []
    private var link: ScreenLink?
    private var stream: SCStream?
    private var config = SCStreamConfiguration()
    private var sharesWindow = false
    private var display: CGDirectDisplayID?
    private var placement: WindowPlacement?
    private var pointer: PointerUpdate?
    private var resize: DispatchWorkItem?
    private var encoder: VTCompressionSession?
    private var encoderSize = CGSize.zero
    private var pace = BitratePace(throughRelay: false)
    private var sentAt: [Double] = [] // Pictures the viewer has not confirmed yet.
    private var latest: CVPixelBuffer?
    private var refine: DispatchWorkItem?
    private var refinements = 0
    private var inFlight = 0
    private var waiting: CVPixelBuffer?
    private var forceKeyframe = true
    private var ended = false
    private var microphone: Microphone?
    private var wantsVoice = false, viewerHears = false, removesNoise = false

    init(invite: ScreenInvite) { self.invite = invite }

    func start() {
        queue.async { [weak self] in
            guard let self = self else { return }
            do {
                let listener = try NWListener(using: self.invite.parameters)
                self.listener = listener
                listener.service = NWListener.Service(name: self.invite.service, type: screenServiceType)
                listener.stateUpdateHandler = { [weak self] state in
                    if case .failed(let error) = state { self?.finish("Could not start sharing: \(error.localizedDescription)") }
                }
                listener.serviceRegistrationUpdateHandler = { [weak self] change in
                    guard let self = self, case .add = change else { return }
                    let ready = self.onReady, port = self.listener?.port?.rawValue ?? 0; self.onReady = { _ in }
                    DispatchQueue.main.async { ready(port) }
                }
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                listener.start(queue: self.queue)
            } catch { self.finish("Could not start sharing: \(error.localizedDescription)") }
        }
    }

    func stop() { queue.async { self.finish(nil) } }

    // Only a peer that proves the key becomes ready. The first one is the only
    // viewer, and nothing is captured before then.
    private func accept(_ connection: NWConnection) {
        guard link == nil, !ended, handshakes.count < 8 else { connection.cancel(); return }
        handshakes.append(connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self = self, let connection = connection else { return }
            switch state {
            case .ready where self.link == nil && !self.ended:
                self.link = ScreenLink(connection, limit: 16)
                self.listener?.cancel(); self.listener = nil
                self.handshakes.filter { $0 !== connection }.forEach { $0.cancel() }
                self.handshakes = []
                self.link?.receive { [weak self] kind, body in self?.received(kind, body) ?? false }
                let throughRelay = Self.isLoopback(connection.endpoint)
                self.pace = BitratePace(throughRelay: throughRelay)
                self.checkViewerHears()
                DispatchQueue.main.async { self.onJoined(throughRelay) }
            case .ready: if self.link?.connection !== connection { connection.cancel() }
            case .failed, .cancelled, .waiting:
                self.handshakes.removeAll { $0 === connection }
                if self.link?.connection === connection { self.finish("The viewer left.") } else { connection.cancel() }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let self = self, let connection = connection, self.link?.connection !== connection else { return }
            connection.cancel()
        }
    }

    private func received(_ kind: ScreenLink.Kind, _ body: Data) -> Bool {
        switch kind {
        case .pointer:
            guard let update = PointerUpdate(body) else { return false }
            pointer = update; reportPointer()
        case .needKeyframe:
            forceKeyframe = true
            if body == ScreenLink.hears { viewerHears = true; updateVoice() }
        case .received: delivered()
        default: return false
        }
        return true
    }

    // The microphone listens only while it is wanted and someone can hear it.
    func setMicrophone(_ on: Bool, removesNoise: Bool = false) { queue.async { self.wantsVoice = on; self.removesNoise = removesNoise; self.updateVoice(); self.checkViewerHears() } }
    // A viewer says so right after joining. An older one never does.
    private func checkViewerHears() {
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.link != nil, self.wantsVoice, !self.viewerHears, !self.ended else { return }
            self.wantsVoice = false
            DispatchQueue.main.async { self.onVoiceFailed("Their Team Relay needs an update first.") }
        }
    }
    private func updateVoice() {
        let listens = wantsVoice && viewerHears && !ended
        guard listens != (microphone != nil) else { return }
        guard listens else { microphone?.stop(); microphone = nil; link?.send(.voice); return } // Empty: nothing more to play.
        microphone = Microphone(removesNoise: removesNoise, onPackets: { [weak self] in self?.send(voice: $0) }, onFailure: { [weak self] reason in
            self?.queue.async {
                guard let self = self, self.microphone != nil else { return }
                self.wantsVoice = false; self.updateVoice()
                DispatchQueue.main.async { self.onVoiceFailed(reason) }
            }
        })
    }
    func send(voice packets: [Data]) { queue.async { if self.wantsVoice { self.submit(voice: packets) } } }
    func submitForTest(voice packets: [Data]) { queue.async { self.submit(voice: packets) } }
    private func submit(voice packets: [Data]) { if viewerHears && !ended { link?.send(.voice, Voice.pack(packets)) } }

    private func reportPointer() {
        guard let pointer = pointer else { return }
        let placement = self.placement
        DispatchQueue.main.async { self.onPointer(pointer, placement) }
    }

    // Team Relay's own windows stay out of the picture: they can hold another
    // teammate's request, and the viewer already sees their own pointer.
    func capture(displayID: CGDirectDisplayID) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            self.queue.async {
                guard !self.ended else { return }
                guard let content = content, let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    self.finish("Could not capture the screen. \(error?.localizedDescription ?? "The display is no longer connected.")"); return
                }
                self.display = displayID
                let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                let mode = CGDisplayCopyDisplayMode(displayID)
                self.begin(SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), width: mode?.pixelWidth ?? display.width, height: mode?.pixelHeight ?? display.height)
            }
        }
    }

    // One window. Whatever covers it on the desktop is not in the picture.
    @available(macOS 14.0, *)
    func capture(window filter: SCContentFilter) {
        queue.async {
            guard !self.ended else { return }
            self.sharesWindow = true; self.config.ignoreShadowsSingleWindow = true
            let scale = CGFloat(filter.pointPixelScale)
            self.begin(filter, width: Int(filter.contentRect.width * scale), height: Int(filter.contentRect.height * scale))
        }
    }

    private func begin(_ filter: SCContentFilter, width: Int, height: Int) {
        let size = Self.videoSize(width: width, height: height)
        config.width = size.width; config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 6; config.showsCursor = true
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do { try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue) } catch { finish(error.localizedDescription); return }
        self.stream = stream
        stream.startCapture { error in if let error = error { self.queue.async { self.finish("Could not capture the screen. \(error.localizedDescription)") } } }
    }

    // Follow the window, and match the picture to it once a resize settles.
    private func track(_ sample: CMSampleBuffer, _ image: CVPixelBuffer?) {
        let now = image.flatMap { WindowPlacement(sample, pixels: CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0))) }
        // An idle frame says nothing new; a hidden window has no status we can place.
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        if now == nil, info?[.status] as? Int == SCFrameStatus.idle.rawValue { return }
        guard now != placement else { return }
        let resized = now != nil && now?.onScreen.size != placement?.onScreen.size
        placement = now; reportPointer()
        DispatchQueue.main.async { self.onMoved(now) }
        guard resized, let now = now, let image = image else { return }
        let scale = CGFloat(CVPixelBufferGetWidth(image)) / now.picture.width
        let size = Self.videoSize(width: Int(now.onScreen.width * scale), height: Int(now.onScreen.height * scale))
        resize?.cancel()
        guard size != (config.width, config.height) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.ended else { return }
            self.config.width = size.width; self.config.height = size.height
            self.stream?.updateConfiguration(self.config) { _ in }
        }
        resize = work; queue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // H.264 hardware stops at 4096 pixels a side; both sides must be even.
    static func videoSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let scale = min(1, 3840 / Double(max(width, height, 1)))
        return (max(2, Int(Double(width) * scale) & ~1), max(2, Int(Double(height) * scale) & ~1))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !ended else { return }
        let image = CMSampleBufferGetImageBuffer(sample)
        if sharesWindow { track(sample, image) }
        guard let image = image else { return }
        refinements = 0; submit(image)
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { queue.async { self.finish("Screen sharing stopped. \(error.localizedDescription)") } }

    func submitForTest(_ image: CVPixelBuffer) { queue.async { self.refinements = 0; self.submit(image) } }

    // Drop raw pictures, never encoded ones, when the network falls behind. The
    // newest is kept so a screen that stops changing still ends up current.
    private func submit(_ image: CVPixelBuffer) {
        guard !ended, link != nil else { return }
        latest = image
        if inFlight >= pace.picturesInTransit { waiting = image; return }
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        if encoder == nil || size != encoderSize {
            // Pictures already in the old encoder go out first, in order.
            if let old = encoder { VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(old) }
            encoder = Self.makeEncoder(width: Int(size.width), height: Int(size.height))
            encoderSize = size; forceKeyframe = true; applyBitrate()
            guard encoder != nil else { finish("This Mac could not start its video encoder."); return }
        }
        inFlight += 1
        let options = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        forceKeyframe = false
        let status = VTCompressionSessionEncodeFrame(encoder!, imageBuffer: image, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sample in
            self?.queue.async { self?.encoded(status == noErr ? sample : nil) }
        }
        if status != noErr { finish("This Mac's video encoder stopped.") }
    }

    private func encoded(_ sample: CMSampleBuffer?) {
        guard !ended, let link = link else { return }
        guard let sample = sample, let block = CMSampleBufferGetDataBuffer(sample) else { settle(); return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample), let body = Self.parameterSets(format) { link.send(.format, body) }
        var body = Data(count: CMBlockBufferGetDataLength(block))
        let status = body.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        guard status == noErr else { finish("This Mac's video encoder stopped."); return }
        sentAt.append(ProcessInfo.processInfo.systemUptime)
        link.send(.frame, ownPointer().map { PointerNote.add($0, to: body) } ?? body)
    }

    private func ownPointer() -> PointerUpdate? {
        guard let point = CGEvent(source: nil)?.location else { return nil }
        if sharesWindow { return placement?.spot(point) }
        guard let display = display else { return nil }
        let frame = CGDisplayBounds(display)
        return WindowPlacement(picture: frame.size, content: CGRect(origin: .zero, size: frame.size), onScreen: frame).spot(point)
    }

    // Buffers along the way hide congestion from the sender, so pacing follows
    // what the viewer has actually received.
    private func delivered() {
        guard !sentAt.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if pace.delivered(after: now - sentAt.removeFirst(), at: now) { applyBitrate() }
        settle()
    }

    private func settle() {
        inFlight -= 1
        if let next = waiting { waiting = nil; submit(next); return }
        // A screen that stops changing sends nothing more, which would leave the
        // last picture as rough as the connection made it. Send it again, sharper.
        guard inFlight == 0, refinements < 4, let image = latest else { return }
        refine?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.inFlight == 0 else { return }
            self.refinements += 1; self.submit(image)
        }
        refine = work; queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func applyBitrate() {
        guard let encoder = encoder else { return }
        let ceiling = max(4_000_000, Int(encoderSize.width * encoderSize.height) * 4)
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: min(pace.bitrate, ceiling) as CFNumber)
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || (address.asIPv4?.isLoopback ?? false)
        default: return false
        }
    }

    private static func makeEncoder(width: Int, height: Int) -> VTCompressionSession? {
        var session: VTCompressionSession?
        for spec in [[kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary, nil] where session == nil {
            VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        guard let session = session else { return nil }
        let settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60, kVTCompressionPropertyKey_MaxKeyFrameInterval: 1200
        ]
        for (key, value) in settings { VTSessionSetProperty(session, key: key, value: value as CFTypeRef) }
        return session
    }

    private static func parameterSets(_ format: CMFormatDescription) -> Data? {
        var body = Data()
        for index in 0..<2 {
            var bytes: UnsafePointer<UInt8>?, size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let bytes = bytes else { return nil }
            body.append(bigEndian(size)); body.append(bytes, count: size)
        }
        return body
    }

    private func finish(_ reason: String?) {
        guard !ended else { return }
        ended = true
        microphone?.stop(); microphone = nil
        listener?.cancel(); listener = nil
        handshakes.forEach { $0.cancel() }; handshakes = []
        link?.connection.cancel(); link = nil
        stream?.stopCapture { _ in }; stream = nil
        if let encoder = encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil; waiting = nil; latest = nil; refine?.cancel()
        DispatchQueue.main.async { self.onEnd(reason); self.onReady = { _ in }; self.onJoined = { _ in }; self.onEnd = { _ in } }
    }
}

// Watching side. Network state belongs to `queue`; callbacks arrive on main.
final class ScreenViewer {
    var onJoined: () -> Void = {}
    var onSample: (CMSampleBuffer) -> Void = { _ in }
    var onTheirPointer: (PointerUpdate) -> Void = { _ in }
    var onVoice: (_ speaking: Bool) -> Void = { _ in } // Their microphone went on or off.
    var onEnd: (_ joined: Bool) -> Void = { _ in }

    private let queue = DispatchQueue(label: "io.teamrelay.screen.viewer", qos: .userInteractive)
    private let link: ScreenLink
    private var format: CMVideoFormatDescription?
    private var joined = false, ended = false
    private var speaking = false, muted = false
    private(set) lazy var voice = VoicePlayer(on: queue, volume: volume)

    private let patience: Double, volume: Float, hears: Bool

    // Directly on this network, or through the relay helper's local port.
    init(invite: ScreenInvite, relayPort: UInt16? = nil, volume: Float = 1, hears: Bool = true) {
        self.volume = volume; self.hears = hears
        let direct = NWEndpoint.service(name: invite.service, type: screenServiceType, domain: "local.", interface: nil)
        let endpoint = relayPort.flatMap { NWEndpoint.Port(rawValue: $0) }.map { NWEndpoint.hostPort(host: "127.0.0.1", port: $0) } ?? direct
        patience = relayPort == nil ? 4 : 15
        link = ScreenLink(NWConnection(to: endpoint, using: invite.parameters), limit: 32 << 20)
    }

    func start() {
        link.connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.joined = true
                self.link.receive { [weak self] kind, body in self?.received(kind, body) ?? false }
                if self.hears { self.link.send(.needKeyframe, ScreenLink.hears) }
                DispatchQueue.main.async { self.onJoined() }
            case .failed, .cancelled: self.finish()
            default: break
            }
        }
        link.connection.start(queue: queue)
        // Covers a service that is never found, which otherwise waits forever.
        queue.asyncAfter(deadline: .now() + patience) { [weak self] in if let self = self, !self.joined { self.finish() } }
    }

    func stop() { queue.async { self.finish() } }
    func send(_ pointer: PointerUpdate) { queue.async { if self.joined && !self.ended { self.link.send(.pointer, pointer.data) } } }
    func mute(_ on: Bool) { queue.async { self.muted = on; if on { self.voice.stop() } } }
    func requestKeyframe() { queue.async { if self.joined && !self.ended { self.link.send(.needKeyframe) } } }

    private func received(_ kind: ScreenLink.Kind, _ body: Data) -> Bool {
        switch kind {
        case .format:
            format = Self.format(body)
            return format != nil
        case .frame:
            let (picture, pointer) = PointerNote.take(from: body)
            guard let format = format, let sample = Self.sample(picture, format) else { return false }
            DispatchQueue.main.async { self.onSample(sample); if let pointer = pointer { self.onTheirPointer(pointer) } }
            link.send(.received)
            return true
        case .voice:
            guard let packets = Voice.unpack(body) else { return false }
            if speaking == packets.isEmpty {
                speaking = !packets.isEmpty
                let speaking = self.speaking
                DispatchQueue.main.async { self.onVoice(speaking) }
            }
            if packets.isEmpty { voice.stop() } else if !muted { voice.play(packets) }
            return true
        default: return false
        }
    }

    static func format(_ body: Data) -> CMVideoFormatDescription? {
        let bytes = [UInt8](body)
        var sets: [[UInt8]] = [], offset = 0
        while offset < bytes.count {
            guard sets.count < 2, bytes.count - offset > 4 else { return nil }
            let size = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            offset += 4
            guard size > 0, size <= bytes.count - offset else { return nil }
            sets.append(Array(bytes[offset..<offset + size])); offset += size
        }
        guard sets.count == 2 else { return nil }
        var result: CMVideoFormatDescription?
        let status = sets[0].withUnsafeBufferPointer { first in
            sets[1].withUnsafeBufferPointer { second in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: [first.baseAddress!, second.baseAddress!], parameterSetSizes: [first.count, second.count], nalUnitHeaderLength: 4, formatDescriptionOut: &result)
            }
        }
        return status == noErr ? result : nil
    }

    static func sample(_ body: Data, _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        guard !body.isEmpty,
              CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: body.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: body.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block = block,
              body.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: body.count) }) == noErr else { return nil }
        var size = body.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample = sample else { return nil }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let entry = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(entry, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private func finish() {
        guard !ended else { return }
        ended = true; link.connection.cancel(); voice.stop()
        let joined = self.joined
        DispatchQueue.main.async { self.onEnd(joined) }
    }
}

// The bundled helper's connection through the relay. It holds the credential and
// sees only this app's encrypted stream. Closing its stdin ends it.
final class ScreenTunnel {
    private let process = Process(), input = Pipe()
    private(set) var stopped = false

    // `ready` gets the viewer's local port (0 when sharing) or the reason it failed.
    init(helper: String, serviceConfig: String, arguments: [String], ready: @escaping (Result<UInt16, Error>) -> Void, ended: @escaping () -> Void = {}) {
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = ["app", "--service-config", serviceConfig, "screen-tunnel"] + arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TEAM_RELAY_") }
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        let process = self.process
        DispatchQueue.global(qos: .userInitiated).async {
            do { try process.run() } catch { DispatchQueue.main.async { ready(.failure(error)) }; return }
            var line = Data()
            while !line.contains(10) { let more = output.fileHandleForReading.availableData; if more.isEmpty { break }; line.append(more) }
            let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            let accepted = reply?["ok"] as? Bool == true
            DispatchQueue.main.async {
                if accepted { ready(.success(((reply?["data"] as? [String: Any])?["port"] as? Int).flatMap(UInt16.init(exactly:)) ?? 0)) }
                else { ready(.failure(screenError(reply?["error"] as? String ?? "The relay connection could not start."))) }
            }
            process.waitUntilExit()
            if accepted { DispatchQueue.main.async(execute: ended) }
        }
    }
    func stop() {
        guard !stopped else { return }
        stopped = true; try? input.fileHandleForWriting.close()
    }
}

// The system's own window picker: hover a window and click to choose it.
@available(macOS 14.0, *)
final class WindowPicker: NSObject, SCContentSharingPickerObserver {
    private let picked: (Result<SCContentFilter?, Error>) -> Void
    private var answered = false
    init(_ picked: @escaping (Result<SCContentFilter?, Error>) -> Void) { self.picked = picked }

    func present() {
        let picker = SCContentSharingPicker.shared
        var options = SCContentSharingPickerConfiguration()
        options.allowedPickerModes = .singleWindow; options.allowsChangingSelectedContent = false
        options.excludedBundleIDs = [Bundle.main.bundleIdentifier].compactMap { $0 }
        picker.defaultConfiguration = options
        picker.add(self); picker.isActive = true
        picker.present(using: .window)
    }
    func close() { SCContentSharingPicker.shared.remove(self); SCContentSharingPicker.shared.isActive = false }

    private func answer(_ result: Result<SCContentFilter?, Error>) {
        DispatchQueue.main.async { if !self.answered { self.answered = true; self.picked(result) } }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) { answer(.success(filter)) }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) { answer(.success(nil)) }
    func contentSharingPickerStartDidFailWithError(_ error: Error) { answer(.failure(error)) }
}

// Which part of the picture fills the view. The centre is a spot in the
// picture, from its top left, so it survives a window or picture resize.
struct PictureZoom: Equatable {
    static let range: ClosedRange<CGFloat> = 1...6
    private(set) var scale: CGFloat = 1 // 1 shows the whole picture.
    private(set) var center = CGPoint(x: 0.5, y: 0.5)

    // In view coordinates, which count up from the bottom.
    func frame(in bounds: CGRect, video: CGSize) -> CGRect {
        guard video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let fit = AVMakeRect(aspectRatio: video, insideRect: bounds)
        let size = CGSize(width: fit.width * scale, height: fit.height * scale)
        func start(_ size: CGFloat, _ room: CGFloat, _ center: CGFloat) -> CGFloat {
            size <= room ? (room - size) / 2 : min(0, max(room - size, room / 2 - center * size))
        }
        return CGRect(x: bounds.minX + start(size.width, bounds.width, center.x), y: bounds.minY + start(size.height, bounds.height, 1 - center.y), width: size.width, height: size.height)
    }
    private mutating func place(_ frame: CGRect, in bounds: CGRect, video: CGSize) {
        func settle(_ frame: CGRect) { center = CGPoint(x: (bounds.midX - frame.minX) / frame.width, y: (frame.maxY - bounds.midY) / frame.height) }
        settle(frame); settle(self.frame(in: bounds, video: video)) // Again, now held to the edges.
    }
    // Whatever is under `point` stays under it.
    mutating func zoom(to wanted: CGFloat, at point: CGPoint, in bounds: CGRect, video: CGSize) {
        let old = frame(in: bounds, video: video), next = min(Self.range.upperBound, max(Self.range.lowerBound, wanted)), ratio = next / scale
        guard next > 1 else { self = PictureZoom(); return }
        scale = next
        place(CGRect(x: point.x - (point.x - old.minX) * ratio, y: point.y - (point.y - old.minY) * ratio, width: old.width * ratio, height: old.height * ratio), in: bounds, video: video)
    }
    mutating func pan(x: CGFloat, y: CGFloat, in bounds: CGRect, video: CGSize) {
        place(frame(in: bounds, video: video).offsetBy(dx: x, dy: y), in: bounds, video: video)
    }
    // Move only when the spot nears an edge, so the picture is not always sliding.
    mutating func keepInView(_ spot: PointerUpdate, in bounds: CGRect, video: CGSize) {
        let frame = self.frame(in: bounds, video: video), calm = bounds.insetBy(dx: bounds.width * 0.25, dy: bounds.height * 0.25)
        let x = frame.minX + CGFloat(spot.x) / 65535 * frame.width, y = frame.maxY - CGFloat(spot.y) / 65535 * frame.height
        pan(x: min(max(x, calm.minX), calm.maxX) - x, y: min(max(y, calm.minY), calm.maxY) - y, in: bounds, video: video)
    }
}

final class ScreenView: NSView {
    let video = AVSampleBufferDisplayLayer()
    // ponytail: the small map decodes the same stream a second time. Cheap in
    // hardware; draw it from decoded pictures if that ever shows up in power use.
    let map = AVSampleBufferDisplayLayer()
    private let mapBox = CALayer(), mapView = CALayer()
    var onPointer: (PointerUpdate) -> Void = { _ in }
    var onChange: () -> Void = {} // Zoom, follow or mouse activity.
    private(set) var zoom = PictureZoom()
    var follow = false { didSet { if follow, zoom.scale == 1 { zoomBy(2) }; onChange() } }
    var videoSize = CGSize.zero { didSet { if videoSize != oldValue { arrange() } } }
    private var draggingMap = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer(); root.backgroundColor = NSColor.black.cgColor; root.masksToBounds = true
        video.videoGravity = .resize; map.videoGravity = .resize
        root.addSublayer(video); root.addSublayer(mapBox)
        mapBox.addSublayer(map); mapBox.addSublayer(mapView)
        mapBox.cornerRadius = 7; mapBox.masksToBounds = true; mapBox.borderWidth = 2; mapBox.borderColor = NSColor.white.cgColor
        map.zPosition = -1; mapView.borderWidth = 2; mapView.cornerRadius = 2
        mapView.borderColor = NSColor.systemBlue.cgColor; mapView.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.18).cgColor
        layer = root; wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityElement(true); setAccessibilityRole(.image); setAccessibilityLabel("Teammate’s screen")
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    func enqueue(_ sample: CMSampleBuffer) { video.enqueue(sample); map.enqueue(sample) }
    var failed: Bool { video.status == .failed || map.status == .failed }
    func flush() { video.flush(); map.flush() }

    override func layout() { super.layout(); arrange() }
    private var picture: CGRect { zoom.frame(in: bounds, video: videoSize) }
    private func arrange(animated: Bool = false) {
        CATransaction.begin(); defer { CATransaction.commit() }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { CATransaction.setAnimationDuration(0.18) } else { CATransaction.setDisableActions(true) }
        let area = picture
        video.frame = area
        mapBox.isHidden = zoom.scale == 1 || videoSize.width == 0
        guard !mapBox.isHidden else { return }
        let size = AVMakeRect(aspectRatio: videoSize, insideRect: CGRect(x: 0, y: 0, width: 180, height: 180)).size
        mapBox.frame = CGRect(x: bounds.maxX - size.width - 14, y: bounds.maxY - size.height - 14, width: size.width, height: size.height)
        map.frame = mapBox.bounds
        let shown = bounds.intersection(area), k = size.width / area.width
        mapView.frame = CGRect(x: (shown.minX - area.minX) * k, y: (shown.minY - area.minY) * k, width: shown.width * k, height: shown.height * k)
    }
    private func change(animated: Bool = false, _ edit: (inout PictureZoom) -> Void) {
        edit(&zoom); arrange(animated: animated); onChange()
    }

    func zoomBy(_ factor: CGFloat) { change(animated: true) { $0.zoom(to: $0.scale * factor, at: CGPoint(x: bounds.midX, y: bounds.midY), in: bounds, video: videoSize) } }
    @objc func zoomIn(_ sender: Any?) { zoomBy(1.5) }
    @objc func zoomOut(_ sender: Any?) { zoomBy(1 / 1.5) }
    @objc func zoomToFit(_ sender: Any?) { follow = false; change(animated: true) { $0 = PictureZoom() } }
    func theirPointer(_ spot: PointerUpdate) {
        guard follow, zoom.scale > 1 else { return }
        zoom.keepInView(spot, in: bounds, video: videoSize); arrange()
    }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "+", "=": zoomIn(nil)
        case "-": zoomOut(nil)
        case "0": zoomToFit(nil)
        default: super.keyDown(with: event)
        }
    }
    override func magnify(with event: NSEvent) { change { $0.zoom(to: $0.scale * (1 + event.magnification), at: convert(event.locationInWindow, from: nil), in: bounds, video: videoSize) } }
    override func smartMagnify(with event: NSEvent) { change(animated: true) { $0.zoom(to: $0.scale > 1 ? 1 : 2.5, at: convert(event.locationInWindow, from: nil), in: bounds, video: videoSize) } }
    override func scrollWheel(with event: NSEvent) {
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        if event.modifierFlags.contains(.command) {
            change { $0.zoom(to: $0.scale * exp(event.scrollingDeltaY * step * 0.01), at: convert(event.locationInWindow, from: nil), in: bounds, video: videoSize) }
        } else if zoom.scale > 1 {
            if follow { follow = false }
            change { $0.pan(x: event.scrollingDeltaX * step, y: -event.scrollingDeltaY * step, in: bounds, video: videoSize) }
        }
        report(event, pressed: false)
    }

    // Black bars around the picture are not part of their screen.
    static func pointer(at point: NSPoint, in area: NSRect, pressed: Bool) -> PointerUpdate {
        guard area.width > 0, area.height > 0, area.contains(point) else { return PointerUpdate(x: 0, y: 0, visible: false, pressed: false) }
        return PointerUpdate(x: UInt16((point.x - area.minX) / area.width * 65535), y: UInt16((area.maxY - point.y) / area.height * 65535), visible: true, pressed: pressed)
    }
    private func report(_ event: NSEvent, pressed: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        if draggingMap || (!mapBox.isHidden && mapBox.frame.contains(point)) { hidePointer() } else { onPointer(Self.pointer(at: point, in: picture, pressed: pressed)) }
        onChange()
    }
    private func hidePointer() { onPointer(PointerUpdate(x: 0, y: 0, visible: false, pressed: false)) }
    private func moveMap(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil), area = picture, k = area.width / mapBox.frame.width
        let x = area.minX + (point.x - mapBox.frame.minX) * k, y = area.minY + (point.y - mapBox.frame.minY) * k
        if follow { follow = false }
        change { $0.pan(x: bounds.midX - x, y: bounds.midY - y, in: bounds, video: videoSize) }
    }
    override func mouseMoved(with event: NSEvent) { report(event, pressed: false) }
    override func mouseEntered(with event: NSEvent) { report(event, pressed: false) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        draggingMap = !mapBox.isHidden && mapBox.frame.contains(convert(event.locationInWindow, from: nil))
        if draggingMap { moveMap(event) } else { report(event, pressed: true) }
    }
    override func mouseDragged(with event: NSEvent) { if draggingMap { moveMap(event) } else { report(event, pressed: true) } }
    override func mouseUp(with event: NSEvent) { report(event, pressed: false); draggingMap = false }
    override func mouseExited(with event: NSEvent) { hidePointer() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// The teammate's pointer, drawn over what is shared. Clicks pass through it.
final class PointerOverlay {
    private let panel: NSPanel
    private let view: PointerView
    private let displayID: CGDirectDisplayID? // nil when sharing a window.
    private let windowID: CGWindowID?
    private var last: (update: PointerUpdate, placement: WindowPlacement?)?
    private var timer: Timer?

    init(name: String, color: NSColor, displayID: CGDirectDisplayID?, windowID: CGWindowID? = nil) {
        self.displayID = displayID; self.windowID = windowID
        view = PointerView(name: name, color: color)
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view; panel.isReleasedWhenClosed = false
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.ignoresMouseEvents = true; panel.level = .screenSaver; panel.hidesOnDeactivate = false; panel.canHide = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    static func location(_ update: PointerUpdate, in frame: NSRect) -> NSPoint {
        NSPoint(x: frame.minX + CGFloat(update.x) / 65535 * frame.width, y: frame.maxY - CGFloat(update.y) / 65535 * frame.height)
    }
    // Whether the shared window is what a person sees at this point (from the top
    // left), and not something covering it or another Space. `list` is front to back.
    static func showsShared(_ point: CGPoint, windowID: CGWindowID?, frame: CGRect, list: [[CFString: Any]], own: pid_t = ProcessInfo.processInfo.processIdentifier) -> Bool {
        func bounds(_ info: [CFString: Any]) -> CGRect { (info[kCGWindowBounds] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null }
        // Without a number, the window is known by its place.
        func isShared(_ info: [CFString: Any]) -> Bool { windowID.map { info[kCGWindowNumber] as? CGWindowID == $0 } ?? (bounds(info) == frame) }
        // Menus, the Dock and this app's own overlays float higher and hide nothing for long.
        let windows = list.filter { ($0[kCGWindowLayer] as? Int).map { (0..<20).contains($0) } ?? false && $0[kCGWindowAlpha] as? Double != 0 }
        guard let shared = windows.first(where: isShared) else { return false }
        for info in windows where bounds(info).contains(point) {
            if isShared(info) { return true }
            // A sheet belongs to the window it sits in, and is in the picture.
            let owner = info[kCGWindowOwnerPID] as? pid_t
            if owner != own, owner == shared[kCGWindowOwnerPID] as? pid_t, bounds(shared).contains(bounds(info)) { continue }
            return false
        }
        return false
    }

    func show(_ update: PointerUpdate, in placement: WindowPlacement?) {
        last = (update, placement)
        // A pointer at rest must also go when the window is covered or left behind.
        if !update.visible || displayID != nil { timer?.invalidate(); timer = nil }
        else if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in if let self = self, let last = self.last { self.place(last.update, in: last.placement) } } }
        place(update, in: placement)
    }
    private func place(_ update: PointerUpdate, in placement: WindowPlacement?) {
        let top = NSScreen.screens.first?.frame.height ?? 0
        var point = displayID == nil
            ? placement?.location(update, primaryHeight: top)
            : NSScreen.with(displayID!).map { Self.location(update, in: $0.frame) }
        if displayID == nil, let spot = point, let placement = placement {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
            if !Self.showsShared(CGPoint(x: spot.x, y: top - spot.y), windowID: windowID, frame: placement.onScreen, list: list) { point = nil }
        }
        guard update.visible, let point = point else { panel.orderOut(nil); return }
        view.pressed = update.pressed
        panel.setFrameOrigin(NSPoint(x: point.x - view.tip.x, y: point.y - view.tip.y))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
    func close() { timer?.invalidate(); timer = nil; last = nil; panel.close() }
}

final class PointerView: NSView {
    let tip = NSPoint(x: 22, y: 48)
    let nameTag: NSAttributedString
    var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    let color: NSColor
    init(name: String, color: NSColor) {
        self.color = color
        nameTag = NSAttributedString(string: name.count > 24 ? name.prefix(23) + "…" : name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
        super.init(frame: NSRect(x: 0, y: 0, width: nameTag.size().width + 60, height: 70))
    }
    required init?(coder: NSCoder) { fatalError("not supported") }
    override func draw(_ dirtyRect: NSRect) {
        if pressed {
            let ring = NSBezierPath(ovalIn: NSRect(x: tip.x - 18, y: tip.y - 18, width: 36, height: 36))
            color.withAlphaComponent(0.25).setFill(); ring.fill(); color.setStroke(); ring.lineWidth = 2; ring.stroke()
        }
        let arrow = NSBezierPath()
        arrow.move(to: tip)
        for (x, y) in [(0, -19), (5, -14.5), (13.5, -13.5)] as [(CGFloat, CGFloat)] { arrow.line(to: NSPoint(x: tip.x + x, y: tip.y + y)) }
        arrow.close(); arrow.lineJoinStyle = .round; arrow.lineWidth = 3
        NSColor.white.setStroke(); arrow.stroke(); color.setFill(); arrow.fill()
        let size = nameTag.size(), box = NSRect(x: tip.x + 12, y: tip.y - 40, width: size.width + 14, height: size.height + 6)
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        nameTag.draw(at: NSPoint(x: box.minX + 7, y: box.minY + 3))
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0 }
    static func with(_ id: CGDirectDisplayID) -> NSScreen? { screens.first { $0.displayID == id } }
}
