import Accelerate
import AVFoundation

// The sharing person's voice, one way: mono AAC-ELD, made for live calls and
// several times cheaper to encode here than Opus. It travels inside the same
// encrypted connection as the picture. Nothing here runs while the microphone is off.
enum Voice {
    static let rate = 24_000.0, frames: AVAudioFrameCount = 512 // 21 ms a packet.
    static let pcm = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    static let coded: AVAudioFormat = {
        var form = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: frames, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &form)!
    }()
    // What a decoder must know beforehand. It is the same on every Mac, so it is
    // made here and never taken from the teammate.
    static let cookie = AVAudioConverter(from: pcm, to: coded)?.magicCookie

    // A two-byte length before each packet. Several packets in one message wake
    // both Macs less often than one at a time.
    static func pack(_ packets: [Data]) -> Data {
        packets.reduce(into: Data()) { $0.append(contentsOf: [UInt8($1.count >> 8), UInt8($1.count & 255)]); $0.append($1) }
    }
    static let largest = 768 // The most AAC allows for one channel.
    static func unpack(_ body: Data) -> [Data]? {
        let bytes = [UInt8](body)
        var packets: [Data] = [], offset = 0
        while offset < bytes.count {
            guard packets.count < 25, bytes.count - offset > 2 else { return nil }
            let size = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            offset += 2
            guard size > 0, size <= largest, size <= bytes.count - offset else { return nil }
            packets.append(Data(bytes[offset..<offset + size])); offset += size
        }
        return packets
    }
}

final class VoiceEncoder {
    private let converter: AVAudioConverter
    init?(from format: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: format, to: Voice.coded) else { return nil }
        converter.bitRate = 32_000
        self.converter = converter
    }
    func encode(_ sound: AVAudioPCMBuffer) -> [Data] {
        var packets: [Data] = [], given = false
        while true {
            let output = AVAudioCompressedBuffer(format: Voice.coded, packetCapacity: 8, maximumPacketSize: max(Voice.largest, converter.maximumOutputPacketSize))
            let status = converter.convert(to: output, error: nil) { _, state in
                state.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : sound
            }
            if let places = output.packetDescriptions {
                for index in 0..<Int(output.packetCount) {
                    packets.append(Data(bytes: output.data + Int(places[index].mStartOffset), count: Int(places[index].mDataByteSize)))
                }
            }
            if status != .haveData || output.packetCount == 0 { return packets }
        }
    }
}

final class VoiceDecoder {
    private let converter: AVAudioConverter? = {
        let converter = AVAudioConverter(from: Voice.coded, to: Voice.pcm)
        converter?.magicCookie = Voice.cookie
        return converter
    }()
    func decode(_ packets: [Data]) -> AVAudioPCMBuffer? {
        guard let converter = converter, !packets.isEmpty, let sound = AVAudioPCMBuffer(pcmFormat: Voice.pcm, frameCapacity: Voice.frames * AVAudioFrameCount(packets.count + 1)) else { return nil }
        let input = AVAudioCompressedBuffer(format: Voice.coded, packetCapacity: AVAudioPacketCount(packets.count), maximumPacketSize: Voice.largest)
        var offset = 0
        for (index, packet) in packets.enumerated() {
            packet.withUnsafeBytes { (input.data + offset).copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
            input.packetDescriptions![index] = AudioStreamPacketDescription(mStartOffset: Int64(offset), mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
            offset += packet.count
        }
        input.byteLength = UInt32(offset); input.packetCount = AVAudioPacketCount(packets.count)
        var given = false
        let status = converter.convert(to: sound, error: nil) { _, state in
            state.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : input
        }
        return status == .error || sound.frameLength == 0 ? nil : sound
    }
}

// A microphone is quiet without macOS's voice processing. This follows how loud the
// person speaks and brings it to one level, for next to no work.
struct VoiceLevel {
    private var loudest: Float = 0.1, gain: Float = 5
    // Down at once, so that nothing is cut off. Up again within seconds, but only while
    // there is speech, so that a pause does not turn into noise.
    mutating func apply(to sound: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var peak: Float = 0
        vDSP_maxmgv(sound, 1, &peak, vDSP_Length(count))
        loudest = max(peak, peak > 0.01 ? loudest * 0.97 : loudest) // Ten times a second.
        let next = min(12, 0.6 / max(loudest, 0.001))
        var from = min(gain, 0.98 / max(peak, 0.001)), step = (next - from) / Float(count)
        vDSP_vrampmul(sound, 1, &from, &step, sound, 1, vDSP_Length(count))
        gain = next
    }
}

// Plain by default. macOS's voice processing also removes noise, and lets the person
// pick Voice Isolation in the menu bar, but it costs about 15 % of a CPU core on an
// M5 Pro, against 0.3 %.
final class Microphone {
    private let queue = DispatchQueue(label: "io.teamrelay.screen.voice", qos: .userInitiated)
    private let removesNoise: Bool, onPackets: ([Data]) -> Void, onFailure: (String) -> Void
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?

    init(removesNoise: Bool, onPackets: @escaping ([Data]) -> Void, onFailure: @escaping (String) -> Void) {
        self.removesNoise = removesNoise; self.onPackets = onPackets; self.onFailure = onFailure
        queue.async { self.start() }
    }
    func stop() { queue.async { self.end() } }

    private func start() {
        let engine = AVAudioEngine(), input = engine.inputNode
        do {
            if removesNoise { try input.setVoiceProcessingEnabled(true) }
            // Leave other sound on this Mac as loud as it is.
            if #available(macOS 14.0, *), removesNoise { input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min) }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0, let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1), let encoder = VoiceEncoder(from: mono) else { throw screenError("This Mac has no microphone that can be used.") }
            var level = removesNoise ? nil : VoiceLevel()
            // Ten times a second, the least often that macOS offers here.
            input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.1), format: format) { [onPackets] heard, _ in
                // With voice processing the first channel is the cleaned voice; the others are raw.
                guard let from = heard.floatChannelData, let voice = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: heard.frameLength) else { return }
                voice.frameLength = heard.frameLength
                voice.floatChannelData![0].update(from: from[0], count: Int(heard.frameLength))
                level?.apply(to: voice.floatChannelData![0], count: Int(voice.frameLength))
                let packets = encoder.encode(voice)
                if !packets.isEmpty { onPackets(packets) }
            }
            self.engine = engine
            // Headphones were plugged in or taken out: begin again with those.
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                self?.queue.async { if let self = self, self.engine === engine { self.end(); self.start() } }
            }
            try engine.start()
        } catch { end(); onFailure("The microphone could not start. \(error.localizedDescription)") }
    }
    private func end() {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
    }
}

// All calls come on the viewer's queue.
final class VoicePlayer {
    private let queue: DispatchQueue, volume: Float
    private let decoder = VoiceDecoder()
    private var engine: AVAudioEngine?, node: AVAudioPlayerNode?
    private var observer: NSObjectProtocol?
    private var held: [AVAudioPCMBuffer] = []
    private(set) var ahead = 0.0 // Seconds of sound that are still to be heard.
    private(set) var skipped = 0
    private var spare = 0.12 // Seconds kept in hand; more when messages arrive unevenly.
    private var lowest = Double.infinity, judged = 0

    init(on queue: DispatchQueue, volume: Float = 1) { self.queue = queue; self.volume = volume }

    func play(_ packets: [Data]) {
        guard let sound = decoder.decode(packets) else { return }
        // It ran out: keep more in hand from now on.
        if ahead == 0, node != nil, held.isEmpty { spare = min(0.3, spare + 0.06) }
        // After a stall, or while the speaker starts, sound piles up. Skip some, so
        // that the voice does not stay late: at once when it is a lot, and otherwise
        // one message at a time when two seconds never needed what was in hand.
        lowest = min(lowest, ahead); judged += 1
        let late = judged >= 17 && lowest > spare + 0.04
        if judged >= 17 { judged = 0; lowest = .infinity }
        if late || ahead > spare + 0.3 { skipped += 1; return }
        held.append(sound)
        // A little in hand first, because messages arrive unevenly.
        guard ahead > 0 || held.reduce(0, { $0 + seconds($1) }) >= spare, let node = node ?? start() else { return }
        for sound in held {
            let length = seconds(sound)
            ahead += length
            node.scheduleBuffer(sound, completionCallbackType: .dataConsumed) { [weak self, weak node] _ in
                self?.queue.async { if let self = self, let node = node, self.node === node { self.ahead = max(0, self.ahead - length) } }
            }
        }
        held = []
    }
    func stop() {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil; held = []; ahead = 0; lowest = .infinity; judged = 0
        let old = (node, engine); node = nil; engine = nil
        old.0?.stop(); old.1?.stop()
    }
    private func seconds(_ sound: AVAudioPCMBuffer) -> Double { Double(sound.frameLength) / Voice.rate }
    private func start() -> AVAudioPlayerNode? {
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: Voice.pcm)
        engine.mainMixerNode.outputVolume = volume
        do { try engine.start() } catch { return nil }
        node.play()
        self.engine = engine; self.node = node
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async { if let self = self, self.engine === engine { self.stop() } } // The next message starts it again.
        }
        return node
    }
}
