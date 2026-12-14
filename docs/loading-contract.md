# Loading contract

Keep the parts of a screen that are known before a read finishes. Show a reading only when it belongs to the active query. A missing metric stays absent even after the read succeeds.

## Structure and values

Keep the selected date, fixed labels, units, icons and independent actions outside the pending region. For example, a date switcher can stay usable while a chart loads. A known count can reserve rows. A remembered size can help with layout, but it cannot establish which rows exist.

Put the reading and any actions that depend on it inside `PendingContent`. A masked value must stay out of paint, accessibility, focus and activation. Caller focus restrictions still apply when the mask lifts. The focus tests in `test/loading_contract` exercise keyboard navigation and activation.

The screen owns the request. Include the device, day or range, and relevant filters in its identity. Ignore obsolete replies. Distinguish a pending read from a failed read and from a successful result with no data.

## Timing

`AsyncSection` compares `query` with `valueQuery`. A pending read without a matching value shows a placeholder immediately. Keep it for at least 200 ms. Once the read finishes and that minimum has elapsed, the placeholder fades out over 250 ms and the content fades in over 250 ms.

When `AsyncSection` has a matching value and the caller marks it pending, the old content starts a 250 ms exit fade. If the result is ready at that boundary the placeholder never appears. Otherwise the placeholder gets its own minimum hold. A different query drops the old content immediately.

Visible placeholders share a 2200 ms pulse. Reduced motion disables fades and the pulse while keeping the minimum hold. Variable heights settle over 200 ms without scaling text. `LoadMemory` keeps bounded layout and timing estimates in preferences. Backup and restore exclude those estimates.

## Testing a screen

Hold a read open and check which labels and controls remain usable. Check that a masked reading cannot be seen, announced or activated. Switch queries and finish the older request last. Exercise a refresh, an empty result and a failure followed by retry. Check the actual paint during transitions because a masked widget can still be mounted.
