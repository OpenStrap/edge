import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/skeleton/async_section.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'support/loading_tabs_repo.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.reload();
  });

  // why: owner 2026-12-16 approved "a check that requires the label, plus a
  // test". A section state cannot be built without an About (compile time);
  // an About that names nothing, or a malformed day, must fail loudly.
  // catches: an empty or free-form identity that lets two days share a value.
  test('a displayed value cannot be about nothing', () {
    expect(() => About.day('', loadingToday), throwsArgumentError);
    expect(() => About.day('  ', loadingToday), throwsArgumentError);
    expect(() => About.day('home', 'today'), throwsArgumentError);
    expect(() => About.day('home', ''), throwsArgumentError);
    expect(() => About.undated(''), throwsArgumentError);
    expect(About.day('home', loadingToday, ['scores']),
        About.day('home', loadingToday, ['scores']));
    expect(About.day('home', loadingToday, ['scores']),
        isNot(About.day('home', loadingYesterday, ['scores'])));
    expect(About.day('home', loadingToday, ['scores']),
        isNot(About.day('home', loadingToday, ['vitals-only'])));
  });

  // why: the identity is what the figure is about: the day shown plus every
  // display setting that changes its text (owner, 2026-12-16).
  // catches: Home publishing an identity without its day or settings.
  testWidgets('Home sections are about the shown day and display settings',
      (t) async {
    final repo = LoadingTabsRepo();
    await mountLoadingTab(t, repo, const HomeScreen(hour: 9));
    final model =
        t.widget<ShownScope>(find.byType(ShownScope).first).source as HomeLoad;
    final today = model.section(HomeSection.core)!.about;
    expect(today.section, 'home');
    expect(today.day, loadingToday);
    expect(today.settings, ['scores', 'metric', isA<String>()]);
    selectLoadingDay(t, loadingYesterday);
    await loadingFrames(t);
    expect(model.section(HomeRingKind.recovery)!.about.day, loadingYesterday);
  });
}
