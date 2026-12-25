# Smart Wake — Oberflächen-Konzept

Stand: 25.12.2026 · Branch `feat/smart-wake-ui` (Basis `main` f1bfd8dd)

Dieses Dokument beschreibt, wo die Smart-Wake-Funktion (v2) sichtbar wird, was sie
verspricht und was sie bewusst nicht verspricht.

## Warum

Die v2-Logik (`lib/state/smart_wake.dart`, PR #630) ist seit dem 14.11.2026 auf `main`
vollständig verdrahtet, war aber nur als englischer Block „Smart wake window“ am Ende des
Wecker-Editors zu finden — und bei Einmal-Weckern gar nicht. Die wichtigsten Sätze
(Bandas-Fallback, Bedingungen) standen nirgends in der Oberfläche.

## Leitplanken (aus der Gate-Entscheidung, unverändert)

1. **Der Bandalarm bleibt heilig.** Nichts an der UI darf versprechen, dass der Alarm
   „nur“ zur Weckzeit feuert. Der Satz „der Bandalarm bleibt in jedem Fall gestellt“
   steht direkt dort, wo das Fenster gewählt wird.
2. **Ehrlich:** kein „weckt erfrischt“, nur „vibriert früher im Leichtschlaf“.
3. **Journal-Cofaktoren werden nie benannt** (kein „Alkohol erkannt“).
4. **Keine neue Logik** in diesem PR: Detektor, Fensterprüfung und Fallback sind unberührt.

## Wo es sichtbar wird

| Ort | Was neu ist |
|---|---|
| Wecker-Editor (Sheet) | Block heißt **„Smart Wake“** mit Mond-Icon; Auswahl **Off · 15 · 30 · 45 · 60 min**; Hinweis unter den Chips wechselt mit der Auswahl (an: „Vibriert im Leichtschlaf früher — weckt aber spätestens zur gewählten Zeit.“ / aus: „Aus — der Wecker weckt zur eingestellten Zeit.“) |
| Wecker-Editor bei Einmal-Weckern | statt Stille eine Zeile: „Smart Wake gibt es nur bei wiederkehrenden Weckern. Einmal-Wecker wecken zur eingestellten Zeit.“ |
| Alarm-Screen, gestellter Alarm | unter der Status-Karte ein Mond-Hinweis mit **Intervall**: „Smart Wake · 06:00 – 06:30 · vibriert früher im Leichtschlaf, sonst zur Weckzeit.“ (nur wenn der gestellte Wecker ein Fenster > 0 hat) |
| Alarm-Liste | Tag „Smart Wake · N Min.“ bleibt (bestand) |

## 60 Minuten

Die Auswahl wird um **60 min** erweitert. Die bestehende Logik trägt das ohne Eingriff:

- `AlarmItem.fromRow` klemmt bereits auf `0..120`.
- `armedSmartWakeWindow` / `inSmartWakeWindow` akzeptieren beliebige Minuten.
- `HighFreqWakeWindow.planFromRows` rechnet `preSyncAt = targetWake − (Fenster + 45 min)`
  → bei 60 min = 105 min Vorlauf. Getestet in
  `test/high_freq_wake_window_presync_test.dart`.

## Bewusst nicht enthalten

- **Einmal-Wecker mit Smart Wake** (eigene Produktentscheidung; die Detektion verlangt
  `isRecurring`).
- Ein eigener Smart-Wake-Screen / Status-Pill im Schlaf-Tab (Folge-Schritt, siehe
  Konzept in der PR-Beschreibung).
- Änderungen an der Detektion oder den Schwellen.

## Tests

- `test/ui2_alarm_test.dart`: 60-min-Chip wird angeboten und gespeichert;
  Einmal-Wecker-Editor zeigt den Hinweis statt Chips; Alarm-Screen zeigt das Intervall
  `06:00 – 06:30` mit Zusage; ohne Fenster kein Intervall.
- `test/high_freq_wake_window_presync_test.dart`: 60-min-Fenster → `preSyncAt` 05:15,
  `effectiveLease` 105 min, Lease bleibt bis zur Weckzeit.
- `test/l10n_no_english_copies_test.dart`: „Smart Wake“ als Markenname eingetragen.
