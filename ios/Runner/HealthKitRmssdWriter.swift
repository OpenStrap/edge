import Flutter
import HealthKit

// HealthKit RMSSD replace (iOS 27+). One channel call deletes OUR
// heart-rate-variability RMSSD samples in the day's window, then writes the
// night's RMSSD as one sample.
//
// iOS 27 added `HKQuantityTypeIdentifierHeartRateVariabilityRMSSD` (ms,
// discrete). Before it, SDNN was HealthKit's only HRV type, so the nightly
// RMSSD that Health Connect gets never reached Apple Health (#599). The
// `health` plugin maps RMSSD to Health Connect only, so this file writes it
// natively. The SDNN sample the plugin writes is unchanged.
//
// The identifier is built from its raw string, not the SDK symbol: the symbol
// exists only in the iOS 27 SDK, and this file must still compile on older
// Xcode. Below iOS 27 the type lookup returns nil and every call answers
// "unsupported".
//
// Results are strings, not a bool: "unsupported" (iOS < 27, no store) and
// "notAuthorized" (the user has not allowed this type) are not export
// failures. Dart must not hold a day back for a grant the user never gave.

enum HealthKitRmssdWriter {
  private static let channelName = "openstrap/healthkit_rmssd"
  private static let store = HKHealthStore()
  private static let queue = DispatchQueue(label: "wtf.openstrap.healthkit.rmssd")
  private static let identifier = HKQuantityTypeIdentifier(
    rawValue: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"
  )

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "status":
        guard let type = rmssdType() else {
          result("unsupported")
          return
        }
        result(statusString(store.authorizationStatus(for: type)))
      case "requestAuthorization":
        guard let type = rmssdType() else {
          result("unsupported")
          return
        }
        // Shows the HealthKit sheet only while the type is undecided; an
        // answered allow/deny is never re-prompted. Call from a user gesture.
        store.requestAuthorization(toShare: [type], read: nil) { _, _ in
          let status = statusString(store.authorizationStatus(for: type))
          DispatchQueue.main.async { result(status) }
        }
      case "replace":
        queue.async {
          // Hold the queue until HealthKit's callbacks finish, not just until
          // they start: a retry after a Dart-side timeout must not overlap
          // this delete-then-save and leave a stale or duplicate sample.
          // ponytail: bounded at 60 s so one callback HealthKit never sends
          // cannot block every later replace; a call slower than that can
          // still overlap the next one. Upgrade: per-day sync identifiers.
          let done = DispatchSemaphore(value: 0)
          replace(args) { outcome in
            done.signal()
            DispatchQueue.main.async { result(outcome) }
          }
          _ = done.wait(timeout: .now() + 60)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// The RMSSD quantity type, or nil where this OS has none (iOS < 27) or
  /// there is no health store (iPad, simulator without Health).
  private static func rmssdType() -> HKQuantityType? {
    guard HKHealthStore.isHealthDataAvailable() else { return nil }
    guard #available(iOS 27.0, *) else { return nil }
    return HKObjectType.quantityType(forIdentifier: identifier)
  }

  // Delete OUR RMSSD samples in [cleanupStart, cleanupEnd), then write one
  // sample at `time` when `valueMs` is present. A missing value clears only:
  // a night that re-derived to no RMSSD must not keep the old one.
  private static func replace(_ args: [String: Any], completion: @escaping (String) -> Void) {
    guard let type = rmssdType() else {
      completion("unsupported")
      return
    }
    // HealthKit only lets an app delete its own samples, and only with the
    // share grant. Without it there is nothing this app may write or clear.
    guard store.authorizationStatus(for: type) == .sharingAuthorized else {
      completion("notAuthorized")
      return
    }
    guard let cleanupStart = dateMs(args["cleanupStartTime"]),
          let cleanupEnd = dateMs(args["cleanupEndTime"]),
          cleanupStart < cleanupEnd else {
      completion("failed")
      return
    }
    var sample: HKQuantitySample?
    if let value = (args["valueMs"] as? NSNumber)?.doubleValue {
      guard value.isFinite, value > 0,
            let time = dateMs(args["time"]),
            time >= cleanupStart, time < cleanupEnd else {
        completion("failed")
        return
      }
      sample = HKQuantitySample(
        type: type,
        quantity: HKQuantity(unit: .secondUnit(with: .milli), doubleValue: value),
        start: time,
        end: time
      )
    }

    let datePred = HKQuery.predicateForSamples(withStart: cleanupStart, end: cleanupEnd, options: [])
    let sourcePred = HKQuery.predicateForObjects(from: HKSource.default())
    let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [datePred, sourcePred])
    store.deleteObjects(of: type, predicate: pred) { success, _, error in
      if !success || error != nil {
        completion("failed")
        return
      }
      guard let sample else {
        completion("cleared")
        return
      }
      store.save(sample) { success, error in
        completion(success && error == nil ? "written" : "failed")
      }
    }
  }

  private static func statusString(_ status: HKAuthorizationStatus) -> String {
    switch status {
    case .sharingAuthorized:
      return "authorized"
    case .sharingDenied:
      return "denied"
    case .notDetermined:
      return "notDetermined"
    @unknown default:
      return "unknown"
    }
  }

  private static func dateMs(_ raw: Any?) -> Date? {
    guard let n = raw as? NSNumber else { return nil }
    return Date(timeIntervalSince1970: n.doubleValue / 1000.0)
  }
}
