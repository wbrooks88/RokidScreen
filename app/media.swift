// Spatial photos and videos, each eye's picture to its own eye.
//
// A spatial photo is a HEIC whose stereo pair group names a left and a
// right image. A spatial video is MV-HEVC: AVPlayerVideoOutput hands over
// both eye views of each frame, tagged left and right (one tag collection
// asking for both; separate left and right collections vend nothing on
// macOS 27, as the PS VR2 player found). Anything else plays flat, the
// same picture to both eyes.
//
// File names and folders are never logged or remembered.

import AVFoundation
import CoreAudio
import AppKit
import CoreMedia
import ImageIO
import Metal
import MetalKit

final class MediaSource {
    let device: MTLDevice
    private(set) var left: MTLTexture?
    private(set) var right: MTLTexture?
    private(set) var isSpatial = false
    private(set) var isVideo = false
    // Fraction of one eye's width; positive pushes the picture back
    private(set) var disparityAdjust: Float = 0
    var onReady: (() -> Void)?
    // The file can't be shown: a reason fit for the person (no file name)
    var onFailure: ((String) -> Void)?
    private var statusObserver: NSKeyValueObservation?

    private var player: AVPlayer?
    private var flatOutput: AVPlayerItemVideoOutput?
    private var stereoOutput: AnyObject? // AVPlayerVideoOutput
    private var cache: CVMetalTextureCache?
    private var backing: [CVMetalTexture] = []
    private var lastTime = CMTime.invalid
    private var loggedFrame = false
    private var loopObserver: NSObjectProtocol?

    static let bgra: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    init(device: MTLDevice) {
        self.device = device
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    var aspect: Float {
        guard let t = left else { return 16.0 / 9.0 }
        return Float(t.width) / Float(max(t.height, 1))
    }

    var isPlaying: Bool { (player?.rate ?? 0) != 0 }

    static func isVideoFile(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        return type?.conforms(to: .movie) ?? false
    }

    func open(_ url: URL) {
        if Self.isVideoFile(url) { openVideo(url) } else { openPhoto(url) }
    }

    // MARK: Photos

    private func openPhoto(_ url: URL) {
        isVideo = false
        // Decoding a 24-48 MP HEIC takes a moment: off the main thread
        DispatchQueue.global(qos: .userInitiated).async { [device] in
            let loaded = Self.loadPhoto(url, device: device)
            DispatchQueue.main.async {
                guard let loaded else {
                    print("[media] photo could not be read")
                    self.onFailure?("This picture couldn't be read. Rokid Screen opens HEIC, JPEG, PNG and other images macOS can open.")
                    return
                }
                self.left = loaded.0
                self.right = loaded.1
                self.isSpatial = loaded.1 != nil
                self.disparityAdjust = loaded.2
                print("[media] photo \(loaded.0.width)x\(loaded.0.height), \(self.isSpatial ? "spatial" : "2D")")
                self.onReady?()
            }
        }
    }

    private static func loadPhoto(_ url: URL, device: MTLDevice) -> (MTLTexture, MTLTexture?, Float)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var leftIndex = CGImageSourceGetPrimaryImageIndex(src)
        var rightIndex: Int?
        var disparity: NSNumber?
        let isPair = { (g: [String: Any]) in
            (g[kCGImagePropertyGroupType as String] as? String) == (kCGImagePropertyGroupTypeStereoPair as String)
        }
        let fileProps = CGImageSourceCopyProperties(src, nil) as? [String: Any]
        for g in fileProps?[kCGImagePropertyGroups as String] as? [[String: Any]] ?? [] where isPair(g) {
            if let l = g[kCGImagePropertyGroupImageIndexLeft as String] as? Int,
               let r = g[kCGImagePropertyGroupImageIndexRight as String] as? Int {
                leftIndex = l
                rightIndex = r
            }
            disparity = disparity ?? g[kCGImagePropertyGroupImageDisparityAdjustment as String] as? NSNumber
        }
        for i in 0..<CGImageSourceGetCount(src) {
            let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [String: Any]
            for g in props?[kCGImagePropertyGroups as String] as? [[String: Any]] ?? [] where isPair(g) {
                if rightIndex == nil {
                    if (g[kCGImagePropertyGroupImageIsLeftImage as String] as? Bool) == true { leftIndex = i }
                    if (g[kCGImagePropertyGroupImageIsRightImage as String] as? Bool) == true { rightIndex = i }
                }
                disparity = disparity ?? g[kCGImagePropertyGroupImageDisparityAdjustment as String] as? NSNumber
            }
        }
        if rightIndex == leftIndex { rightIndex = nil }
        let loader = MTKTextureLoader(device: device)
        func texture(_ index: Int) -> MTLTexture? {
            // Through the thumbnail call at full size: it applies the EXIF orientation
            let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [String: Any]
            let longSide = max(props?[kCGImagePropertyPixelWidth as String] as? Int ?? 0,
                               props?[kCGImagePropertyPixelHeight as String] as? Int ?? 0)
            guard longSide > 0, let image = CGImageSourceCreateThumbnailAtIndex(src, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(longSide, 8192),
            ] as CFDictionary) else { return nil }
            return try? loader.newTexture(cgImage: image, options: [
                .SRGB: false,
                .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                .textureStorageMode: MTLStorageMode.private.rawValue,
            ])
        }
        guard let l = texture(leftIndex) else { return nil }
        let r = rightIndex.flatMap(texture)
        let d = Float(max(-10000, min(10000, disparity?.doubleValue ?? 0)) / 10000)
        return (l, r, d)
    }

    // MARK: Videos

    private func openVideo(_ url: URL) {
        isVideo = true
        openedAt = CACurrentMediaTime()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        player = p
        Task { @MainActor in
            let asset = item.asset
            // Say why instead of failing silently: a container or codec
            // macOS can't play (MKV, AVI, VP9, AV1 on older Macs...)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let track = try? await asset.loadTracks(withMediaType: .video).first
            let decodable = (try? await track?.load(.isDecodable)) ?? false
            var codec = "?"
            if let desc = try? await track?.load(.formatDescriptions).first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                codec = String(bytes: [24, 16, 8, 0].map { UInt8((sub >> $0) & 0xff) }, encoding: .ascii) ?? "?"
            }
            guard playable, track != nil, decodable else {
                print("[media] video not playable (playable \(playable), video track \(track != nil), codec \(codec), decodable \(decodable))")
                onFailure?(track == nil && !playable
                    ? "macOS can't open this kind of video file. Rokid Screen plays what QuickTime Player plays (MOV, MP4, M4V); MKV, AVI and WebM need converting first."
                    : "macOS can't decode this video's format (\(codec.trimmingCharacters(in: .whitespaces))). Converting it to H.264 or HEVC (for example with HandBrake) will make it play.")
                return
            }
            let traits = (try? await track?.load(.mediaCharacteristics)) ?? []
            let formats = (try? await track?.load(.formatDescriptions)) ?? []
            // Spatial (MV-HEVC): the track's stereo trait, or failing that the
            // format's own stereo-eye or multi-layer markers (the trait isn't
            // set for every spatial file, seen on macOS 26)
            let extKeys = formats.first.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] }?.keys.sorted() ?? []
            let stereoMarkers = extKeys.filter {
                $0.contains("StereoEye") || $0.contains("MVHEVC") || $0.contains("Hero") || $0.contains("lhvC")
            }
            isSpatial = traits.contains(.containsStereoMultiviewVideo) || !stereoMarkers.isEmpty
            print("[media] stereo trait \(traits.contains(.containsStereoMultiviewVideo)), markers \(stereoMarkers)")
            if let desc = formats.first, let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any],
               let adj = exts["\(kCMFormatDescriptionExtension_HorizontalDisparityAdjustment)"] as? NSNumber {
                disparityAdjust = Float(max(-10000, min(10000, adj.doubleValue)) / 10000)
            }
            if isSpatial, #available(macOS 14.2, *) {
                let both: [CMTag] = [CMTag.stereoView([.leftEye, .rightEye])]
                let leftOnly: [CMTag] = [CMTag.stereoView(.leftEye)]
                let spec = AVVideoOutputSpecification(tagCollections: [both, leftOnly])
                spec.defaultPixelBufferAttributes = Self.bgra
                let out = AVPlayerVideoOutput(specification: spec)
                p.videoOutput = out
                stereoOutput = out
            } else {
                let out = AVPlayerItemVideoOutput(pixelBufferAttributes: Self.bgra)
                item.add(out)
                flatOutput = out
            }
            print("[media] video, \(isSpatial ? "spatial" : "2D"), codec \(codec)")
            statusObserver = item.observe(\.status) { [weak self] item, _ in
                guard item.status == .failed else { return }
                let why = item.error?.localizedDescription ?? "unknown error"
                print("[media] playback failed: \(why)")
                DispatchQueue.main.async { self?.onFailure?("The video stopped playing: \(why)") }
            }
            // Loop at the end
            loopObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
            followOutputChanges()
            refreshAudioRoute()
            p.play()
            onReady?()
        }
    }

    // Newest frame for each eye; called every display frame
    private var openedAt = CACurrentMediaTime()
    private var reportedStall = false
    func update() {
        guard isVideo, let cache else { return }
        // No picture a few seconds in: log what the player is doing
        if left == nil, !reportedStall, CACurrentMediaTime() - openedAt > 4, let p = player, let item = p.currentItem {
            reportedStall = true
            let waiting = p.reasonForWaitingToPlay?.rawValue ?? "none"
            print(String(format: "[media] no picture after 4 s: item status %d, player %d, rate %.1f, waiting %@, time %.1f s, error %@",
                         item.status.rawValue, p.timeControlStatus.rawValue, p.rate, waiting,
                         item.currentTime().seconds, item.error?.localizedDescription ?? "none"))
        }
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        if #available(macOS 14.2, *), let out = stereoOutput as? AVPlayerVideoOutput {
            guard let result = out.taggedBuffers(forHostTime: host),
                  result.presentationTime != lastTime else { return }
            lastTime = result.presentationTime
            var l: CVPixelBuffer?, r: CVPixelBuffer?
            for tagged in result.taggedBufferGroup {
                guard case .pixelBuffer(let pb) = tagged.buffer else { continue }
                let eye = tagged.tags.lazy.compactMap {
                    $0.value(onlyIfMatching: CMTypedTag<CMStereoViewComponents>.Category.stereoView)
                }.first
                if eye?.contains(.rightEye) == true { r = pb } else if eye?.contains(.leftEye) == true { l = pb }
            }
            guard let l else { return }
            retire()
            left = texture(l, cache)
            right = r.flatMap { texture($0, cache) }
            if !loggedFrame {
                loggedFrame = true
                print("[media] first frame \(CVPixelBufferGetWidth(l))x\(CVPixelBufferGetHeight(l)) per eye, right eye \(r != nil ? "decoded" : "missing")")
            }
        } else if let out = flatOutput {
            let t = out.itemTime(forHostTime: CACurrentMediaTime())
            guard out.hasNewPixelBuffer(forItemTime: t),
                  let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) else { return }
            retire()
            left = texture(pb, cache)
            right = nil
        }
    }

    // Frames the GPU may still be drawing from stay alive a little longer
    private var retired: [[CVMetalTexture]] = []
    private func retire() {
        retired.append(backing)
        if retired.count > 3 { retired.removeFirst() }
        backing = []
    }

    private func texture(_ pb: CVPixelBuffer, _ cache: CVMetalTextureCache) -> MTLTexture? {
        var tex: CVMetalTexture?
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &tex) == kCVReturnSuccess,
              let tex else { return nil }
        backing.append(tex)
        return CVMetalTextureGetTexture(tex)
    }

    // Sound goes to the glasses' own speakers (Will: always the Rokid),
    // whatever the Mac's sound output is set to; elsewhere only when the
    // glasses' sound device isn't there. Their USB audio drops out with the
    // display during a 2D/3D switch, so this runs again whenever devices change
    func refreshAudioRoute() {
        guard let p = player else { return }
        if let rokid = Self.rokidOutputUID() {
            p.audioOutputDeviceUniqueID = rokid
            print("[media] audio to the glasses")
        } else {
            p.audioOutputDeviceUniqueID = Self.defaultOutputUID()
            print("[media] glasses' audio not found; audio to the current output")
        }
    }

    // The glasses' sound output, found by name
    static func rokidOutputUID() -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr
        else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return nil }
        for id in ids {
            // Has output channels?
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                     mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var sSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &sSize) == noErr, sSize > 0 else { continue }
            var name: Unmanaged<CFString>?
            var nSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nSize, &name) == noErr,
                  let n = name?.takeRetainedValue() as String?, n.localizedCaseInsensitiveContains("rokid")
            else { continue }
            var uid: Unmanaged<CFString>?
            var uSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var uidAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uSize, &uid) == noErr else { continue }
            return uid?.takeRetainedValue() as String?
        }
        return nil
    }

    private var outputListener: AudioObjectPropertyListenerBlock?
    private static var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    private func followOutputChanges() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refreshAudioRoute() }
        outputListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.devicesAddress,
                                            DispatchQueue.main, block)
    }

    private func stopFollowingOutput() {
        guard let block = outputListener else { return }
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.devicesAddress,
                                               DispatchQueue.main, block)
        outputListener = nil
    }

    static func defaultOutputUID() -> String? {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr
        else { return nil }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    func togglePause() {
        guard let p = player else { return }
        if p.rate == 0 { p.play() } else { p.pause() }
    }

    func seek(by seconds: Double) {
        guard let p = player else { return }
        let t = CMTimeAdd(p.currentTime(), CMTime(seconds: seconds, preferredTimescale: 600))
        p.seek(to: CMTimeMaximum(t, .zero))
    }

    func close() {
        stopFollowingOutput()
        statusObserver = nil
        player?.pause()
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        player = nil
        left = nil
        right = nil
        backing = []
    }
}
