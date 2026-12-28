import Flutter
import HealthKit

// One batch save for a day's minute heart rate. The `health` plugin saves one
// sample per channel call, up to 1440 a day. Dart clears the window first; the
// samples match what the plugin wrote (count/min, not user entered).
enum HealthKitHeartRateWriter {
  private static let channelName = "openstrap/healthkit_heart_rate"
  private static let store = HKHealthStore()

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "saveHeartRateSamples" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let type = HKObjectType.quantityType(forIdentifier: .heartRate),
            let raw = (call.arguments as? [String: Any])?["samples"] as? [[String: Any]],
            !raw.isEmpty else {
        result(false)
        return
      }
      let unit = HKUnit(from: "count/min")
      var samples: [HKQuantitySample] = []
      for map in raw {
        guard let ms = map["time"] as? NSNumber,
              let bpm = map["beatsPerMinute"] as? NSNumber else {
          result(false)
          return
        }
        let start = Date(timeIntervalSince1970: ms.doubleValue / 1000.0)
        samples.append(HKQuantitySample(
          type: type,
          quantity: HKQuantity(unit: unit, doubleValue: bpm.doubleValue),
          start: start,
          end: start.addingTimeInterval(60),
          metadata: [HKMetadataKeyWasUserEntered: false]
        ))
      }
      store.save(samples) { success, error in
        DispatchQueue.main.async { result(success && error == nil) }
      }
    }
  }
}
