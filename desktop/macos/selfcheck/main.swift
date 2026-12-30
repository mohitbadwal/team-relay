// Run from the repository root:
//   swiftc desktop/macos/ScreenShare.swift desktop/macos/ScreenVoice.swift desktop/macos/selfcheck/main.swift -o /tmp/screen-check && /tmp/screen-check
// Sends synthetic pictures and sound through the real encoders, TLS connection
// and decoders on this Mac. Captures no screen or microphone and plays silently.
import AppKit
import AVFoundation
import VideoToolbox

setvbuf(stdout, nil, _IONBF, 0)
func check(_ ok: Bool, _ what: String) { print(ok ? "ok  " : "FAIL", what); if !ok { exit(1) } }
func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return done()
}
func picture(_ luma: UInt8, width: Int = 1920, height: Int = 1080) -> CVPixelBuffer {
    var buffer: CVPixelBuffer!
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    CVPixelBufferLockBaseAddress(buffer, [])
    memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(luma), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * height)
    memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}
var decoder: VTDecompressionSession?
var width = 0
func luma(_ sample: CMSampleBuffer) -> Int {
    let format = CMSampleBufferGetFormatDescription(sample)!
    if decoder == nil || Int(CMVideoFormatDescriptionGetDimensions(format).width) != width {
        width = Int(CMVideoFormatDescriptionGetDimensions(format).width)
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder)
    }
    var value = -1
    VTDecompressionSessionDecodeFrame(decoder!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
        guard status == noErr, let image = image else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        value = Int(CVPixelBufferGetBaseAddressOfPlane(image, 0)!.load(fromByteOffset: 960, as: UInt8.self))
        CVPixelBufferUnlockBaseAddress(image, .readOnly)
    }
    VTDecompressionSessionWaitForAsynchronousFrames(decoder!)
    return value
}

let invite = try! ScreenInvite()
check(ScreenInvite(invite.text + "\nmore text") == invite, "invitation survives the relay")
for bad in ["", "hello", ScreenInvite.prefix, invite.text + "0", invite.text + ":x", " " + invite.text, invite.text.uppercased()] { check(ScreenInvite(bad) == nil, "rejects \(bad.prefix(24).debugDescription)") }
check(PointerUpdate(Data([0, 0, 0, 0, 4])) == nil && PointerUpdate(Data([1])) == nil, "rejects malformed pointers")
for bad in [Data(), Data([0, 0, 0, 9, 1]), Data([255, 255, 255, 255, 1]), Data([0, 0, 0, 0, 1])] { check(ScreenViewer.format(bad) == nil, "rejects malformed video header") }
let bounds = NSRect(x: 0, y: 0, width: 1000, height: 1000), video = CGSize(width: 1920, height: 1080)
var zoom = PictureZoom()
check(!ScreenView.pointer(at: NSPoint(x: 500, y: 10), in: zoom.frame(in: bounds, video: video), pressed: false).visible, "black bars are not the screen")
let middle = ScreenView.pointer(at: NSPoint(x: 500, y: 500), in: zoom.frame(in: bounds, video: video), pressed: true)

let corner = NSPoint(x: 800, y: 650), aimed = ScreenView.pointer(at: corner, in: zoom.frame(in: bounds, video: video), pressed: false)
zoom.zoom(to: 3, at: corner, in: bounds, video: video)
let still = ScreenView.pointer(at: corner, in: zoom.frame(in: bounds, video: video), pressed: false)
check(abs(Int(aimed.x) - Int(still.x)) < 40 && abs(Int(aimed.y) - Int(still.y)) < 40, "zooming keeps what is under the pointer in place")
zoom.pan(x: 99_999, y: -99_999, in: bounds, video: video)
let edge = zoom.frame(in: bounds, video: video)
check(abs(edge.minX) < 0.01 && abs(edge.maxY - bounds.maxY) < 0.01, "moving around stops at the edge of the picture")
let far = PointerUpdate(x: 60000, y: 60000, visible: true, pressed: false)
zoom.keepInView(far, in: bounds, video: video)
let kept = zoom.frame(in: bounds, video: video)
check(bounds.contains(NSPoint(x: kept.minX + 60000 / 65535 * kept.width, y: kept.maxY - 60000 / 65535 * kept.height)), "following brings their pointer into view")
zoom.zoom(to: 0.1, at: corner, in: bounds, video: video)
check(zoom.scale == 1 && zoom.frame(in: bounds, video: video) == PictureZoom().frame(in: bounds, video: video), "zooming out ends at the whole picture")
let place = PointerOverlay.location(middle, in: NSRect(x: -1920, y: 100, width: 1920, height: 1080))
check(abs(place.x + 960) < 1 && abs(place.y - 640) < 1, "pointer lands on the same spot of a second display")
check(ScreenHost.videoSize(width: 6016, height: 3384) == (3840, 2160), "large displays fit the encoder")

// A 900x400 window shown in the top 500x222 of a 500x332 picture after a resize.
let resized = WindowPlacement(picture: CGSize(width: 500, height: 332), content: CGRect(x: 0, y: 0, width: 500, height: 222), onScreen: CGRect(x: 600, y: 417, width: 900, height: 400))
let spot = resized.location(PointerUpdate(x: 32768, y: UInt16(111.0 / 332 * 65535), visible: true, pressed: false), primaryHeight: 1117)
check(spot != nil && abs(spot!.x - 1050) < 1 && abs(spot!.y - 500) < 1, "pointer follows a moved and resized window")
let back = resized.spot(CGPoint(x: 1050, y: 617))
check(back != nil && abs(Int(back!.x) - 32768) < 200 && abs(Int(back!.y) - Int(111.0 / 332 * 65535)) < 200, "their own pointer maps back into the picture")
let noted = PointerNote.take(from: PointerNote.add(far, to: Data([0, 0, 0, 1, 9])))
check(noted.pointer == far && noted.picture == Data([0, 0, 0, 1, 9]) && PointerNote.take(from: Data([0, 0, 0, 1, 9])).pointer == nil, "a picture can carry their pointer")
check(resized.location(PointerUpdate(x: 0, y: 65535, visible: true, pressed: false), primaryHeight: 1117) == nil, "empty margin is not the window")

var pace = BitratePace(throughRelay: true)
let begin = pace.bitrate
for second in 1...5 { _ = pace.delivered(after: 0.05, at: Double(second)) }
let climbed = pace.bitrate
for second in 6...12 { _ = pace.delivered(after: 0.9, at: Double(second)) }
check(climbed > begin && pace.bitrate < begin / 3 && pace.bitrate >= 400_000, "detail climbs on a good connection and drops on a slow one")

let host = ScreenHost(invite: invite)
var ready = false, joins = 0, pointer: PointerUpdate?, hostEnd: String?
var relayed: Bool?
host.onReady = { ready = $0 > 0 }; host.onJoined = { joins += 1; relayed = $0 }; host.onPointer = { update, _ in pointer = update }; host.onEnd = { hostEnd = $0 ?? "stopped" }
host.start()
check(wait(10) { ready }, "sharing Mac is discoverable")

let wrong = ScreenInvite(ScreenInvite.prefix + invite.service + ":" + String(repeating: "0", count: 64))!
let intruder = ScreenViewer(invite: wrong)
var intruderEnd: Bool?, intruderJoined = false
intruder.onJoined = { intruderJoined = true }; intruder.onEnd = { intruderEnd = $0 }
intruder.start()
check(wait(20) { intruderEnd != nil } && !intruderJoined && joins == 0 && hostEnd == nil, "wrong key is refused and sharing keeps waiting")

let viewer = ScreenViewer(invite: invite)
var joined = false, last = -1, frames = 0, viewerEnd: Bool?
viewer.onJoined = { joined = true }; viewer.onEnd = { viewerEnd = $0 }; viewer.onSample = { last = luma($0); frames += 1 }
viewer.start()
check(wait(10) { joined && joins == 1 }, "right key joins")
check(relayed == false, "a viewer on this network is not counted as relayed")

let second = ScreenViewer(invite: invite)
var secondJoined = false
second.onJoined = { secondJoined = true }; second.start()
_ = wait(2) { secondJoined }
check(!secondJoined && joins == 1, "the key works for one viewer")
second.stop()

// More pictures at once than can be in flight: some may drop, the last may not.
for value in stride(from: 40, through: 200, by: 4) { host.submitForTest(picture(UInt8(value))) }
check(wait(10) { abs(last - 200) <= 4 }, "newest picture arrives (\(frames) of 41 sent)")
let started = Date(); host.submitForTest(picture(60))
check(wait(5) { abs(last - 60) <= 4 }, "next picture arrives in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
host.submitForTest(picture(90, width: 1280, height: 720))
check(wait(5) { abs(last - 90) <= 4 && width == 1280 }, "picture size can change while sharing")
viewer.send(middle)
check(wait(5) { pointer == middle }, "pointer reaches the sharing Mac")
viewer.stop()
check(wait(5) { hostEnd != nil && viewerEnd != nil }, "leaving ends the share on both sides")

// A viewer without PointerNote hands the note straight to the decoder.
var plain: CMSampleBuffer?, annotated: CMSampleBuffer?
let host2 = ScreenHost(invite: try! ScreenInvite()), viewer2 = ScreenViewer(invite: host2.invite)
var ready2 = false; host2.onReady = { _ in ready2 = true }; host2.start(); check(wait(10) { ready2 }, "second share starts")
viewer2.onSample = { plain = plain ?? $0 }; viewer2.start()
var joined2 = false; host2.onJoined = { _ in joined2 = true }; _ = wait(10) { joined2 }
host2.submitForTest(picture(120))
check(wait(5) { plain != nil }, "one picture to annotate")
var raw = Data(count: CMBlockBufferGetDataLength(CMSampleBufferGetDataBuffer(plain!)!))
_ = raw.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(plain!)!, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
annotated = ScreenViewer.sample(PointerNote.add(far, to: raw), CMSampleBufferGetFormatDescription(plain!)!)
decoder = nil
check(abs(luma(annotated!) - 120) <= 4, "older viewers still decode an annotated picture")
viewer2.stop()

// Their pointer shows only where the shared window is what a person sees.
func listed(_ id: Int, _ pid: Int, _ frame: CGRect, layer: Int = 0) -> [CFString: Any] { [kCGWindowNumber: NSNumber(value: id), kCGWindowOwnerPID: NSNumber(value: pid), kCGWindowLayer: NSNumber(value: layer), kCGWindowAlpha: NSNumber(value: 1), kCGWindowBounds: frame.dictionaryRepresentation] }
let area = CGRect(x: 100, y: 100, width: 400, height: 300), target = CGPoint(x: 200, y: 200)
let sharedWindow = listed(7, 50, area), cover = listed(8, 60, CGRect(x: 0, y: 0, width: 300, height: 300))
func shows(_ list: [[CFString: Any]], _ id: CGWindowID? = 7, _ point: CGPoint = target) -> Bool { PointerOverlay.showsShared(point, windowID: id, frame: area, list: list, own: 1) }
check(shows([sharedWindow, cover]) && shows([sharedWindow, cover], nil), "pointer shows on the shared window")
check(!shows([cover, sharedWindow]) && !shows([cover, sharedWindow], nil), "pointer hides over a window covering it")
check(shows([cover, sharedWindow], 7, CGPoint(x: 450, y: 350)), "pointer shows beside a window covering part of it")
check(!shows([cover]) && !shows([]), "pointer hides when the window is on another Space")
check(shows([listed(9, 50, area.insetBy(dx: 50, dy: 50)), sharedWindow]), "pointer shows on a sheet of the shared window")
check(!shows([listed(9, 50, area.offsetBy(dx: 20, dy: 20)), sharedWindow]), "pointer hides over another window of the same app")
check(!shows([listed(9, 1, area.insetBy(dx: 50, dy: 50)), sharedWindow]), "pointer hides over Team Relay itself")
check(shows([listed(9, 1, area, layer: 1000), sharedWindow]), "the pointer does not hide itself")

// A voice: a tone goes through the codec, the connection and the player.
func tone(_ count: Int, from start: Int) -> AVAudioPCMBuffer {
    let sound = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!, frameCapacity: AVAudioFrameCount(count))!
    sound.frameLength = AVAudioFrameCount(count)
    for index in 0..<count { sound.floatChannelData![0][index] = Float(sin(Double(start + index) * 2 * .pi * 440 / 48_000) * 0.4) }
    return sound
}
let voiceEncoder = VoiceEncoder(from: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)!, voiceDecoder = VoiceDecoder()
var spoken: [[Data]] = [], heard: [Float] = []
for index in 0..<50 { spoken.append(voiceEncoder.encode(tone(2880, from: index * 2880))) }
for packets in spoken { if let sound = voiceDecoder.decode(Voice.unpack(Voice.pack(packets))!) { heard += UnsafeBufferPointer(start: sound.floatChannelData![0], count: Int(sound.frameLength)) } }
let second1 = heard.suffix(24_000), waves = zip(second1, second1.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
check(abs(waves - 440) <= 2 && abs(heard.count - 72_000) < 1500, "a voice survives the codec (\(waves) Hz, \(spoken.joined().reduce(0) { $0 + $1.count } * 8 / 3000) kbit/s)")
for bad in [Data([0]), Data([0, 0]), Data([0, 5, 1]), Data([255, 255, 1]), Data(repeating: 0, count: 9)] { check(Voice.unpack(bad) == nil, "rejects malformed sound") }
_ = voiceDecoder.decode([Data(repeating: 255, count: 40)])
check(voiceDecoder.decode(spoken[9]) != nil, "damaged sound does not stop what follows")

// Over the local port that a share through the relay uses.
var level = VoiceLevel(), peaks: [Float] = []
for (loudness, times) in [(Float(0.05), 60), (0.9, 3), (0.05, 100), (0.002, 300)] { // Quiet speech, a shout, quiet speech, then a long pause.
    for _ in 0..<times { var sound = (0..<4800).map { loudness * sin(Float($0) * 0.06) }; level.apply(to: &sound, count: 4800); peaks.append(sound.map(abs).max()!) }
}
check(peaks[59] > 0.45 && peaks[162] > 0.45, "quiet speech is made louder, also after a shout")
check(peaks.max()! <= 1 && peaks.last! < 0.03, "a shout is not cut off, and a pause stays quiet")

let host3 = ScreenHost(invite: try! ScreenInvite(), volume: 0)
var port3: UInt16 = 0, joined3 = false, speaking: Bool?, quiet: String?
var answers: Bool?, reach = (host: false, viewer: false)
host3.onReady = { port3 = $0 }; host3.onJoined = { _ in joined3 = true }; host3.voice.onFailed = { quiet = $0 }
host3.voice.onTheirs = { answers = $0 }; host3.voice.onReach = { reach.host = true }
host3.start(); check(wait(10) { port3 > 0 }, "third share starts")
let viewer3 = ScreenViewer(invite: host3.invite, relayPort: port3, volume: 0)
viewer3.voice.onTheirs = { speaking = $0 }; viewer3.voice.onReach = { reach.viewer = true }; viewer3.start(); check(wait(10) { joined3 }, "third viewer joins")
check(wait(5) { reach.host && reach.viewer }, "both Macs know that the other one can play a voice")
_ = wait(0.5) { speaking != nil || answers != nil }
check(speaking == nil && answers == nil, "nothing is sent while the microphones are off")
for packets in spoken.prefix(5) { host3.voice.submitForTest(packets) }
check(wait(5) { speaking == true && viewer3.voice.player.ahead > 0.2 }, "a voice reaches the viewer and starts to play")
check(answers == nil, "a voice does not come back")
for packets in spoken.prefix(5) { viewer3.voice.submitForTest(packets) }
check(wait(5) { answers == true && host3.voice.player.ahead > 0.2 }, "the viewer's voice reaches the sharing Mac at the same time")
host3.voice.mute(true); check(wait(5) { host3.voice.player.ahead == 0 }, "the sharing person can mute it")
for packets in spoken.prefix(5) { viewer3.voice.submitForTest(packets) }
_ = wait(0.3) { false }; check(host3.voice.player.ahead == 0, "a muted voice stays silent")
host3.voice.submitForTest([])
check(wait(5) { speaking == false && viewer3.voice.player.ahead == 0 }, "the viewer knows when the microphone goes off")
viewer3.voice.submitForTest([]); check(wait(5) { answers == false }, "and the sharing person too")

let host4 = ScreenHost(invite: try! ScreenInvite())
var port4: UInt16 = 0, joined4 = false, oldEnd: Bool?, told: String?
host4.onReady = { port4 = $0 }; host4.onJoined = { _ in joined4 = true }; host4.voice.onFailed = { told = $0 }
host4.start(); check(wait(10) { port4 > 0 }, "fourth share starts")
let old = ScreenViewer(invite: host4.invite, relayPort: port4, hears: false, talks: false)
old.onEnd = { oldEnd = $0 }; old.start(); check(wait(10) { joined4 }, "an older viewer joins")
host4.voice.setMicrophone(true)
check(wait(6) { told != nil } && oldEnd == nil, "an older viewer stays connected, and the sharing person is told")
viewer3.stop(); old.stop()

let voicePlayer = VoicePlayer(on: .main, volume: 0)
for packets in spoken { voicePlayer.play(packets) } // Three seconds at once, as after a stall.
check(voicePlayer.ahead < 0.5 && voicePlayer.skipped > 30, "after a stall the voice catches up")
check(wait(3) { voicePlayer.ahead == 0 }, "the voice is played")
voicePlayer.stop()

check(Speaker.isHeadphones(terminals: [0x302], source: 0) && Speaker.isHeadphones(terminals: [0], source: 0x6864_706e), "headphones need no echo removal")
check(![[], [0x301], [0], [0x302, 0x301]].contains { Speaker.isHeadphones(terminals: $0, source: 0) }, "anything else may be a loudspeaker")
print("all checks passed")
