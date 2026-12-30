import Foundation
import Network
import UIKit

#if !targetEnvironment(macCatalyst)
import ReplayKit

/// Owns the browser output server and the loopback link from the ReplayKit upload extension.
/// Screen mirror mode never starts NativeReceiver or a CarPlay session.
final class ScreenMirrorSession: NSObject, RPBroadcastActivityViewControllerDelegate {
    private let queue = DispatchQueue(label: "CarWithin.screen-mirror", qos: .userInitiated)
    private let output = VideoOutputServer()

    private var listener: NWListener?
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var generation = UUID()
    private var active = false
    private var browserOutputEnabled = false
    private var broadcastController: RPBroadcastController?
    private var broadcastSize: (width: Int, height: Int)?
    private var firstFrameSent = false
    private var settings = ScreenMirrorWire.Settings()

    /// Matches the ScreenMirror app extension's PRODUCT_BUNDLE_IDENTIFIER in Tools/generate_project.py.
    static var broadcastExtensionID: String? {
        Bundle.main.bundleIdentifier.map { $0 + ".ScreenMirror" }
    }

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onHTTPPort: ((UInt16?) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?

    func start(configuration: ReceiverConfiguration, settings: ScreenMirrorWire.Settings = ScreenMirrorWire.Settings()) {
        let run = UUID()
        active = true
        generation = run
        firstFrameSent = false
        broadcastSize = nil
        self.settings = settings
        browserOutputEnabled = configuration.videoOutputPort != nil
        configureOutput(configuration)
        startListener(run: run)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onState?(self.browserOutputEnabled
                ? CWL("等待 CarWithin 屏幕镜像扩展连接…")
                : CWL("等待 CarWithin 屏幕镜像扩展连接（浏览器输出已关闭）…"))
        }
    }

    /// Starts this app's own ReplayKit broadcast extension directly, without showing the
    /// "choose an app to broadcast from" list that contains other apps' extensions.
    func presentBroadcast(from presenter: UIViewController) {
        guard active else { return }
        guard let extensionID = Self.broadcastExtensionID else {
            onFailure?(CWL("无法确定屏幕镜像扩展的 Bundle ID。"))
            return
        }
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        picker.preferredExtension = extensionID
        picker.showsMicrophoneButton = false
        picker.alpha = 0.01
        presenter.view.addSubview(picker)
        if let button = Self.firstButton(in: picker) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active else { picker.removeFromSuperview(); return }
                button.sendActions(for: .touchUpInside)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { picker.removeFromSuperview() }
            }
        } else {
            picker.removeFromSuperview()
            presentPreferredActivity(from: presenter, extensionID: extensionID)
        }
    }

    private func presentPreferredActivity(from presenter: UIViewController, extensionID: String) {
        RPBroadcastActivityViewController.load(withPreferredExtension: extensionID) { [weak self] controller, error in
            guard let self else { return }
            DispatchQueue.main.async {
                guard self.active else { return }
                guard let controller, error == nil else {
                    self.onFailure?(CWL("无法打开系统录屏选择界面：{1}", [String(describing: error?.localizedDescription ?? "未知错误")]))
                    return
                }
                controller.delegate = self
                controller.modalPresentationStyle = .pageSheet
                presenter.present(controller, animated: true)
            }
        }
    }

    private static func firstButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton { return button }
            if let button = firstButton(in: subview) { return button }
        }
        return nil
    }

    func stop() {
        active = false
        generation = UUID()
        firstFrameSent = false
        browserOutputEnabled = false
        let controller = broadcastController
        broadcastController = nil
        if let connection {
            connection.send(content: Data("STOP\n".utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { connection.cancel() }
        }
        connection = nil
        listener?.cancel()
        listener = nil
        receiveBuffer.removeAll()
        output.stop()
        controller?.finishBroadcast(handler: { [weak self] _ in
            DispatchQueue.main.async { self?.onConnectionChanged?(false) }
        })
    }

    func requestKeyframe() {
        guard active, let connection else { return }
        connection.send(content: Data("KEYFRAME\n".utf8), completion: .contentProcessed { _ in })
    }

    private func configureOutput(_ configuration: ReceiverConfiguration) {
        output.onLog = { [weak self] message in
            DispatchQueue.main.async { self?.onLog?(message) }
        }
        output.onState = { [weak self] message in
            DispatchQueue.main.async { self?.onState?(message) }
        }
        output.onHTTPPort = onHTTPPort
        output.onKeyframeRequest = { [weak self] _ in self?.requestKeyframe() }
        // Browser touch cannot be injected into the system by public iOS APIs.
        output.onTouches = nil
        output.onControl = nil
        output.onDisplay = nil
        output.onStaleBrowserSource = nil
        output.onAirPlayReady = nil
        output.onStruggling = { [weak self] peer, reason in
            DispatchQueue.main.async {
                self?.onLog?(CWL("浏览器 {1} 持续卡顿（{2}），镜像模式不自动重启接收服务。",
                                 [String(describing: peer), String(describing: reason)]))
            }
        }
        guard browserOutputEnabled else {
            onHTTPPort?(nil)
            return
        }
        let fixedWidth = Int(settings.width), fixedHeight = Int(settings.height)
        let initialWidth = fixedWidth >= 320 ? fixedWidth : 1280
        let initialHeight = fixedHeight >= 320 ? fixedHeight : 720
        output.start(port: configuration.videoOutputPort ?? 9888,
                     securePort: configuration.secureVideoOutputPort,
                     width: initialWidth, height: initialHeight, fps: Int(settings.fps),
                     performance: configuration.browserPerformance,
                     showTouches: false, browserAudio: false,
                     sourceName: CWL("iOS 屏幕镜像"), touchEnabled: false)
    }

    private func startListener(run: UUID) {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        do {
            let candidate = try NWListener(using: parameters,
                                           on: NWEndpoint.Port(integerLiteral: ScreenMirrorWire.port))
            listener = candidate
            candidate.stateUpdateHandler = { [weak self] state in
                guard let self, self.active, self.generation == run, self.listener === candidate else { return }
                if case .failed(let error) = state {
                    self.onFailure?(CWL("录屏扩展通道启动失败：{1}", [String(describing: error.localizedDescription)]))
                }
            }
            candidate.newConnectionHandler = { [weak self] newConnection in
                guard let self, self.active, self.generation == run else { newConnection.cancel(); return }
                self.queue.async { self.accept(newConnection, run: run) }
            }
            candidate.start(queue: queue)
        } catch {
            onFailure?(CWL("录屏扩展通道启动失败：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    private func accept(_ newConnection: NWConnection, run: UUID) {
        connection?.cancel()
        connection = newConnection
        receiveBuffer.removeAll(keepingCapacity: true)
        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self, self.active, self.generation == run, self.connection === newConnection else { return }
            switch state {
            case .ready:
                self.onLog?(CWL("屏幕镜像扩展已连接（{1}）", [String(describing: newConnection.endpoint)]))
                newConnection.send(content: Data(self.settings.commandLine.utf8), completion: .contentProcessed { _ in })
                DispatchQueue.main.async { self.onConnectionChanged?(true) }
                self.receiveFrames(on: newConnection, run: run)
            case .failed, .cancelled:
                self.connection = nil
                DispatchQueue.main.async { self.onConnectionChanged?(false) }
            default:
                break
            }
        }
        newConnection.start(queue: queue)
    }

    private func receiveFrames(on connection: NWConnection, run: UUID) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 17) { [weak self] data, _, isComplete, error in
            guard let self, self.active, self.generation == run, self.connection === connection else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                for frame in ScreenMirrorWire.parseFrames(from: &self.receiveBuffer) {
                    self.handle(frame)
                }
            }
            if isComplete || error != nil {
                self.connection = nil
                self.onLog?(CWL("屏幕镜像扩展已断开：{1}", [String(describing: error?.localizedDescription ?? "连接结束")]))
                DispatchQueue.main.async { self.onConnectionChanged?(false) }
            } else {
                self.receiveFrames(on: connection, run: run)
            }
        }
    }

    private func handle(_ frame: ScreenMirrorWire.Frame) {
        guard active, frame.width > 0, frame.height > 0 else { return }
        if !firstFrameSent {
            firstFrameSent = true
            DispatchQueue.main.async { [weak self] in self?.onFirstFrame?() }
        }
        guard browserOutputEnabled else { return }
        let codec: VideoCodec = frame.codec == 2 ? .h265 : .h264
        if broadcastSize?.width != frame.width || broadcastSize?.height != frame.height {
            broadcastSize = (frame.width, frame.height)
            output.reconfigure(width: frame.width, height: frame.height, fps: Int(settings.fps), codec: codec,
                               reason: CWL("屏幕镜像画面尺寸 {1}×{2}", [String(describing: frame.width), String(describing: frame.height)]))
        }
        output.append(frame.accessUnit, codec: codec)
    }

    func broadcastActivityViewController(
        _ broadcastActivityViewController: RPBroadcastActivityViewController,
        didFinishWith broadcastController: RPBroadcastController?,
        error: Error?
    ) {
        broadcastActivityViewController.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            guard self.active, error == nil, let broadcastController else {
                self.onFailure?(CWL("未开启系统屏幕录制：{1}",
                                    [String(describing: error?.localizedDescription ?? CWL("已取消"))]))
                return
            }
            self.broadcastController = broadcastController
            broadcastController.startBroadcast { [weak self] startError in
                guard let self else { return }
                if let startError {
                    self.onFailure?(CWL("系统屏幕录制启动失败：{1}", [String(describing: startError.localizedDescription)]))
                } else {
                    self.onLog?(CWL("系统屏幕录制已启动，等待首个画面"))
                }
            }
        }
    }
}
#else
/// Catalyst builds keep the same API surface; ReplayKit screen mirroring is iOS-only.
final class ScreenMirrorSession {
    static var broadcastExtensionID: String? { nil }
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onHTTPPort: ((UInt16?) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onConnectionChanged: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    func start(configuration: ReceiverConfiguration, settings: ScreenMirrorWire.Settings = ScreenMirrorWire.Settings()) {
        onFailure?(CWL("iOS 屏幕镜像仅支持 iPhone / iPad。"))
    }
    func presentBroadcast(from presenter: UIViewController) {}
    func stop() {}
    func requestKeyframe() {}
}
#endif
