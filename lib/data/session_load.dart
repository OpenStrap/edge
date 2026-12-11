import '../ui2/activity/catalogue.dart' show activityByName, loadCarried;

/// A session walked under a pack: a ruck by type, or any row holding a weight.
/// The VO2max estimate reads the split's speed as unloaded, so it is neither
/// banked, served nor counted for one.
bool sessionCarriedLoad(Map<String, dynamic> r) =>
    loadCarried.contains(activityByName(r['type'] as String?)?.name) ||
    ((r['load_kg'] as num?) ?? 0) > 0;
