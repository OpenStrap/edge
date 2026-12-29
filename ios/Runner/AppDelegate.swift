import Flutter
import UIKit
import AudioToolbox
import AVFoundation
import BackgroundTasks
import CallKit
import CoreMotion
#if canImport(FoundationModels)
import FoundationModels
#endif

@main
@objc class AppDelegate: FlutterAppDelegate {
  // One isolate keeps the UI, background wakes, and Shortcuts under the same BLE ownership gate.
  lazy var sharedEngine: FlutterEngine = {
    let engine = FlutterEngine(name: "openstrap", project: nil, allowHeadlessExecution: true)
    engine.run()
    registerEngine(engine)
    return engine
  }()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // CoreBluetooth state restoration — must be created here (early) so iOS can relaunch
    // us with willRestoreState when the band reappears. Wakes the app → headless sync.
    BleRestoreManager.shared.start(launchOptions: launchOptions)

    // BGTaskScheduler registration MUST happen before didFinishLaunching returns.
    // The channel wiring (messenger) happens in registerEngine below;
    // here we only register the identifier with the OS so it survives to that point.
    // schedule() is called after the channel is wired so Dart is ready to handle the task.
    // Main queue, not nil: nil runs the handler on a background queue, and the
    // handler calls invokeMethod, which Flutter requires on the platform thread.
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: BackgroundTaskManager.taskIdentifier,
      using: DispatchQueue.main
    ) { task in
      guard let processingTask = task as? BGProcessingTask else {
        task.setTaskCompleted(success: false)
        return
      }
      BackgroundTaskManager.handleTask(processingTask)
    }
    // Light sync-only BGAppRefreshTask — separate identifier + budget from the
    // processing task above; also registered BEFORE didFinishLaunching returns.
    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: BackgroundTaskManager.refreshTaskIdentifier,
      using: DispatchQueue.main
    ) { task in
      guard let refreshTask = task as? BGAppRefreshTask else {
        task.setTaskCompleted(success: false)
        return
      }
      BackgroundTaskManager.handleRefreshTask(refreshTask)
    }

    // Apple Watch companion: activate the WCSession so the watch can receive
    // today's metrics (mirrored from the App Group snapshot). No-op without a
    // paired watch. See WatchBridge.swift.
    WatchBridge.shared.activate()

    _ = sharedEngine
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func registerEngine(_ registry: FlutterPluginRegistry) {
    GeneratedPluginRegistrant.register(with: registry)
    // Live Activity MethodChannel (start/update/end the workout activity).
    // LiveActivityBridge lives in LiveActivityBridge.swift (Runner target).
    if let registrar = registry.registrar(forPlugin: "LiveActivityBridge") {
      LiveActivityBridge.register(messenger: registrar.messenger())
    }
    // Breathing-session Live Activity — separate channel/attributes type from
    // the workout one (BreathingLiveActivityBridge.swift, Runner target).
    if let registrar = registry.registrar(forPlugin: "BreathingLiveActivityBridge") {
      BreathingLiveActivityBridge.register(messenger: registrar.messenger())
    }
    // BLE-restore channel: native wake (band reconnected) → Dart headless sync.
    if let registrar = registry.registrar(forPlugin: "BleRestoreManager") {
      BleRestoreManager.shared.attach(messenger: registrar.messenger())
    }
    // Band-gesture actions channel (double-tap → play/pause, skip, ring phone).
    if let registrar = registry.registrar(forPlugin: "ActionBridge") {
      ActionBridge.register(messenger: registrar.messenger())
    }
    // Incoming-call state → Dart, which buzzes the band (lib/notify/call_buzzer.dart).
    if let registrar = registry.registrar(forPlugin: "CallMonitorBridge") {
      CallMonitorBridge.shared.attach(messenger: registrar.messenger())
    }
    // AccessorySetupKit pairing bridge (iOS 18+). The ASK picker provisions the WHOOP so
    // iOS 26 keeps the app eligible for background relaunch (TN3115). No-op pre-iOS 18.
    if let registrar = registry.registrar(forPlugin: "AccessorySetup") {
      AccessorySetup.register(messenger: registrar.messenger())
    }
    // Home-screen icon switching (setAlternateIconName). iOS only — see the
    // bridge below for the system-alert cost it carries.
    // Apple's on-device model (Foundation Models) for the AI features.
    if let registrar = registry.registrar(forPlugin: "AppleIntelligenceBridge") {
      AppleIntelligenceBridge.register(messenger: registrar.messenger())
    }
    if let registrar = registry.registrar(forPlugin: "AppIconBridge") {
      AppIconBridge.register(messenger: registrar.messenger())
    }
    // Build-time iOS configuration exposed to Dart without requiring --dart-define.
    if let registrar = registry.registrar(forPlugin: "ConfigBridge") {
      ConfigBridge.register(messenger: registrar.messenger())
    }
    // Free space on the volume holding the database, for "Compact database".
    if let registrar = registry.registrar(forPlugin: "StorageBridge") {
      StorageBridge.register(messenger: registrar.messenger())
    }
    // The phone's OWN step count (CMPedometer), not HealthKit's multi-writer
    // aggregate. See lib/health/phone_pedometer.dart.
    if let registrar = registry.registrar(forPlugin: "PedometerBridge") {
      PedometerBridge.register(messenger: registrar.messenger())
    }
    // HKWorkoutRoute → Dart. Coordinates only; the `health` plugin still reads
    // the workouts themselves. See lib/health/health_workout_import.dart.
    if let registrar = registry.registrar(forPlugin: "HealthRouteBridge") {
      HealthRouteBridge.register(messenger: registrar.messenger())
    }
    // HealthKit sleep replace (inBed + Core/Deep/REM). See HealthKitSleepWriter.swift.
    if let registrar = registry.registrar(forPlugin: "HealthKitSleepWriter") {
      HealthKitSleepWriter.register(messenger: registrar.messenger())
    }
    // HealthKit minute heart-rate batch save. See HealthKitHeartRateWriter.swift.
    if let registrar = registry.registrar(forPlugin: "HealthKitHeartRateWriter") {
      HealthKitHeartRateWriter.register(messenger: registrar.messenger())
    }
    // HealthKit RMSSD replace (iOS 27+). See HealthKitRmssdWriter.swift.
    if let registrar = registry.registrar(forPlugin: "HealthKitRmssdWriter") {
      HealthKitRmssdWriter.register(messenger: registrar.messenger())
    }
    // Per-type WRITE authorization status → Dart. See HealthAuthBridge.swift.
    if let registrar = registry.registrar(forPlugin: "HealthAuthBridge") {
      HealthAuthBridge.register(messenger: registrar.messenger())
    }
    if let registrar = registry.registrar(forPlugin: "ShortcutSyncBridge") {
      ShortcutSyncBridge.shared.attach(messenger: registrar.messenger())
    }
    // BGTask channel: Dart handler for opportunistic headless sync + heavy derivation.
    if let registrar = registry.registrar(forPlugin: "BackgroundTaskManager") {
      BackgroundTaskManager.wireChannel(messenger: registrar.messenger())
      // Now that the channel is wired, submit the first task requests
      // (heavy processing + light sync-only refresh).
      BackgroundTaskManager.schedule()
      BackgroundTaskManager.scheduleRefresh()
    }
  }
}

enum StorageBridge {
  private static let channelName = "openstrap/storage"

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "freeBytes":
        // Bytes a write can actually use. The "important usage" figure counts
        // purgeable space iOS frees on demand, which is what a VACUUM sees.
        let path = (call.arguments as? [String: Any])?["path"] as? String
          ?? NSHomeDirectory()
        let url = URL(fileURLWithPath: path)
        do {
          let values = try url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
          if let bytes = values.volumeAvailableCapacityForImportantUsage {
            result(NSNumber(value: bytes))
            return
          }
          let attrs = try FileManager.default.attributesOfFileSystem(forPath: path)
          result(attrs[.systemFreeSize] as? NSNumber)
        } catch {
          result(nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

enum ConfigBridge {
  private static let channelName = "openstrap/ios_config"

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "appGroupIdentifier":
        result(Bundle.main.object(forInfoDictionaryKey: "OpenStrapAppGroupIdentifier") as? String ?? "")
      case "syncWatch":
        // Dart calls this right after writing the widget snapshot; mirror it to
        // the paired Apple Watch. Best-effort, never fails the Dart caller.
        WatchBridge.shared.pushCurrentState()
        result(true)
      case "keepAwake":
        // Hold the display awake for a live workout, the way every run/ride app
        // does. Scoped strictly to the session: Dart clears it on finish, and
        // iOS drops it anyway if the app is terminated, so it cannot leak into
        // a permanently-awake screen.
        let args = call.arguments as? [String: Any] ?? [:]
        let on = args["on"] as? Bool ?? false
        UIApplication.shared.isIdleTimerDisabled = on
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// The iPhone's own pedometer. This is the motion coprocessor's count — the same one
// HealthKit republishes as the iPhone's contribution to step count, minus every OTHER
// writer in the store. Requires NSMotionUsageDescription in Info.plist: without it the
// first call CRASHES the app (Apple's words), which is why the plist edit ships with
// this file, not after it.
enum PedometerBridge {
  private static let channelName = "openstrap/phone_steps"
  private static let pedometer = CMPedometer()

  /// Apple: "Only the past seven days worth of data is stored and available for you to
  /// retrieve. Specifying a start date that is more than seven days in the past returns
  /// only the available data." A too-old range therefore UNDER-REPORTS SILENTLY rather
  /// than erroring — the one failure this whole file exists to refuse. An hour taken
  /// from the last (safety) hour of the window is answered "not covered", never short.
  private static let cacheWindow: TimeInterval = 7 * 24 * 60 * 60 - 60 * 60

  /// Mirrors PhonePedometer.intervalNotCovered on the Dart side: we hold no record of
  /// this interval. NOT a failure, NOT a zero.
  private static let notCovered = -1

  /// `notDetermined` is not a no — the first query is what raises the prompt.
  private static var denied: Bool {
    switch CMPedometer.authorizationStatus() {
    case .denied, .restricted: return true
    default: return false
    }
  }

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "available":
        result(CMPedometer.isStepCountingAvailable())

      case "authorized":
        result(CMPedometer.isStepCountingAvailable() && !denied)

      case "stop":
        // Nothing to stop and nothing to forget: CMPedometer is query-only, so iOS
        // keeps no store of ours to accumulate into. Android's does — see
        // PhoneStepCounter.stopAndForget. Handled rather than left unimplemented so
        // the Dart caller does not have to know which platform it is on.
        result(nil)

      case "requestPermission":
        // CoreMotion has NO explicit request API — the system prompt is raised by the
        // first query, and until one is issued the app does not appear under Settings ›
        // Privacy & Security › Motion & Fitness at all. So arming IS a query.
        guard CMPedometer.isStepCountingAvailable() else {
          result(false)
          return
        }
        let now = Date()
        pedometer.queryPedometerData(from: now.addingTimeInterval(-60), to: now) { _, error in
          DispatchQueue.main.async {
            result(error == nil && !denied)
          }
        }

      case "stepsInInterval":
        let args = call.arguments as? [String: Any] ?? [:]
        guard let fromMs = args["fromMs"] as? Int, let toMs = args["toMs"] as? Int else {
          result(nil)
          return
        }
        guard CMPedometer.isStepCountingAvailable(), !denied else {
          result(nil) // unavailable or refused — unknown, and the day is abandoned
          return
        }
        let from = Date(timeIntervalSince1970: Double(fromMs) / 1000)
        let to = Date(timeIntervalSince1970: Double(toMs) / 1000)
        guard to > from else {
          result(0)
          return
        }
        guard from >= Date().addingTimeInterval(-cacheWindow) else {
          result(notCovered)
          return
        }
        pedometer.queryPedometerData(from: from, to: to) { data, error in
          DispatchQueue.main.async {
            guard let data = data, error == nil else {
              result(nil)
              return
            }
            result(data.numberOfSteps.intValue)
          }
        }

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

// Band-gesture actions on iOS. Media control is deliberately NOT offered: iOS has no
// public API to control a third-party player (Spotify et al.) — only Apple Music via
// systemMusicPlayer — so advertising it would be misleading. The only sanctioned
// no-risk action here today is "ring my phone" (repeating beep + vibrate). System
// volume and call control aren't possible from a sandboxed iOS app and are omitted.
enum ActionBridge {
  private static let channelName = "openstrap/device_actions"

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "capabilities":
        result(["ring_phone", "torch"])
      case "perform":
        let args = call.arguments as? [String: Any] ?? [:]
        result(perform(args["action"] as? String ?? ""))
      case "release_audio_session":
        // Voice cues: audioplayers leaves the session active after a clip, which
        // keeps other apps ducked. Not while the ring-my-phone beep owns it.
        if ringEngine == nil {
          try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func perform(_ action: String) -> Bool {
    switch action {
    case "ring_phone":
      AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
      return ring()
    case "torch":
      // Torch via AVCaptureDevice — toggling it does NOT start a capture session, so
      // it needs no camera authorization / NSCameraUsageDescription. (Verifeid on device.)
      guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
        return false
      }
      do {
        try device.lockForConfiguration()
        device.torchMode = device.isTorchActive ? .off : .on
        device.unlockForConfiguration()
        return true
      } catch {
        return false
      }
    default:
      return false
    }
  }

  // A system sound is one short tone and the silent switch mutes it, which is the
  // usual state of a lost phone. So: a .playback session (not muted by the switch)
  // and a beep that repeats for ~20 s. Returns false when audio couldn't start
  // (e.g. iOS refusing playback from the background) instead of claiming success.
  private static var ringEngine: AVAudioEngine?

  private static func ring() -> Bool {
    // a second gesture while it's ringing silences it, like android
    if let active = ringEngine {
      active.stop()
      ringEngine = nil
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      return true
    }
    let session = AVAudioSession.sharedInstance()
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let rate = 44_100.0
    guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
          let beep = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)) else {
      return false
    }
    // 1 s cycle: 0.5 s of 2.8 kHz tone, 0.5 s silence.
    beep.frameLength = beep.frameCapacity
    let samples = beep.floatChannelData![0]
    for i in 0..<Int(rate) {
      samples[i] = i < Int(rate / 2) ? Float(sin(2 * Double.pi * 2_800 * Double(i) / rate)) : 0
    }
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    do {
      try session.setCategory(.playback, options: [])
      try session.setActive(true)
      try engine.start()
    } catch {
      engine.stop()
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      return false
    }
    for n in 0..<20 {
      player.scheduleBuffer(beep, completionHandler: n == 19 ? {
        DispatchQueue.main.async {
          guard ringEngine === engine else { return }
          engine.stop()
          ringEngine = nil
          try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
      } : nil)
    }
    player.play()
    ringEngine = engine
    return true
  }
}

/// Switching the home-screen icon.
///
/// `setAlternateIconName` is the only public way to do this, and it comes with
/// a cost the UI has to be honest about: iOS puts up its own "You have changed
/// the icon for OpenStrap" alert on every change, and there is no way to
/// suppress it. The icons themselves are compiled into the asset catalog
/// (AppIcon / AppIconBW) and named by ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES
/// in the Runner target — nothing here can invent one that was not built in.
///
/// `available` is asked rather than assumed: alternate icons are refused on some
/// managed/enterprise configurations, and a settings row that cannot work should
/// not be drawn.
enum AppIconBridge {
  private static let channelName = "openstrap/app_icon"

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "available":
        result(UIApplication.shared.supportsAlternateIcons)
      case "current":
        // nil means the primary icon. iOS owns this state — nothing is mirrored
        // into prefs, so the app can never disagree with the home screen.
        result(UIApplication.shared.alternateIconName)
      case "set":
        guard UIApplication.shared.supportsAlternateIcons else {
          result(false)
          return
        }
        let name = (call.arguments as? [String: Any])?["name"] as? String
        UIApplication.shared.setAlternateIconName(name) { error in
          if let error = error {
            NSLog("[app_icon] setAlternateIconName(\(name ?? "nil")) failed: \(error)")
          }
          result(error == nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}


/// Apple's on-device language model (Foundation Models, iOS 26+), for the
/// coach, briefings and journal when "Apple on-device" is chosen. No key, no
/// network: the prompt and the answer never leave the phone.
///
/// `status` → "available" | "notEnabled" | "notReady" | "deviceNotEligible" |
/// "unsupportedOS". `respond` takes {instructions, prompt, temperature} and
/// returns the text, or a FlutterError whose CODE names the failure
/// ("notEnabled", "notReady", "deviceNotEligible", "unsupported", "tooLong",
/// "declined", "timeout", "failed"); the Dart side turns the code into
/// translated text, and the message is only a detail for logs.
enum AppleIntelligenceBridge {
  private static let channelName = "openstrap/apple_ai"

  /// A stalled generation must not leave the Dart call waiting forever.
  private static let respondTimeoutSeconds: Double = 60

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "status":
        result(status())
      case "respond":
        let args = call.arguments as? [String: Any] ?? [:]
        let instructions = args["instructions"] as? String ?? ""
        let prompt = args["prompt"] as? String ?? ""
        let temperature = args["temperature"] as? Double
        let reply = ReplyOnce(result)
        let work = Task {
          let out = await respond(instructions: instructions, prompt: prompt,
                                  temperature: temperature)
          DispatchQueue.main.async { _ = reply.send(out) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + respondTimeoutSeconds) {
          if reply.send(.failure(code: "timeout", detail: "no answer in \(Int(respondTimeoutSeconds)) s")) {
            work.cancel()
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  enum Outcome { case success(String), failure(code: String, detail: String) }

  /// Delivers the first outcome only: the answer or the timeout, whichever
  /// comes first. Used on the main queue only, so it needs no lock.
  final class ReplyOnce {
    private var result: FlutterResult?
    init(_ result: @escaping FlutterResult) { self.result = result }

    /// False when an outcome was already delivered.
    func send(_ outcome: Outcome) -> Bool {
      guard let r = result else { return false }
      result = nil
      switch outcome {
      case .success(let text): r(text)
      case .failure(let code, let detail):
        r(FlutterError(code: code, message: detail, details: nil))
      }
      return true
    }
  }

  static func status() -> String {
    #if canImport(FoundationModels)
    if #available(iOS 26.0, *) {
      switch SystemLanguageModel.default.availability {
      case .available:
        return "available"
      case .unavailable(.appleIntelligenceNotEnabled):
        return "notEnabled"
      case .unavailable(.modelNotReady):
        return "notReady"
      case .unavailable(.deviceNotEligible):
        return "deviceNotEligible"
      default:
        return "unavailable"
      }
    }
    #endif
    return "unsupportedOS"
  }

  static func respond(instructions: String, prompt: String,
                      temperature: Double?) async -> Outcome {
    #if canImport(FoundationModels)
    if #available(iOS 26.0, *) {
      let state = status()
      guard state == "available" else {
        return .failure(code: unavailableCode(state), detail: state)
      }
      do {
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(temperature: temperature)
        let response = try await session.respond(to: prompt, options: options)
        return .success(response.content)
      } catch let error as LanguageModelSession.GenerationError {
        switch error {
        case .exceededContextWindowSize:
          return .failure(code: "tooLong", detail: error.localizedDescription)
        case .guardrailViolation:
          return .failure(code: "declined", detail: error.localizedDescription)
        default:
          return .failure(code: "failed", detail: error.localizedDescription)
        }
      } catch {
        return .failure(code: "failed", detail: error.localizedDescription)
      }
    }
    #endif
    return .failure(code: "unsupported", detail: "unsupportedOS")
  }

  static func unavailableCode(_ state: String) -> String {
    switch state {
    case "notEnabled", "notReady", "deviceNotEligible":
      return state
    default:
      return "unsupported"
    }
  }
}

/// Reports only THAT a call is ringing, never the number, caller or app.
final class CallMonitorBridge: NSObject, CXCallObserverDelegate {
  static let shared = CallMonitorBridge()
  private var channel: FlutterMethodChannel?
  private var observer: CXCallObserver?
  private var task: UIBackgroundTaskIdentifier = .invalid

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "openstrap/call_monitor", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "start":
        if self.observer == nil {
          let observer = CXCallObserver()
          observer.setDelegate(self, queue: .main)
          self.observer = observer
        }
        result(nil)
      case "stop":
        self.observer = nil
        self.endTask()
        result(nil)
      case "isRinging":
        result(self.refresh())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
    channel?.invokeMethod("ringing", arguments: refresh())
  }

  /// Current ringing state. Holds a background task while it rings so the
  /// repeat timer keeps running with the phone locked.
  private func refresh() -> Bool {
    let ringing = observer?.calls.contains {
      !$0.isOutgoing && !$0.hasConnected && !$0.hasEnded
    } ?? false
    if !ringing {
      endTask()
    } else if task == .invalid {
      task = UIApplication.shared.beginBackgroundTask(withName: "call-buzz") { [weak self] in
        self?.endTask()
      }
    }
    return ringing
  }

  private func endTask() {
    guard task != .invalid else { return }
    UIApplication.shared.endBackgroundTask(task)
    task = .invalid
  }
}
