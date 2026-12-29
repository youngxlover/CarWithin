import ReplayKit
import Network
import VideoToolbox
import Foundation

/// ReplayKit broadcast extension for CarWithin's iOS screen mirror mode.
///
/// Captures the whole system screen, encodes H.264 with VideoToolbox, and hands complete
/// Annex-B access units to the main app over loopback TCP. No CarPlay entitlement, MFi
/// identity, or App Group is required.
final class SampleHandler: RPBroadcastSampleHandler {
    private static let targetFPS = 30
    private static let maximumPendingBytes = 12 * 1024 * 1024

    private let encodingQueue = DispatchQueue(label: "CarWithin.ScreenMirror.encoder", qos: .userInitiated)
    private let stateLock = NSLock()

    private var connection: NWConnection?
    private var commandBuffer = Data()
    private var compressionSession: VTCompressionSession?
    private var sessionWidth = 0
    private var sessionHeight = 0
    private var lastPresentationSeconds: Double = -1
    private var forceKeyframe = false
    private var pendingBytes = 0
    private var active = false
    private var generation = UUID()
    private var retryWork: DispatchWorkItem?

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
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, active,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let presentation = CMTimeGetSeconds(sampleBuffer.presentationTimeStamp)
        if presentation.isFinite, presentation >= 0 {
            if lastPresentationSeconds >= 0,
               presentation - lastPresentationSeconds < 1.0 / Double(Self.targetFPS) - 0.003 {
                return
            }
            lastPresentationSeconds = presentation
        }
        encodingQueue.sync {
            guard active else { return }
            encode(imageBuffer, presentationTimeStamp: sampleBuffer.presentationTimeStamp,
                    duration: sampleBuffer.duration)
        }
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
    }

    private func ensureSession(width: Int, height: Int) -> VTCompressionSession? {
        if let compressionSession, sessionWidth == width, sessionHeight == height {
            return compressionSession
        }
        invalidateSession()
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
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
                             value: NSNumber(value: Self.targetFPS))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: Self.targetFPS * 2))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: 6_000_000))
        VTCompressionSessionPrepareToEncodeFrames(created)
        compressionSession = created
        sessionWidth = width
        sessionHeight = height
        return created
    }

    private func encode(_ pixelBuffer: CVPixelBuffer,
                        presentationTimeStamp: CMTime,
                        duration: CMTime) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let session = ensureSession(width: width, height: height) else { return }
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
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handleEncoded(sampleBuffer, width: width, height: height)
        }
        if status != noErr { invalidateSession() }
    }

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer, width: Int, height: Int) {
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
              let packet = ScreenMirrorWire.makeFrame(accessUnit: accessUnit, codec: 1,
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
