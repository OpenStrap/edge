// Settings › Vitals only reaches the coach as rules in its system prompt: the
// scores are still in the data it reads, so the rules are what keep them out
// of its answers. Off, the prompt is unchanged.

import 'package:flutter_test/flutter_test.dart';

import 'package:openstrap_edge/coach/coach_prompt.dart';

void main() {
  test('Vitals only adds its rules, off leaves the prompt as it was', () {
    final on = coachSystemPrompt('2026-11-30', vitalsOnly: true);
    expect(on, contains('# VITALS ONLY'));
    expect(on, contains('Settings › App'));
    expect(on, contains('Today is 2026-11-30'));

    final off = coachSystemPrompt('2026-11-30');
    expect(off, isNot(contains('VITALS ONLY')));
    expect(off, startsWith(kCoachSystemPrompt));
    expect(off, contains('Today is 2026-11-30'));
  });
}
