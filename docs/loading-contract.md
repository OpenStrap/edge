# Loading contract

Keep the parts of a screen that are known before a read finishes. Show a reading only when it belongs to the active query. A missing metric stays absent even after the read succeeds.

## Structure and values

Keep the selected date, fixed labels, units, icons and independent actions outside the pending region. For example, a date switcher can stay usable while a chart loads. A known count can reserve rows. A remembered size can help with layout, but it cannot establish which rows exist.

While a read is held, the placeholder is the screen's own cards. Build the region from a shape value (the screen's data with none of its readings, taking only counts from the last accepted value) under the mask, through `detailRegion`. Never swap the region for a generic stand-in or stretch it with text bars.

Keep a reading and the actions that depend on it in the same region. A masked value must stay out of paint, accessibility, focus and activation. Caller focus restrictions still apply when the mask lifts. The focus tests in `test/loading_contract` exercise keyboard navigation and activation.

The screen owns the request. Include the device, day or range, and relevant filters in its identity. Ignore obsolete replies. Distinguish a pending read from a failed read and from a successful result with no data.

## Section reads

Home publishes an unread, accepted or failed state for each section. Each state carries the identity of the reading and the cause of the request. `ShownScope` retains accepted values by section and uses them only for a matching identity. Use a keyed `Slow` for dependent content and `Figure` for formatted text. Use `Fast` for content that stays available independently.

By default, a background read leaves matching values visible. A day change, filter change, retry or pull to refresh can show placeholders. An explicit Sync is a background read. From its start to its end, a ring that already shows a value dims as it does on a refresh. A value that arrives meanwhile moves the ring under the dim, and its text changes as on any background read. When a replacement arrives in place, only changed formatted text fades out and back in, 250 ms each way. Unchanged text stays opaque. The first value after a placeholder skips that extra fade.

## Timing

`AsyncSection` compares `query` with `valueQuery`. A pending read without a matching value shows a placeholder immediately. Keep it for at least 200 ms. Once the read finishes and that minimum has elapsed, the placeholder fades out over 250 ms and the content fades in over 250 ms. Only content fades: text, plots and images fade out and in, while card surfaces, outlines and icons stay at full opacity throughout.

The separate `AsyncSection` refresh transition applies when it has a matching value and the caller marks it pending. The old content starts a 250 ms exit fade. If the result is ready at that boundary the placeholder never appears. Otherwise the placeholder gets its own minimum hold. A different query drops the old content immediately.

A ring (`RingDial`) runs on the same clock as the text beside it. Through a new read of the same day it keeps its arc, dimmed while the placeholder covers the text, and the arc starts to move on the frame the text starts to fade in.

Visible placeholders share a 2200 ms pulse. Reduced motion disables fades and the pulse while keeping the minimum hold. Variable heights settle over 200 ms without scaling text. `LoadMemory` keeps bounded layout and timing estimates in preferences. Backup and restore exclude those estimates.

## Testing a screen

Hold a read open and check which labels and controls remain usable. Check that a masked reading cannot be seen, announced or activated. Switch queries and finish the older request last. Exercise a refresh, an empty result and a failure followed by retry. Check the actual paint during transitions because a masked widget can still be mounted.

## Static checks

`test/guards/loading_sections_test.dart` parses Dart files under `lib/ui2` for selected widget names. It flags calls such as `Figure` without a section unless an enclosing keyed `Slow` or `Fast` covers them. It also records uses of older loading widgets, including `PendingContent`, `FutureBuilder` and native progress indicators. A value drawn by a plain `Text` is not one of those names, so the check does not see it.

The test compares those calls with `test/guards/loading_baseline.txt` by file, enclosing declaration, widget name and argument digest. Both unmatched calls and unused entries fail. CI also rejects any row added to the baseline (`.github/workflows/test.yml`), so a new call cannot be allowed by editing the list. Review baseline edits alongside the code. The check cannot resolve every alias, verify a section passed through a variable or tell how a screen behaves during a read.

`test/refresh_outcome_guard_test.dart` flags code that awaits a read, throws away its `RefreshOutcome` and then keeps going, directly or through a method that awaits the read. It cannot tell whether a captured outcome is checked for the right case.
