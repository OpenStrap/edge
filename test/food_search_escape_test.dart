import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/nutrition_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  test('searchFoods treats % and _ as literal text', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await createNutritionTables(db);
    Future<void> put(String key, String label) =>
        db.insert('food_def', {'key': key, 'label': label, 'created_at': 0});
    await put('a', 'low_fat milk');
    await put('b', 'lowxfat yoghurt');
    await put('c', '100% juice');
    await put('d', 'plain rice');

    Future<List<Object?>> labels(String q) async =>
        [for (final r in await NutritionDb.searchFoods(db, q)) r['label']];

    expect(await labels('low_fat'), ['low_fat milk']);
    expect(await labels('100%'), ['100% juice']);
    expect(await labels('%'), ['100% juice']);
    await db.close();
  });
}
