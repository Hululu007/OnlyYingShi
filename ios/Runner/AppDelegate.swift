import AVFoundation
import Flutter
import AVKit
import AVFoundation
import JavaScriptCore
import MediaPlayer
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var nativeEdrController: CupoNativeEdrController?
  private var playerControlsController: CupoPlayerControlsController?
  private var jsRuntimeController: CupoJsRuntimeController?
  private var updaterChannel: FlutterMethodChannel?
  var pipController: AVPictureInPictureController?
  var pipPlayer: AVPlayer?
  var pipLayer: AVPlayerLayer?
  private var nodeController: OnlyNodeController?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoNativeEdrPlugin") {
      let controller = CupoNativeEdrController(messenger: registrar.messenger())
      self.nativeEdrController = controller
      registrar.register(
        CupoNativeEdrViewFactory(controller: controller),
        withId: "com.onlyyingshix.player/native_edr_view"
      )
    }

    if let controlsRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoPlayerControlsPlugin") {
      self.playerControlsController = CupoPlayerControlsController(
        messenger: controlsRegistrar.messenger()
      )
    }

    if let jsRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoJsRuntimePlugin") {
      self.jsRuntimeController = CupoJsRuntimeController(
        messenger: jsRegistrar.messenger()
      )
    }

    if let nodeRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "OnlyNodePlugin") {
      self.nodeController = OnlyNodeController(messenger: nodeRegistrar.messenger())
    }

    if let updaterRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "CupoUpdaterPlugin") {
      let channel = FlutterMethodChannel(
        name: "com.onlyyingshi.onlyYingshi/updater",
        binaryMessenger: updaterRegistrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        if call.method == "openUrl",
           let args = call.arguments as? [String: Any],
           let raw = args["url"] as? String,
           let url = URL(string: raw) {
          DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
              result(ok)
            }
          }
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      self.updaterChannel = channel
    if let pipRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "OnlyPipPlugin") {
      let pipChannel = FlutterMethodChannel(name: "com.cupo.x/device", binaryMessenger: pipRegistrar.messenger())
      pipChannel.setMethodCallHandler { [weak self] call, result in
        guard call.method == "enterPictureInPicture" else { result(FlutterMethodNotImplemented); return }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let args = call.arguments as? [String: Any],
              let urlString = args["url"] as? String, let url = URL(string: urlString) else {
          result(false); return
        }
        var options: [String: Any] = [:]
        if let headers = args["headers"] as? [String: String], !headers.isEmpty {
          options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        let layer = AVPlayerLayer(player: player)
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        if let view = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController?.view {
          layer.frame.origin = CGPoint(x: view.bounds.width - 336, y: view.bounds.height - 196)
          view.layer.addSublayer(layer)
        }
        if let ms = args["positionMs"] as? NSNumber, ms.doubleValue > 0 {
          player.seek(to: CMTime(seconds: ms.doubleValue / 1000.0, preferredTimescale: 600))
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let pip = AVPictureInPictureController(playerLayer: layer)
        self?.pipController = pip
        self?.pipPlayer = player
        self?.pipLayer = layer
        player.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
          if pip?.isPictureInPicturePossible == true { pip?.startPictureInPicture() }
        }
        result(true)
      }
    }

    }
  }
}

private final class CupoNativeEdrPlayerView: UIView {
  let playerLayer = AVPlayerLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    playerLayer.videoGravity = .resizeAspect
    if #available(iOS 17.0, *) {
      playerLayer.wantsExtendedDynamicRangeContent = true
    }
    layer.addSublayer(playerLayer)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    playerLayer.frame = bounds
    CATransaction.commit()
  }
}

private final class CupoNativeEdrPlatformView: NSObject, FlutterPlatformView {
  private let containerView: CupoNativeEdrPlayerView

  init(frame: CGRect, controller: CupoNativeEdrController) {
    self.containerView = CupoNativeEdrPlayerView(frame: frame)
    super.init()
    controller.attach(layer: containerView.playerLayer)
  }

  func view() -> UIView {
    return containerView
  }
}

private final class CupoNativeEdrViewFactory: NSObject, FlutterPlatformViewFactory {
  private weak var controller: CupoNativeEdrController?

  init(controller: CupoNativeEdrController) {
    self.controller = controller
    super.init()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    return CupoNativeEdrPlatformView(frame: frame, controller: controller!)
  }
}

private final class CupoNativeEdrController: NSObject {
  private let channel: FlutterMethodChannel
  private let player = AVPlayer()
  private weak var attachedLayer: AVPlayerLayer?

  private var timeObserver: Any?
  private var statusObs: NSKeyValueObservation?
  private var bufferEmptyObs: NSKeyValueObservation?
  private var keepUpObs: NSKeyValueObservation?
  private var durationObs: NSKeyValueObservation?
  private var endObserver: NSObjectProtocol?
  private var failedObserver: NSObjectProtocol?

  private var targetSpeed: Float = 1.0
  private var isCompleted = false
  private var didEmitFailure = false
  private var currentGravity: AVLayerVideoGravity = .resizeAspect

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.onlyyingshix.player/native_edr_channel",
      binaryMessenger: messenger
    )
    super.init()
    player.automaticallyWaitsToMinimizeStalling = true
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  func attach(layer: AVPlayerLayer) {
    attachedLayer = layer
    layer.videoGravity = currentGravity
    layer.player = player
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "open":
      guard let urlStr = args?["url"] as? String, let url = URL(string: urlStr) else {
        result(FlutterError(code: "INVALID_URL", message: "Invalid stream URL", details: nil))
        return
      }
      let headers = (args?["headers"] as? [String: String]) ?? [:]
      let positionMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      let volume = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      let autoplay = (args?["autoplay"] as? Bool) ?? true
      open(
        url: url,
        headers: headers,
        positionMs: positionMs,
        speed: speed,
        volume: volume,
        autoplay: autoplay
      )
      result(nil)
    case "play":
      isCompleted = false
      player.rate = max(0.25, targetSpeed)
      emitState()
      result(nil)
    case "pause":
      player.pause()
      emitState()
      result(nil)
    case "seekTo":
      let ms = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
      let target = CMTime(value: max(0, ms), timescale: 1000)
      player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
        self?.emitState()
      }
      result(nil)
    case "setSpeed":
      let speed = (args?["speed"] as? NSNumber)?.floatValue ?? 1.0
      targetSpeed = max(0.25, min(4.0, speed))
      if player.timeControlStatus == .playing || player.rate > 0 {
        player.rate = targetSpeed
      }
      result(nil)
    case "setVolume":
      let vol = (args?["volume"] as? NSNumber)?.floatValue ?? 100.0
      player.volume = max(0.0, min(1.0, vol / 100.0))
      result(nil)
    case "setVideoGravity":
      let mode = (args?["mode"] as? String) ?? "fit"
      switch mode {
      case "cover":
        currentGravity = .resizeAspectFill
      case "fill":
        currentGravity = .resize
      default:
        currentGravity = .resizeAspect
      }
      attachedLayer?.videoGravity = currentGravity
      result(nil)
    case "dispose":
      teardownCurrentItem()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func open(
    url: URL,
    headers: [String: String],
    positionMs: Int64,
    speed: Float,
    volume: Float,
    autoplay: Bool
  ) {
    teardownCurrentItem()

    do {
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
      try AVAudioSession.sharedInstance().setActive(true)
    } catch {
      // Non-fatal audio session warning.
    }

    targetSpeed = max(0.25, min(4.0, speed))
    player.volume = max(0.0, min(1.0, volume / 100.0))
    isCompleted = false
    didEmitFailure = false

    let options: [String: Any]? = headers.isEmpty
      ? nil
      : ["AVURLAssetHTTPHeaderFieldsKey": headers]
    let asset = AVURLAsset(url: url, options: options)
    let item = AVPlayerItem(asset: asset)
    if #available(iOS 14.0, *) {
      item.appliesPerFrameHDRDisplayMetadata = true
    }

    attachedLayer?.player = player
    player.replaceCurrentItem(with: item)

    statusObs = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
      guard let self else { return }
      if observed.status == .readyToPlay {
        if positionMs > 0 {
          let target = CMTime(value: positionMs, timescale: 1000)
          self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            if autoplay {
              self.player.rate = self.targetSpeed
            }
            self.emitState()
          }
        } else if autoplay {
          self.player.rate = self.targetSpeed
        }
      } else if observed.status == .failed {
        self.didEmitFailure = true
      }
      self.emitState()
    }

    bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }
    durationObs = item.observe(\.duration, options: [.new]) { [weak self] _, _ in
      self?.emitState()
    }

    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.isCompleted = true
      self?.emitState()
    }

    failedObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: item,
      queue: .main
    ) { [weak self] _ in
      self?.didEmitFailure = true
      self?.emitState()
    }

    let interval = CMTime(seconds: 0.25, preferredTimescale: 1000)
    timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
      self?.emitState()
    }

    if autoplay {
      player.play()
    }
    emitState()
  }

  private func teardownCurrentItem() {
    if let obs = timeObserver {
      player.removeTimeObserver(obs)
      timeObserver = nil
    }
    statusObs?.invalidate()
    statusObs = nil
    bufferEmptyObs?.invalidate()
    bufferEmptyObs = nil
    keepUpObs?.invalidate()
    keepUpObs = nil
    durationObs?.invalidate()
    durationObs = nil
    if let endObs = endObserver {
      NotificationCenter.default.removeObserver(endObs)
      endObserver = nil
    }
    if let failObs = failedObserver {
      NotificationCenter.default.removeObserver(failObs)
      failedObserver = nil
    }
    player.pause()
    player.replaceCurrentItem(with: nil)
    isCompleted = false
    didEmitFailure = false
  }

  private func emitState() {
    let item = player.currentItem
    let currentSec = player.currentTime().seconds
    let posMs = (currentSec.isFinite && currentSec > 0) ? Int64(currentSec * 1000.0) : 0
    let durSec = item?.duration.seconds ?? 0
    let durMs = (durSec.isFinite && durSec > 0) ? Int64(durSec * 1000.0) : 0
    let isPlaying = (player.timeControlStatus == .playing) || (player.rate > 0 && !isCompleted)
    let isBuffering = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate) ||
      (item?.isPlaybackBufferEmpty ?? false && !(item?.isPlaybackLikelyToKeepUp ?? false))
    let failed = didEmitFailure || (item?.status == .failed)
    let errorMsg = item?.error?.localizedDescription ?? ""

    channel.invokeMethod("onState", arguments: [
      "isPlaying": isPlaying,
      "isBuffering": isBuffering,
      "positionMs": posMs,
      "durationMs": durMs,
      "failed": failed,
      "error": errorMsg,
      "completed": isCompleted,
    ])
  }

  deinit {
    teardownCurrentItem()
  }
}

private final class CupoPlayerControlsController: NSObject {
  private let channel: FlutterMethodChannel
  private var hiddenVolumeView: MPVolumeView?
  private var sessionActive = false
  private var savedSystemBrightness: CGFloat?
  private var sessionCustomBrightness: CGFloat?
  private var suspendedForInactive = false
  private var willResignObserver: NSObjectProtocol?
  private var didBecomeActiveObserver: NSObjectProtocol?

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.onlyyingshi.onlyYingshi/player_controls",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func activeWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
      return active
    }
    return scenes.first
  }

  private func activeScreen() -> UIScreen? {
    return activeWindowScene()?.screen
  }

  private func activeWindow() -> UIWindow? {
    guard let scene = activeWindowScene() else { return nil }
    return scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
  }

  private func installLifecycleObservers() {
    if willResignObserver == nil {
      willResignObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.willResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.handleWillResignActive()
      }
    }
    if didBecomeActiveObserver == nil {
      didBecomeActiveObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.handleDidBecomeActive()
      }
    }
  }

  private func removeLifecycleObservers() {
    if let obs = willResignObserver {
      NotificationCenter.default.removeObserver(obs)
      willResignObserver = nil
    }
    if let obs = didBecomeActiveObserver {
      NotificationCenter.default.removeObserver(obs)
      didBecomeActiveObserver = nil
    }
  }

  private func handleWillResignActive() {
    guard sessionActive, sessionCustomBrightness != nil, !suspendedForInactive else {
      return
    }
    suspendedForInactive = true
    if let baseline = savedSystemBrightness {
      activeScreen()?.brightness = baseline
    }
  }

  private func handleDidBecomeActive() {
    guard sessionActive else { return }
    if suspendedForInactive || sessionCustomBrightness == nil {
      // Capture fresh system brightness adjusted via Control Center while
      // backgrounded (both when suspended and before the first custom swipe);
      // Dart's resumed handler reads this updated value before optionally
      // re-applying the player's custom brightness.
      if let current = activeScreen()?.brightness {
        savedSystemBrightness = current
      }
      suspendedForInactive = false
    }
  }

  private func ensureHiddenVolumeView() -> MPVolumeView? {
    if let existing = hiddenVolumeView, existing.superview != nil {
      return existing
    }
    guard let window = activeWindow() else { return hiddenVolumeView }
    let volumeView = hiddenVolumeView ?? MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
    volumeView.alpha = 0.01
    volumeView.isHidden = false
    volumeView.isUserInteractionEnabled = false
    volumeView.clipsToBounds = true
    window.addSubview(volumeView)
    hiddenVolumeView = volumeView
    return volumeView
  }

  private func detachHiddenVolumeView() {
    hiddenVolumeView?.removeFromSuperview()
    hiddenVolumeView = nil
  }

  private func findVolumeSlider(in view: UIView) -> UISlider? {
    for subview in view.subviews {
      if let slider = subview as? UISlider {
        return slider
      }
      if let nested = findVolumeSlider(in: subview) {
        return nested
      }
    }
    return nil
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "beginSession":
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(nil)
          return
        }
        self.sessionActive = true
        self.suspendedForInactive = false
        self.savedSystemBrightness = self.activeScreen()?.brightness
        self.sessionCustomBrightness = nil
        self.installLifecycleObservers()
        _ = self.ensureHiddenVolumeView()
        result(nil)
      }
    case "setKeepScreenOn":
      let enabled = args?["enabled"] as? Bool ?? false
      DispatchQueue.main.async {
        UIApplication.shared.isIdleTimerDisabled = enabled
        result(nil)
      }
    case "endSession":
      DispatchQueue.main.async { [weak self] in
        UIApplication.shared.isIdleTimerDisabled = false
        guard let self else {
          result(nil)
          return
        }
        self.sessionActive = false
        self.suspendedForInactive = false
        self.savedSystemBrightness = nil
        self.sessionCustomBrightness = nil
        self.removeLifecycleObservers()
        self.detachHiddenVolumeView()
        result(nil)
      }
    case "getBrightness":
      DispatchQueue.main.async { [weak self] in
        guard let brightness = self?.activeScreen()?.brightness else {
          result(nil)
          return
        }
        result(max(0.0, min(1.0, Double(brightness))))
      }
    case "setBrightness":
      let raw = (args?["brightness"] as? NSNumber)?.doubleValue ?? 0.5
      let clamped = max(0.0, min(1.0, raw))
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(nil)
          return
        }
        if self.sessionCustomBrightness == nil {
          self.savedSystemBrightness = self.activeScreen()?.brightness
        }
        self.suspendedForInactive = false
        self.sessionCustomBrightness = CGFloat(clamped)
        self.activeScreen()?.brightness = CGFloat(clamped)
        result(nil)
      }
    case "resetBrightness":
      let restore = (args?["brightness"] as? NSNumber)?.doubleValue
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(nil)
          return
        }
        if !self.suspendedForInactive {
          if let value = restore {
            self.activeScreen()?.brightness = CGFloat(max(0.0, min(1.0, value)))
          } else if let saved = self.savedSystemBrightness {
            self.activeScreen()?.brightness = saved
          }
        }
        result(nil)
      }
    case "getVolume":
      DispatchQueue.main.async {
        let session = AVAudioSession.sharedInstance()
        do {
          try session.setActive(true)
        } catch {
          // Non-fatal on simulator or restricted audio contexts.
        }
        let vol = Double(session.outputVolume)
        result(max(0.0, min(1.0, vol)))
      }
    case "setVolume":
      let raw = (args?["volume"] as? NSNumber)?.doubleValue ?? 0.5
      let clamped = Float(max(0.0, min(1.0, raw)))
      DispatchQueue.main.async { [weak self] in
        guard let self, let volumeView = self.ensureHiddenVolumeView() else {
          result(nil)
          return
        }
        if let slider = self.findVolumeSlider(in: volumeView) {
          slider.setValue(clamped, animated: false)
          slider.sendActions(for: .valueChanged)
        }
        result(nil)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  deinit {
    let resignObs = willResignObserver
    let activeObs = didBecomeActiveObserver
    let view = hiddenVolumeView
    if let resignObs {
      NotificationCenter.default.removeObserver(resignObs)
    }
    if let activeObs {
      NotificationCenter.default.removeObserver(activeObs)
    }
    if Thread.isMainThread {
      view?.removeFromSuperview()
    } else if let view {
      DispatchQueue.main.async {
        view.removeFromSuperview()
      }
    }
  }
}

private final class CupoJsRuntimeController: NSObject {
  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "com.onlyyingshi.onlyYingshi.js_runtime")
  private var contexts: [String: JSContext] = [:]
  private var pendingCalls: [String: FlutterResult] = [:]
  private var timers: [Int32: DispatchWorkItem] = [:]
  private var timerSeq: Int32 = 1
  private var callSeq: Int64 = 1

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.onlyyingshi.onlyYingshi/js_runtime",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "isAvailable":
      result(true)

    case "createContext":
      let contextId = (args?["contextId"] as? String) ?? ""
      let prelude = (args?["prelude"] as? String) ?? ""
      let initialLocalJson = (args?["initialLocalJson"] as? String) ?? "{}"
      if contextId.isEmpty {
        result(FlutterError(code: "INVALID_ARGS", message: "contextId required", details: nil))
        return
      }
      queue.async { [weak self] in
        guard let self else { return }
        guard let ctx = JSContext() else {
          DispatchQueue.main.async {
            result(FlutterError(code: "JSC_INIT_FAILED", message: "Failed to create JSContext", details: nil))
          }
          return
        }
        ctx.exceptionHandler = { _, _ in }

        // setTimeout & clearTimeout polyfill for JSC
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int32 = { [weak self] fn, delayMs in
          guard let self else { return 0 }
          let tid = self.timerSeq
          self.timerSeq = (self.timerSeq == Int32.max) ? 1 : (self.timerSeq + 1)
          let delay = max(0.0, delayMs.isFinite ? delayMs : 0.0) / 1000.0
          let item = DispatchWorkItem { [weak self] in
            self?.timers.removeValue(forKey: tid)
            fn.call(withArguments: [])
          }
          self.timers[tid] = item
          self.queue.asyncAfter(deadline: .now() + delay, execute: item)
          return tid
        }
        ctx.setObject(setTimeoutBlock, forKeyedSubscript: "setTimeout" as NSString)

        let clearTimeoutBlock: @convention(block) (Int32) -> Void = { [weak self] tid in
          guard let self else { return }
          self.timers.removeValue(forKey: tid)?.cancel()
        }
        ctx.setObject(clearTimeoutBlock, forKeyedSubscript: "clearTimeout" as NSString)

        let nativeReqBlock: @convention(block) (String, String, String) -> Void = { [weak self, weak ctx] reqId, url, optsJson in
          guard let self else { return }
          DispatchQueue.main.async {
            self.channel.invokeMethod("hostReq", arguments: [
              "url": url,
              "optionsJson": optsJson,
            ]) { [weak self, weak ctx] resp in
              let respStr = (resp as? String) ?? "{\"code\":0,\"content\":\"\",\"headers\":{}}"
              self?.queue.async {
                ctx?.objectForKeyedSubscript("__cupoResolveReq")?.call(withArguments: [reqId, respStr])
              }
            }
          }
        }
        ctx.setObject(nativeReqBlock, forKeyedSubscript: "__cupoNativeReq" as NSString)

        let finishBlock: @convention(block) (String, String) -> Void = { [weak self] callId, payload in
          guard let self else { return }
          if let cb = self.pendingCalls.removeValue(forKey: callId) {
            DispatchQueue.main.async {
              cb(payload)
            }
          }
        }
        ctx.setObject(finishBlock, forKeyedSubscript: "__cupoFinish" as NSString)

        ctx.setObject(initialLocalJson, forKeyedSubscript: "__cupoInitLocalJson" as NSString)
        ctx.evaluateScript("try { globalThis.__cupoLocal = JSON.parse(__cupoInitLocalJson || '{}'); } catch (_) { globalThis.__cupoLocal = {}; }")
        ctx.evaluateScript(prelude)
        self.contexts[contextId] = ctx
        DispatchQueue.main.async {
          result(true)
        }
      }

    case "evalAsync":
      let contextId = (args?["contextId"] as? String) ?? ""
      let script = (args?["script"] as? String) ?? ""
      let timeoutMs = (args?["timeoutMs"] as? NSNumber)?.intValue ?? 25000
      queue.async { [weak self] in
        guard let self else { return }
        guard let ctx = self.contexts[contextId] else {
          DispatchQueue.main.async {
            result(FlutterError(code: "NO_CONTEXT", message: "JSContext not found: \(contextId)", details: nil))
          }
          return
        }
        let callId = "c_\(self.callSeq)"
        self.callSeq += 1
        self.pendingCalls[callId] = result

        self.queue.asyncAfter(deadline: .now() + .milliseconds(max(1000, timeoutMs))) { [weak self] in
          guard let self else { return }
          if let cb = self.pendingCalls.removeValue(forKey: callId) {
            let errPayload = "{\"ok\":false,\"error\":\"JS execution timed out\"}"
            DispatchQueue.main.async { cb(errPayload) }
          }
        }

        ctx.setObject(script, forKeyedSubscript: "__cupoPendingScript" as NSString)
        ctx.setObject(callId, forKeyedSubscript: "__cupoPendingCallId" as NSString)
        let runner = """
        (function() {
          var __cid = __cupoPendingCallId;
          var __src = __cupoPendingScript;
          try {
            var __fn = new Function(__src);
            globalThis.__cupoRunAsync(__cid, async function() {
              return await __fn();
            });
          } catch (e) {
            globalThis.__cupoFinish(__cid, JSON.stringify({
              ok: false,
              error: e && e.stack ? String(e.stack) : String(e)
            }));
          }
        })();
        """
        ctx.evaluateScript(runner)
      }

    case "disposeContext":
      let contextId = (args?["contextId"] as? String) ?? ""
      queue.async { [weak self] in
        self?.contexts.removeValue(forKey: contextId)
        DispatchQueue.main.async { result(nil) }
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}


// MARK: - Embedded Node (iOS)
//
// NodeMobile (digidem nodejs-mobile, same pinned version as Android
// libnode) runs IN-PROCESS: node_start blocks its thread forever and
// can be called only once per app process. Dart therefore boots the
// supervisor host_runner.js once (ONLY_SUPERVISOR=1) and hot-swaps
// bundles over its loopback control server; switching sources never
// restarts the app. startNode is idempotent and returns the
// supervisor control port; stopNode is a no-op success because the
// process cannot be stopped (bundle stop goes through the
// supervisor). Channel/method names match Android exactly so Dart
// shares MethodChannelNodeHost.
@_silgen_name("node_start")
private func only_node_start(_ argc: Int32, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

private final class OnlyNodeController: NSObject {
  private let channel: FlutterMethodChannel
  private let lock = NSLock()
  private var started = false
  private var controlPort: Int = 0
  private var pendingResults: [FlutterResult] = []

  init(messenger: FlutterBinaryMessenger) {
    self.channel = FlutterMethodChannel(
      name: "com.onlyyingshi.only_yingshi/node",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "startNode":
      let args = call.arguments as? [String: Any]
      let runnerPath = args?["bundlePath"] as? String ?? ""
      let dataDir = args?["dataDir"] as? String ?? ""
      startNode(runnerPath: runnerPath, dataDir: dataDir, result: result)
    case "stopNode":
      // In-process Node cannot stop; bundle teardown is the
      // supervisor's job. Report success so Dart state resets.
      result(nil)
    case "nodeAlive":
      lock.lock()
      let alive = started && controlPort > 0
      lock.unlock()
      result(alive)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startNode(runnerPath: String, dataDir: String, result: @escaping FlutterResult) {
    lock.lock()
    if controlPort > 0 {
      let port = controlPort
      lock.unlock()
      result(port)
      return
    }
    pendingResults.append(result)
    if started {
      lock.unlock()
      return
    }
    started = true
    lock.unlock()

    guard !runnerPath.isEmpty, !dataDir.isEmpty,
          FileManager.default.fileExists(atPath: runnerPath) else {
      finishPending(error: FlutterError(
        code: "NODE_RUNNER_MISSING",
        message: "host runner not found: \(runnerPath)",
        details: nil))
      return
    }

    let portFile = (dataDir as NSString).appendingPathComponent("control_port.txt")
    try? FileManager.default.removeItem(atPath: portFile)
    let tmpDir = NSTemporaryDirectory()
    // Environment is read once at Node bootstrap; set before start.
    setenv("ONLY_SUPERVISOR", "1", 1)
    setenv("ONLY_PORT_FILE", portFile, 1)
    setenv("ONLY_DATA_DIR", dataDir, 1)
    setenv("ONLY_ERROR_FILE", (dataDir as NSString).appendingPathComponent("node.log"), 1)
    setenv("HOME", dataDir, 1)
    setenv("TMPDIR", tmpDir, 1)
    setenv("NODE_COMPILE_CACHE", (tmpDir as NSString).appendingPathComponent("node-compile-cache"), 1)
    setenv("NODE_COMPILE_CACHE_PORTABLE", "1", 1)
    setenv("NODE_OPTIONS", "--max-old-space-size-percentage=50", 1)
    // CA bundle: Dart drops it beside each bundle; the supervisor
    // root copy (if present) covers TLS before any bundle loads.
    let caPath = (dataDir as NSString).appendingPathComponent("ca-certificates.crt")
    if FileManager.default.fileExists(atPath: caPath) {
      setenv("NODE_EXTRA_CA_CERTS", caPath, 1)
    }
    _ = FileManager.default.changeCurrentDirectoryPath(dataDir)

    let thread = Thread {
      var argv: [UnsafeMutablePointer<CChar>?] = [
        strdup("node"),
        strdup(runnerPath),
        nil,
      ]
      let code = only_node_start(2, &argv)
      // Node exiting means the supervisor died; surface it in the log
      // Dart already reads. It cannot be restarted in this process.
      let msg = "embedded node exited: \(code)\n"
      let logPath = (dataDir as NSString).appendingPathComponent("node.log")
      if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        handle.write(Data(msg.utf8))
        try? handle.close()
      }
    }
    thread.name = "OnlyEmbeddedNode"
    thread.stackSize = 8 * 1024 * 1024
    thread.start()

    // Poll for the supervisor control port (written only after the
    // control server is listening). Jitless V8 cold start can take a
    // few seconds on older phones; budget generously, fail loudly.
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let deadline = Date().addingTimeInterval(60)
      while Date() < deadline {
        if let text = try? String(contentsOfFile: portFile, encoding: .utf8),
           let port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           port > 0 {
          self?.finishPending(port: port)
          return
        }
        Thread.sleep(forTimeInterval: 0.1)
      }
      self?.finishPending(error: FlutterError(
        code: "NODE_START_TIMEOUT",
        message: "embedded Node supervisor did not report a control port; see node.log",
        details: nil))
    }
  }

  private func finishPending(port: Int) {
    lock.lock()
    controlPort = port
    let pending = pendingResults
    pendingResults = []
    lock.unlock()
    DispatchQueue.main.async {
      pending.forEach { $0(port) }
    }
  }

  private func finishPending(error: FlutterError) {
    lock.lock()
    // Allow a retry only if Node never actually started reporting;
    // a second node_start in one process is fatal, so keep `started`
    // latched once the thread launched. Runner-missing happens
    // before launch, so unlatch in that case via controlPort check.
    if controlPort == 0 && error.code == "NODE_RUNNER_MISSING" {
      started = false
    }
    let pending = pendingResults
    pendingResults = []
    lock.unlock()
    DispatchQueue.main.async {
      pending.forEach { $0(error) }
    }
  }
}
