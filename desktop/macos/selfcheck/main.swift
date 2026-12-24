// Run from the repository root:
//   swiftc desktop/macos/ScreenShare.swift desktop/macos/selfcheck/main.swift -o /tmp/screen-check && /tmp/screen-check
// Sends synthetic pictures through the real encoder, TLS connection and
// decoder on this Mac. Captures no screen and needs no permission.
import AppKit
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
check(!ScreenView.pointer(at: NSPoint(x: 500, y: 10), in: bounds, video: video, pressed: false).visible, "black bars are not the screen")
let middle = ScreenView.pointer(at: NSPoint(x: 500, y: 500), in: bounds, video: video, pressed: true)
let place = PointerOverlay.location(middle, in: NSRect(x: -1920, y: 100, width: 1920, height: 1080))
check(abs(place.x + 960) < 1 && abs(place.y - 640) < 1, "pointer lands on the same spot of a second display")
check(ScreenHost.videoSize(width: 6016, height: 3384) == (3840, 2160), "large displays fit the encoder")

// A 900x400 window shown in the top 500x222 of a 500x332 picture after a resize.
let resized = WindowPlacement(picture: CGSize(width: 500, height: 332), content: CGRect(x: 0, y: 0, width: 500, height: 222), onScreen: CGRect(x: 600, y: 417, width: 900, height: 400))
let spot = resized.location(PointerUpdate(x: 32768, y: UInt16(111.0 / 332 * 65535), visible: true, pressed: false), primaryHeight: 1117)
check(spot != nil && abs(spot!.x - 1050) < 1 && abs(spot!.y - 500) < 1, "pointer follows a moved and resized window")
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
print("all checks passed")
