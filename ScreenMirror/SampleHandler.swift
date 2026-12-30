import ReplayKit
import Network
import VideoToolbox
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// ReplayKit broadcast extension for CarWithin's iOS screen mirror mode.
///
/// Captures the whole system screen, applies the display settings chosen in CarWithin
/// (codec, resolution, frame rate, orientation), encodes with VideoToolbox, and hands
/// complete Annex-B access units to the main app over loopback TCP. No CarPlay
/// entitlement, MFi identity, or App Group is required.
final class SampleHandler: RPBroadcastSampleHandler {
    private static let maximumPendingBytes = 12 * 1024 * 1024

    private let encodingQueue = DispatchQueue(label: "CarWithin.ScreenMirror.encoder", qos: .userInitiated)
    private let stateLock = NSLock()

    private var connection: NWConnection?
    private var commandBuffer = Data()
    private var compressionSession: VTCompressionSession?
    private var sessionWidth = 0
    private var sessionHeight = 0
    private var sessionCodec: UInt8 = 0
    private var sessionFPS: UInt16 = 0
    private var sessionBitrate: UInt32 = 0
    private var ciContext: CIContext?
    private var transferPixelBuffer: CVPixelBuffer?
    private var transferWidth = 0
    private var transferHeight = 0
    private var transferFormat: OSType = 0
    private var lastPresentationSeconds: Double = -1
    private var forceKeyframe = false
    private var pendingBytes = 0
    private var active = false
    private var generation = UUID()
    private var retryWork: DispatchWorkItem?
    private var settings = ScreenMirrorWire.Settings()

    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        active = true
        generation = UUID()
        connect()
    }

    override func broadcastPaused() {
        lastPresentationSeconds = -1
    }

    override func broadcastResumed() {
        lastPresentationSeconds = -1
        stateLock.lock(); forceKeyframe = true; stateLock.unlock()
    }

    override func broadcastFinished() {
        active = false
        generation = UUID()
        retryWork?.cancel(); retryWork = nil
        connection?.cancel(); connection = nil
        encodingQueue.sync { invalidateSession() }
        transferPixelBuffer = nil
        ciContext = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, active,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        stateLock.lock()
        let current = settings
        stateLock.unlock()
        let presentation = CMTimeGetSeconds(sampleBuffer.presentationTimeStamp)
        if presentation.isFinite, presentation >= 0 {
            if lastPresentationSeconds >= 0,
               presentation - lastPresentationSeconds < 1.0 / Double(current.fps) - 0.003 {
                return
            }
            lastPresentationSeconds = presentation
        }
        let exif = Self.sampleOrientation(sampleBuffer)
        encodingQueue.sync {
            guard active else { return }
            encode(imageBuffer, exif: exif, presentationTimeStamp: sampleBuffer.presentationTimeStamp,
                   duration: sampleBuffer.duration, settings: current)
        }
    }

    // MARK: - Orientation and sizing

    /// ReplayKit attaches the screen orientation (CGImagePropertyOrientation EXIF value) to
    /// the sample buffer. Some iOS versions already swap the pixel dimensions, so the raw
    /// tag cannot be applied blindly.
    private static func sampleOrientation(_ sampleBuffer: CMSampleBuffer) -> Int32 {
        guard let attachment = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString,
                                               attachmentModeOut: nil),
              let number = attachment as? NSNumber else { return 1 }
        let raw = number.intValue
        return [1, 3, 6, 8].contains(raw) ? Int32(raw) : 1
    }

    /// RPVideoSampleOrientationKey describes the screen's physical orientation, not the EXIF
    /// transform that makes the stored pixels upright. ReplayKit's quarter turns are therefore
    /// inverted (6 -> 8, 8 -> 6); applying them directly produces a 180-degree flip in
    /// landscape. EXIF 3 is a real 180-degree turn and must be applied as-is.
    private static func uprightExif(for raw: Int32, sourceIsPortrait: Bool) -> Int32 {
        switch raw {
        case 3: return 3
        case 6: return sourceIsPortrait ? 8 : 1
        case 8: return sourceIsPortrait ? 6 : 1
        default: return 1
        }
    }

    /// EXIF transforms form a 4-element rotation group (1 = 0°, 6 = 90°, 3 = 180°, 8 = 270°).
    private static func combiningExif(_ base: Int32, extra180: Bool) -> Int32 {
        guard extra180 else { return base }
        switch base {
        case 1: return 3
        case 3: return 1
        case 6: return 8
        case 8: return 6
        default: return base
        }
    }

    private struct Geometry {
        let exif: Int32
        let width: Int
        let height: Int
    }

    private func geometry(for source: CVPixelBuffer, exif: Int32, settings: ScreenMirrorWire.Settings) -> Geometry {
        let srcWidth = CVPixelBufferGetWidth(source)
        let srcHeight = CVPixelBufferGetHeight(source)
        var appliedExif = Self.uprightExif(for: exif, sourceIsPortrait: srcWidth < srcHeight)
        // Optional 180-degree correction from CarWithin's mirror options.
        if settings.rotation == 3 { appliedExif = Self.combiningExif(appliedExif, extra180: true) }
        var uprightWidth = (appliedExif == 6 || appliedExif == 8) ? srcHeight : srcWidth
        var uprightHeight = (appliedExif == 6 || appliedExif == 8) ? srcWidth : srcHeight
        let uprightLandscape = uprightWidth >= uprightHeight

        var width = Int(settings.width), height = Int(settings.height)
        if width < 320 || height < 320 {
            width = uprightWidth; height = uprightHeight
        } else if uprightLandscape && width < height {
            swap(&width, &height)
        } else if !uprightLandscape && width > height {
            swap(&width, &height)
        }
        width = max(320, min(3840, width / 2 * 2))
        height = max(320, min(3840, height / 2 * 2))
        return Geometry(exif: appliedExif, width: width, height: height)
    }

    private func preparedPixelBuffer(_ source: CVPixelBuffer, geometry: Geometry) -> CVPixelBuffer? {
        let srcWidth = CVPixelBufferGetWidth(source)
        let srcHeight = CVPixelBufferGetHeight(source)
        let rotated = geometry.exif != 1
        if !rotated && srcWidth == geometry.width && srcHeight == geometry.height { return source }
        let format = CVPixelBufferGetPixelFormatType(source)
        if transferPixelBuffer == nil || transferWidth != geometry.width ||
           transferHeight != geometry.height || transferFormat != format {
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            var destination: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, geometry.width, geometry.height,
                                             format, attributes as CFDictionary, &destination)
            guard status == kCVReturnSuccess, let destination else { return nil }
            transferPixelBuffer = destination
            transferWidth = geometry.width; transferHeight = geometry.height; transferFormat = format
        }
        guard let destination = transferPixelBuffer else { return nil }
        let context: CIContext
        if let existing = ciContext { context = existing }
        else {
            context = CIContext(options: [.useSoftwareRenderer: false])
            ciContext = context
        }
        var image = CIImage(cvImageBuffer: source)
        if rotated { image = image.oriented(forExifOrientation: geometry.exif) }
        let extent = image.extent
        let scale = min(CGFloat(geometry.width) / extent.width, CGFloat(geometry.height) / extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (CGFloat(geometry.width) - extent.width * scale) / 2
        let dy = (CGFloat(geometry.height) - extent.height * scale) / 2
        context.render(scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy)), to: destination)
        return destination
    }

    // MARK: - Main app connection

    private func connect() {
        guard active else { return }
        let run = generation
        retryWork?.cancel(); retryWork = nil
        connection?.cancel()

        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let candidate = NWConnection(host: NWEndpoint.Host("127.0.0.1"),
                                     port: NWEndpoint.Port(integerLiteral: ScreenMirrorWire.port),
                                     using: parameters)
        connection = candidate
        commandBuffer.removeAll(keepingCapacity: true)
        candidate.stateUpdateHandler = { [weak self] state in
            guard let self, self.active, self.generation == run else { return }
            switch state {
            case .ready:
                self.receiveCommands(on: candidate, run: run)
            case .waiting, .failed:
                self.scheduleReconnect(run: run)
            case .cancelled:
                break
            default:
                break
            }
        }
        candidate.start(queue: DispatchQueue.global(qos: .userInitiated))
    }

    private func scheduleReconnect(run: UUID) {
        guard active, generation == run, retryWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.generation == run else { return }
            self.retryWork = nil
            self.connect()
        }
        retryWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func receiveCommands(on connection: NWConnection, run: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.active, self.generation == run, self.connection === connection else { return }
            if let data, !data.isEmpty {
                self.commandBuffer.append(data)
                while let end = self.commandBuffer.range(of: Data("\n".utf8)) {
                    let line = String(decoding: self.commandBuffer[..<end.lowerBound], as: UTF8.self)
                    self.commandBuffer.removeSubrange(..<end.upperBound)
                    if line == "KEYFRAME" {
                        self.stateLock.lock(); self.forceKeyframe = true; self.stateLock.unlock()
                    } else if line == "STOP" {
                        self.finishBroadcastWithError(NSError(
                            domain: "CarWithin.ScreenMirror", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "CarWithin 已停止屏幕镜像"]
                        ))
                        return
                    } else if let updated = ScreenMirrorWire.Settings.parse(line: line) {
                        self.stateLock.lock(); self.settings = updated; self.forceKeyframe = true; self.stateLock.unlock()
                    }
                }
            }
            if isComplete || error != nil {
                self.scheduleReconnect(run: run)
            } else {
                self.receiveCommands(on: connection, run: run)
            }
        }
    }

    // MARK: - VideoToolbox encoding

    private func invalidateSession() {
        if let compressionSession {
            VTCompressionSessionInvalidate(compressionSession)
        }
        compressionSession = nil
        sessionWidth = 0
        sessionHeight = 0
        sessionCodec = 0
        sessionFPS = 0
        sessionBitrate = 0
    }

    private func ensureSession(width: Int, height: Int, settings: ScreenMirrorWire.Settings) -> VTCompressionSession? {
        let pixels = Double(width * height)
        let bitrate = UInt32(min(20_000_000,
                                 max(1_000_000,
                                     Double(settings.bitrate) * (pixels / (1280.0 * 720.0))
                                        * (Double(settings.fps) / 30.0))))
        if let compressionSession, sessionWidth == width, sessionHeight == height,
           sessionCodec == settings.codec, sessionFPS == settings.fps, sessionBitrate == bitrate {
            return compressionSession
        }
        invalidateSession()
        let codecType: CMVideoCodecType = settings.codec == 2 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else { return nil }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: settings.fps))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: settings.fps * 2))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrate))
        VTCompressionSessionPrepareToEncodeFrames(created)
        compressionSession = created
        sessionWidth = width
        sessionHeight = height
        sessionCodec = settings.codec
        sessionFPS = settings.fps
        sessionBitrate = bitrate
        return created
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, exif: Int32,
                        presentationTimeStamp: CMTime, duration: CMTime,
                        settings: ScreenMirrorWire.Settings) {
        let geometry = geometry(for: pixelBuffer, exif: exif, settings: settings)
        guard let prepared = preparedPixelBuffer(pixelBuffer, geometry: geometry),
              let session = ensureSession(width: geometry.width, height: geometry.height, settings: settings) else { return }
        stateLock.lock()
        let force = forceKeyframe
        forceKeyframe = false
        stateLock.unlock()
        let properties: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil
        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: prepared,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handleEncoded(sampleBuffer, codec: settings.codec,
                               width: geometry.width, height: geometry.height)
        }
        if status != noErr { invalidateSession() }
    }

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer, codec: UInt8, width: Int, height: Int) {
        guard active, let connection, connection.state == .ready else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]]
        let isSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        var accessUnit = Data()

        if isSync {
            guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
                  description.parameterSets.count >= 2 else { return }
            for set in description.parameterSets {
                appendAnnexB(set as Data, to: &accessUnit)
            }
        }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer else { return }
        var offset = 0
        while offset + 4 <= length {
            var nalLength: UInt32 = 0
            memcpy(&nalLength, pointer.advanced(by: offset), 4)
            offset += 4
            let size = Int(nalLength.bigEndian)
            guard size > 0, offset + size <= length else { break }
            appendAnnexB(Data(bytes: pointer.advanced(by: offset), count: size), to: &accessUnit)
            offset += size
        }
        guard !accessUnit.isEmpty,
              let packet = ScreenMirrorWire.makeFrame(accessUnit: accessUnit, codec: codec,
                                                      keyframe: isSync, width: width, height: height) else { return }

        stateLock.lock()
        if pendingBytes > Self.maximumPendingBytes {
            stateLock.unlock()
            return
        }
        pendingBytes += packet.count
        stateLock.unlock()
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.stateLock.lock(); self.pendingBytes = max(0, self.pendingBytes - packet.count); self.stateLock.unlock()
            if error != nil { self.scheduleReconnect(run: self.generation) }
        })
    }

    private func appendAnnexB(_ nal: Data, to data: inout Data) {
        data.append(contentsOf: [0, 0, 0, 1])
        data.append(nal)
    }
}
