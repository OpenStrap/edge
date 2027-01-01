import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/ble_state.dart';

void main() {
  test('notify diag captures only inside the window, capped', () {
    final d = NotifyDiag();
    d.chunk('data', [1, 2, 3]);
    expect(d.closeWindow(), 'frames[none] chunks[none]');
    d.openWindow();
    d.chunk('cmd_from', [0xaa, 0x01]);
    d.frame('cmd_from', '0x24');
    for (var i = 0; i < NotifyDiag.maxChunks + 2; i++) {
      d.chunk('events', [0x30]);
    }
    final s = d.closeWindow();
    expect(s, startsWith('frames[cmd_from:0x24=1] chunks[cmd_from/2B:aa01 '));
    expect(s, endsWith('(+3 more)'));
    expect(d.totals(), 'data=1/3B cmd_from=1/2B events=42/42B');
  });
}
