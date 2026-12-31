//
//  OpenStrapVitalsWidget.swift
//  OpenStrapWidget
//
//  The Today tab's Vitals only tile as a widget: Resting HR · HRV · Sleep,
//  the icon inside the dial and the reading under it. The iOS sibling of
//  VitalsWidgetProvider.kt; same layout as OpenStrapWidget, other three rings.
//
//  The dials are Home's: resting HR and HRV are the baseline gauge (zone bars
//  and a dot at today's distance from your usual), or one bead per night while
//  the usual range is still learning; sleep is split by stage. All of it
//  arrives resolved from Dart (`WidgetService.push`, the `ring_rhr_*`,
//  `ring_hrv_*` and `ring_sleep_arcs` keys); nothing here decides what a
//  reading means. Published on every push, so the widget works whatever the
//  app's Vitals only setting is.
//

import WidgetKit
import SwiftUI

// MARK: - Model

struct VitalsEntry: TimelineEntry {
  var date: Date
  let snap: SW.Snapshot
  let vitals: SW.Vitals

  var fresh: Bool { SW.fresh(snap, at: date) }

  static let placeholder = VitalsEntry(date: Date(), snap: .placeholder, vitals: .placeholder)
}

// MARK: - Provider

struct VitalsProvider: TimelineProvider {
  func placeholder(in context: Context) -> VitalsEntry { .placeholder }

  func getSnapshot(in context: Context, completion: @escaping (VitalsEntry) -> Void) {
    completion(context.isPreview
               ? .placeholder
               : VitalsEntry(date: Date(), snap: SW.read(), vitals: SW.readVitals()))
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<VitalsEntry>) -> Void) {
    let snap = SW.read()
    let vitals = SW.readVitals()
    completion(SW.timeline(snap, Date()) { VitalsEntry(date: $0, snap: snap, vitals: vitals) })
  }
}

// MARK: - The trio

/// Home's Vitals only rings, in Home's order.
private enum Vital: CaseIterable {
  case rhr, hrv, sleep

  var label: String {
    switch self {
    case .rhr: return String(localized: "Resting HR")
    case .hrv: return "HRV"
    case .sleep: return String(localized: "Sleep")
    }
  }

  /// The nearest SF Symbol to Home's Lucide glyph: heart, activity, moon.
  var symbol: String {
    switch self {
    case .rhr: return "heart"
    case .hrv: return "waveform.path.ecg"
    case .sleep: return "moon.fill"
    }
  }

  /// Home's colours for the three: red heart, green HRV, blue sleep.
  func accent(_ p: SW.Pal) -> Color {
    switch self {
    case .rhr: return p.bad
    case .hrv: return p.good
    case .sleep: return p.sleep
    }
  }

  /// The ring, with sleep as Home's Vitals only tile has it: against your
  /// average time asleep ("99% of 7h 12m avg"), never a need. With no average
  /// yet it is the reading on the dashed ring, counting the nights.
  func data(_ e: VitalsEntry) -> SW.RingData {
    switch self {
    case .rhr: return e.vitals.rhr
    case .hrv: return e.vitals.hrv
    case .sleep:
      let s = e.snap.sleep
      let v = e.vitals
      guard s.measured, !v.sleepTileSub.isEmpty else { return s }
      return SW.RingData(state: v.sleepTileDashes > 0 ? 1 : 0, value: s.value,
                         sub: v.sleepTileSub, why: s.why, frac: v.sleepTileFrac)
    }
  }
}

/// The dial for [kind]: Home's gauge, beads or stage ring where Dart published
/// one, otherwise the shared plain dial (an absence, or a night with no stage
/// split).
private struct VitalDial: View {
  let kind: Vital
  let entry: VitalsEntry
  let size: CGFloat
  let line: CGFloat

  var body: some View {
    let p = SW.pal
    let v = entry.vitals
    let r = kind.data(entry)
    let accent = kind.accent(p)
    let g = Self.gaugeOf(kind, v) // (kind, z, beads)
    if kind == .sleep && r.measured && !v.sleepArcs.isEmpty {
      SW.StageDial(arcs: v.sleepArcs, symbol: kind.symbol, iconColor: accent,
                   size: size, line: line)
    } else if r.measured && g.0 != .plain {
      SW.GaugeDial(z: g.1, twoSided: g.0 == .twoSided, symbol: kind.symbol,
                   iconColor: accent, size: size, line: line)
    } else if g.2 > 0 {
      SW.BeadDial(frac: r.frac, segments: g.2, color: r.color(accent, p),
                  symbol: kind.symbol, size: size, line: line)
    } else {
      SW.Dial(r: r, symbol: kind.symbol, accent: accent, size: size, line: line)
    }
  }

  /// The gauge kind, today's z and the bead count Dart published for [kind].
  private static func gaugeOf(_ kind: Vital, _ v: SW.Vitals) -> (SW.GaugeKind, Double, Int) {
    switch kind {
    case .rhr: return (v.rhrGauge, v.rhrZ, v.rhrDashes)
    case .hrv: return (v.hrvGauge, v.hrvZ, v.hrvDashes)
    case .sleep: return (.plain, 0, v.sleepTileDashes)
    }
  }
}

/// Dial left, type beside it: the small widget's rows (see OpenStrapWidget).
private struct VitalRow: View {
  let kind: Vital
  let entry: VitalsEntry

  var body: some View {
    HStack(spacing: 10) {
      VitalDial(kind: kind, entry: entry, size: 34, line: 5)
      SW.RingText(label: kind.label, r: kind.data(entry), accent: kind.accent(SW.pal),
                  align: .leading, valueSize: 17, showSub: false)
      Spacer(minLength: 0)
    }
  }
}

/// Three across, the number under the dial.
private struct VitalColumn: View {
  let kind: Vital
  let entry: VitalsEntry

  var body: some View {
    VStack(spacing: 5) {
      VitalDial(kind: kind, entry: entry, size: 48, line: 7)
      SW.RingText(label: kind.label, r: kind.data(entry), accent: kind.accent(SW.pal),
                  valueSize: 20)
    }
    .frame(maxWidth: .infinity)
  }
}

private struct SmallView: View {
  let entry: VitalsEntry
  var body: some View {
    VStack(spacing: 8) {
      ForEach(Array(Vital.allCases.enumerated()), id: \.offset) { _, k in
        VitalRow(kind: k, entry: entry)
      }
    }
    .padding(12)
  }
}

private struct MediumView: View {
  let entry: VitalsEntry

  /// The first ring that is missing and said why: one line, as on the
  /// metrics widget.
  private var gap: Vital? {
    Vital.allCases.first { !$0.data(entry).why.isEmpty }
  }

  var body: some View {
    VStack(spacing: 8) {
      HStack(alignment: .top, spacing: 4) {
        ForEach(Array(Vital.allCases.enumerated()), id: \.offset) { _, k in
          VitalColumn(kind: k, entry: entry)
        }
      }
      if let g = gap {
        SW.GapRow(label: g.label, symbol: g.symbol, why: g.data(entry).why)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(14)
  }
}

// MARK: - Accessory families

/// The readings that are reporting, labelled. An absent one is left out
/// rather than printed as a dash.
private func readings(_ e: VitalsEntry) -> [String] {
  Vital.allCases.compactMap { k in
    let r = k.data(e)
    return r.measured || r.calibrating ? "\(k.label) \(r.value)" : nil
  }
}

private struct AccessoryRectangularView: View {
  let entry: VitalsEntry
  var body: some View {
    let lines = readings(entry)
    VStack(alignment: .leading, spacing: 2) {
      if lines.isEmpty {
        Text(String(localized: "Vitals")).font(.system(size: 13, weight: .bold)).widgetAccentable()
        Text(firstWhy).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
      } else {
        ForEach(Array(lines.prefix(3).enumerated()), id: \.offset) { i, l in
          Text(l)
            .font(.system(size: 13, weight: i == 0 ? .bold : .semibold))
            .lineLimit(1)
        }
      }
    }
  }

  private var firstWhy: String {
    Vital.allCases.lazy.map { $0.data(entry).why }.first { !$0.isEmpty } ?? ""
  }
}

/// Resting HR in the circle: a reading, never a gauge at zero.
private struct AccessoryCircularView: View {
  let entry: VitalsEntry
  var body: some View {
    let r = Vital.rhr.data(entry)
    // Dashes mean a reading whose usual range is still learning. State 1 alone
    // does not: a missing reading can be "Calibrating" too.
    let has = r.measured || entry.vitals.rhrDashes > 0
    VStack(spacing: 0) {
      Image(systemName: Vital.rhr.symbol).font(.system(size: 13)).widgetAccentable()
      Text(has ? r.value : "RHR")
        .font(.system(size: has ? 13 : 9, weight: .semibold))
        .minimumScaleFactor(0.6).lineLimit(1)
    }
  }
}

// MARK: - Widget

struct OpenStrapVitalsWidgetEntryView: View {
  @Environment(\.widgetFamily) var family
  var entry: VitalsEntry

  var body: some View {
    content.strapBackground(family)
  }

  @ViewBuilder private var content: some View {
    if !entry.fresh {
      SW.NoData()
    } else {
      switch family {
      case .systemSmall: SmallView(entry: entry)
      case .systemMedium: MediumView(entry: entry)
      case .accessoryRectangular: AccessoryRectangularView(entry: entry)
      // Not offered by this widget; reached when the main widget draws the
      // vitals face under Settings › Vitals only.
      case .accessoryCircular: AccessoryCircularView(entry: entry)
      case .accessoryInline:
        let lines = readings(entry)
        let none = Vital.sleep.data(entry).value.lowercased()
        if !lines.isEmpty {
          Text(lines.prefix(2).joined(separator: " · "))
        } else if !none.isEmpty {
          Text("OpenStrap · \(none)")
        } else {
          Text(String(localized: "Vitals"))
        }
      default: SmallView(entry: entry)
      }
    }
  }
}

struct OpenStrapVitalsWidget: Widget {
  let kind: String = "OpenStrapVitalsWidget"

  var body: some WidgetConfiguration {
    StaticConfiguration(kind: kind, provider: VitalsProvider()) { entry in
      OpenStrapVitalsWidgetEntryView(entry: entry)
    }
    .configurationDisplayName(String(localized: "Vitals"))
    .description(String(localized: "Resting heart rate, HRV and sleep against your usual."))
    .supportedFamilies([.systemSmall, .systemMedium,
                        .accessoryRectangular, .accessoryInline])
  }
}
