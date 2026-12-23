import AppKit
import AVFoundation
import Network
import ScreenCaptureKit
import VideoToolbox

// Live view of one display or window between two Macs on the same network. The relay only
// delivers the invitation; video and pointer positions go directly between the
// Macs over TLS, authenticated by the one-use key in that invitation. The
// viewer can point but has no message that could click, type or read files.

struct ScreenInvite: Equatable {
    static let prefix = "team-relay-screen:v1:" // Same as protocol.ScreenInvitePrefix.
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
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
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

// One type byte, a four-byte length, then the body.
final class ScreenLink {
    enum Kind: UInt8 { case format = 1, frame, pointer, needKeyframe }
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
    var onReady: () -> Void = {}
    var onJoined: () -> Void = {}
    // The placement is nil for a display, and for a window that is not on screen.
    var onPointer: (PointerUpdate, WindowPlacement?) -> Void = { _, _ in }
    var onEnd: (String?) -> Void = { _ in }

    private let queue = DispatchQueue(label: "io.teamrelay.screen.host", qos: .userInteractive)
    private var listener: NWListener?
    private var handshakes: [NWConnection] = []
    private var link: ScreenLink?
    private var stream: SCStream?
    private var config = SCStreamConfiguration()
    private var sharesWindow = false
    private var placement: WindowPlacement?
    private var pointer: PointerUpdate?
    private var resize: DispatchWorkItem?
    private var encoder: VTCompressionSession?
    private var encoderSize = CGSize.zero
    private var inFlight = 0
    private var waiting: CVPixelBuffer?
    private var forceKeyframe = true
    private var ended = false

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
                    let ready = self.onReady; self.onReady = {}
                    DispatchQueue.main.async(execute: ready)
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
                DispatchQueue.main.async { self.onJoined() }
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
        case .needKeyframe: forceKeyframe = true
        default: return false
        }
        return true
    }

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
        submit(image)
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { queue.async { self.finish("Screen sharing stopped. \(error.localizedDescription)") } }

    func submitForTest(_ image: CVPixelBuffer) { queue.async { self.submit(image) } }

    // Drop raw pictures, never encoded ones, when the network falls behind. The
    // newest is kept so a screen that stops changing still ends up current.
    private func submit(_ image: CVPixelBuffer) {
        guard !ended, link != nil else { return }
        if inFlight >= 3 { waiting = image; return }
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        if encoder == nil || size != encoderSize {
            // Pictures already in the old encoder go out first, in order.
            if let old = encoder { VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(old) }
            encoder = Self.makeEncoder(width: Int(size.width), height: Int(size.height))
            encoderSize = size; forceKeyframe = true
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
        let sent = { [weak self] in
            guard let self = self else { return }
            self.inFlight -= 1
            if let next = self.waiting { self.waiting = nil; self.submit(next) }
        }
        guard let sample = sample, let block = CMSampleBufferGetDataBuffer(sample) else { sent(); return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample), let body = Self.parameterSets(format) { link.send(.format, body) }
        var body = Data(count: CMBlockBufferGetDataLength(block))
        let status = body.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        guard status == noErr else { finish("This Mac's video encoder stopped."); return }
        link.send(.frame, body, done: sent)
    }

    private static func makeEncoder(width: Int, height: Int) -> VTCompressionSession? {
        var session: VTCompressionSession?
        for spec in [[kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary, nil] where session == nil {
            VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        guard let session = session else { return nil }
        // ponytail: fixed local-network bitrate, adapt to throughput if used over slow links.
        let settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60, kVTCompressionPropertyKey_MaxKeyFrameInterval: 1200,
            kVTCompressionPropertyKey_AverageBitRate: min(30_000_000, max(4_000_000, width * height * 4))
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
        listener?.cancel(); listener = nil
        handshakes.forEach { $0.cancel() }; handshakes = []
        link?.connection.cancel(); link = nil
        stream?.stopCapture { _ in }; stream = nil
        if let encoder = encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil; waiting = nil
        DispatchQueue.main.async { self.onEnd(reason); self.onReady = {}; self.onJoined = {}; self.onEnd = { _ in } }
    }
}

// Watching side. Network state belongs to `queue`; callbacks arrive on main.
final class ScreenViewer {
    var onJoined: () -> Void = {}
    var onSample: (CMSampleBuffer) -> Void = { _ in }
    var onEnd: (String) -> Void = { _ in }

    private let queue = DispatchQueue(label: "io.teamrelay.screen.viewer", qos: .userInteractive)
    private let link: ScreenLink
    private var format: CMVideoFormatDescription?
    private var joined = false, ended = false

    init(invite: ScreenInvite) {
        link = ScreenLink(NWConnection(to: .service(name: invite.service, type: screenServiceType, domain: "local.", interface: nil), using: invite.parameters), limit: 32 << 20)
    }

    func start() {
        link.connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.joined = true
                self.link.receive { [weak self] kind, body in self?.received(kind, body) ?? false }
                DispatchQueue.main.async { self.onJoined() }
            case .failed, .cancelled: self.finish()
            default: break
            }
        }
        link.connection.start(queue: queue)
        // Covers a service that is never found, which otherwise waits forever.
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in if let self = self, !self.joined { self.finish() } }
    }

    func stop() { queue.async { self.finish() } }
    func send(_ pointer: PointerUpdate) { queue.async { if self.joined && !self.ended { self.link.send(.pointer, pointer.data) } } }
    func requestKeyframe() { queue.async { if self.joined && !self.ended { self.link.send(.needKeyframe) } } }

    private func received(_ kind: ScreenLink.Kind, _ body: Data) -> Bool {
        switch kind {
        case .format:
            format = Self.format(body)
            return format != nil
        case .frame:
            guard let format = format, let sample = Self.sample(body, format) else { return false }
            DispatchQueue.main.async { self.onSample(sample) }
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
        ended = true; link.connection.cancel()
        let reason = joined ? "The screen share has ended." : "Could not reach their Mac. Check that both Macs are on the same network, that Team Relay is allowed under System Settings → Privacy & Security → Local Network, and that they are still sharing."
        DispatchQueue.main.async { self.onEnd(reason) }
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

final class ScreenView: NSView {
    let video = AVSampleBufferDisplayLayer()
    var onPointer: (PointerUpdate) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        video.videoGravity = .resizeAspect; video.backgroundColor = NSColor.black.cgColor
        layer = video; wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        setAccessibilityLabel("Teammate's screen")
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    // Black bars around the picture are not part of their screen.
    static func pointer(at point: NSPoint, in bounds: NSRect, video: CGSize, pressed: Bool) -> PointerUpdate {
        let area = video.width > 0 && video.height > 0 ? AVMakeRect(aspectRatio: video, insideRect: bounds) : bounds
        guard area.width > 0, area.height > 0, area.contains(point) else { return PointerUpdate(x: 0, y: 0, visible: false, pressed: false) }
        return PointerUpdate(x: UInt16((point.x - area.minX) / area.width * 65535), y: UInt16((area.maxY - point.y) / area.height * 65535), visible: true, pressed: pressed)
    }
    var videoSize = CGSize.zero
    private func report(_ event: NSEvent, pressed: Bool) {
        onPointer(Self.pointer(at: convert(event.locationInWindow, from: nil), in: bounds, video: videoSize, pressed: pressed))
    }
    override func mouseMoved(with event: NSEvent) { report(event, pressed: false) }
    override func mouseEntered(with event: NSEvent) { report(event, pressed: false) }
    override func mouseDown(with event: NSEvent) { report(event, pressed: true) }
    override func mouseDragged(with event: NSEvent) { report(event, pressed: true) }
    override func mouseUp(with event: NSEvent) { report(event, pressed: false) }
    override func mouseExited(with event: NSEvent) { onPointer(PointerUpdate(x: 0, y: 0, visible: false, pressed: false)) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// The teammate's pointer, drawn over what is shared. Clicks pass through it.
final class PointerOverlay {
    private let panel: NSPanel
    private let view: PointerView
    private let displayID: CGDirectDisplayID? // nil when sharing a window.

    init(name: String, displayID: CGDirectDisplayID?) {
        self.displayID = displayID
        view = PointerView(name: name)
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view; panel.isReleasedWhenClosed = false
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.ignoresMouseEvents = true; panel.level = .screenSaver; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    static func location(_ update: PointerUpdate, in frame: NSRect) -> NSPoint {
        NSPoint(x: frame.minX + CGFloat(update.x) / 65535 * frame.width, y: frame.maxY - CGFloat(update.y) / 65535 * frame.height)
    }
    func show(_ update: PointerUpdate, in placement: WindowPlacement?) {
        let point = displayID == nil
            ? placement?.location(update, primaryHeight: NSScreen.screens.first?.frame.height ?? 0)
            : NSScreen.with(displayID!).map { Self.location(update, in: $0.frame) }
        guard update.visible, let point = point else { panel.orderOut(nil); return }
        view.pressed = update.pressed
        panel.setFrameOrigin(NSPoint(x: point.x - view.tip.x, y: point.y - view.tip.y))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
    func close() { panel.close() }
}

final class PointerView: NSView {
    let tip = NSPoint(x: 22, y: 48)
    let nameTag: NSAttributedString
    var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    init(name: String) {
        nameTag = NSAttributedString(string: name.count > 24 ? name.prefix(23) + "…" : name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
        super.init(frame: NSRect(x: 0, y: 0, width: nameTag.size().width + 60, height: 70))
    }
    required init?(coder: NSCoder) { fatalError("not supported") }
    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor(srgbRed: 0.85, green: 0.15, blue: 0.45, alpha: 1)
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
