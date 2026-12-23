import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/onboarding/splash.dart';

int _mounts = 0;

class _Probe extends StatefulWidget {
  const _Probe();
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  void initState() {
    super.initState();
    _mounts++;
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  for (final still in [false, true]) {
    testWidgets('the app behind the cover mounts once (still: $still)',
        (t) async {
      _mounts = 0;
      Widget app(bool ready) => MaterialApp(
          home: MediaQuery(
              data: MediaQueryData(disableAnimations: still),
              child: BootSplash(ready: ready, child: const _Probe())));
      await t.pumpWidget(app(false));
      await t.pumpWidget(app(true));
      await t.pumpAndSettle();
      await t.pumpWidget(app(true));
      expect(find.text('OpenStrap'), findsNothing);
      expect(_mounts, 1);
    });
  }
}
