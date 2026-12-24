import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'models/food_model.dart';
import '../../../core/data/row_id.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/utils/finite_number.dart';
import '../../coach/data/score_service.dart';
import '../../scoring/data/score_engine.dart';

/// M17 · NUT-1/NUT-2: whether a food lookup or search failed for want of a
/// connection — the `foods` table's client failures and OpenFoodFacts' (Dio's
/// own types) — so the member is told to check it, not to wait.
bool foodDatabaseUnreachable(Object error) =>
    isNetworkFailure(error) ||
    (error is DioException &&
        const {
          DioExceptionType.connectionError,
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
        }.contains(error.type));

class NutritionService {
  /// P0-FL-59e · [forUid]: the member whose meals these are. Given, a meal is
  /// logged for that member or not at all. Null is a member captured while
  /// nobody was signed in: nobody's meal, so not the next member's either.
  NutritionService({this.forUid = signedInAtCall});

  final String? forUid;

  /// "[forUid] was not given", which null is not.
  static const signedInAtCall = '<signed in at the call>';

  bool _stillSignedIn(String? owner, String what) {
    if (_supabase.auth.currentUser?.id == owner) return true;
    reportError('NutritionService.identity',
        StateError('$what: the signed-in account changed'));
    return false;
  }

  final _supabase = Supabase.instance.client;
  final _customFoods = <Food>[];
  // OpenFoodFacts is a free, key-less food database (barcodes + search).
  static final _off = Dio(BaseOptions(
    headers: {'User-Agent': '12CircleFitness/1.0 (nutrition)'},
    connectTimeout: const Duration(seconds: 8),
    receiveTimeout: const Duration(seconds: 8),
  ));

  /// For tests: the food database, without its network.
  @visibleForTesting
  static Dio get openFoodFacts => _off;

  /// A value as given; null when it was not (never 0, which is an answer).
  static double? _known(Object? v) =>
      v is num && v.isFinite ? v.toDouble() : null;

  void addCustomFood(Food food) => _customFoods.add(food);

  /// M23 · E-11: the meal being logged (its member and every value written)
  /// and the row id it is sent under, until it is logged. A sheet keeps one
  /// service, and keeps the food (and servings) on screen after a failure
  /// (M17 CN-2): Log again is a retry of the same meal, under the same id. It
  /// is let go once the meal is logged, so the same food again is a new meal.
  ({Object meal, String id})? _attempt;

  /// AI food analysis (Cal-AI style). Pass a photo's bytes and/or a text
  /// description; returns estimated calories + macros. Throws on failure so the
  /// UI can show a real error instead of silently faking a result.
  Future<Map<String, dynamic>> analyzeFood({
    List<int>? imageBytes,
    String? mediaType,
    String? description,
  }) async {
    final res = await _supabase.functions.invoke('analyze-food-image', body: {
      if (imageBytes != null) 'imageBase64': base64Encode(imageBytes),
      if (imageBytes != null) 'mediaType': mediaType ?? 'image/jpeg',
      if (description != null && description.trim().isNotEmpty)
        'description': description.trim(),
    });
    final data = res.data;
    if (data is Map && data['result'] is Map) {
      return Map<String, dynamic>.from(data['result'] as Map);
    }
    throw Exception((data is Map ? data['error'] : null) ?? 'Analysis failed');
  }

  Future<void> logMeal({
    required String mealType,
    required String foodName,
    required double calories,
    required double protein,
    required double carbs,
    required double fat,
    required double servingSize,
    required String servingUnit,
  }) async {
    // One member for the meal and every award that follows it.
    final userId =
        forUid == signedInAtCall ? _supabase.auth.currentUser?.id : forUid;
    if (!_stillSignedIn(userId, 'meal')) {
      throw StateError('meal: the signed-in account changed'); // nothing sent
    }
    if (userId == null) throw Exception('Not logged in');
    // E4: the meal's row id, so its award names the meal (a reference-checking
    // server refused the timestamp this used to send, and the points were lost).
    // M23 · E-11: a retry of the meal just tried is sent under its id. A new id
    // per call stored a SECOND row when the first insert had landed and only
    // its answer was lost (the awards after it never throw: ScoreEngine and
    // _awardNutritionScore report and swallow); a meal cannot be deleted
    // (OD-M15-15).
    final meal = (userId, mealType, foodName, calories, protein, carbs, fat,
        servingSize, servingUnit);
    final retry = _attempt?.meal == meal;
    final mealId = retry ? _attempt!.id : newRowId();
    _attempt = (meal: meal, id: mealId);
    try {
      await _supabase.from('nutrition_logs').insert({
        'id': mealId,
        'user_id': userId,
        'meal_type': mealType,
        'food_name': foodName,
        'calories': calories,
        'protein': protein,
        'carbs': carbs,
        'fat': fat,
        'amount_g': servingSize,
        'serving_unit': servingUnit,
        // The instant, stated as UTC. `logged_at` is timestamptz, which reads a
        // time with no zone as UTC: local wall time written that way recorded the
        // wrong moment, and every reader that converts it back (`mealTime`, the
        // weekly bars, check-in compliance) showed it shifted by the user's offset.
        'logged_at': DateTime.now().toUtc().toIso8601String(),
      });
    } on PostgrestException catch (e) {
      // The row id is taken: on a retry, by the first try, which was stored.
      // The primary key is nutrition_logs' only unique constraint (migrations
      // 006/012/014); a 23505 on any other is not taken as "stored".
      final stored = retry &&
          e.code == '23505' &&
          e.message.contains('nutrition_logs_pkey');
      if (!stored) rethrow;
    }
    // 12 Circle Score: +5 for the meal log, then re-check goal/day bonuses.
    // Deduplicated by the server on 'meal:<id>', so a retry's award is safe.
    await ScoreEngine(forUid: userId).mealLogged(mealId);
    // Award 12 Circle Score nutrition points based on adherence to coach goals.
    // Idempotent (ScoreService sets, not increments) so re-logging never double-counts.
    await _awardNutritionScore(userId);
    if (_attempt?.id == mealId) _attempt = null;
  }

  /// Recomputes today's macro adherence vs the active plan and updates the
  /// nutrition portion of the daily score. Never throws — scoring failures
  /// must not break meal logging.
  Future<void> _awardNutritionScore(String userId) async {
    if (!_stillSignedIn(userId, 'nutrition points')) return;
    try {
      final totals = await _todayTotalsOf(userId);
      if (!_stillSignedIn(userId, 'nutrition points')) return;
      // Pull active coach-assigned goals; fall back to sensible defaults.
      double calTarget = 2000, proTarget = 120;
      final plan = await _supabase
          .from('client_nutrition_plans')
          .select('calories_target, protein_g')
          .eq('client_id', userId)
          .eq('is_active', true)
          .maybeSingle();
      if (plan != null) {
        calTarget = (plan['calories_target'] as num?)?.toDouble() ?? calTarget;
        proTarget = (plan['protein_g'] as num?)?.toDouble() ?? proTarget;
      }
      final calPct = calTarget > 0 ? (totals['calories']! / calTarget).clamp(0.0, 1.0) : 0.0;
      final proPct = proTarget > 0 ? (totals['protein']! / proTarget).clamp(0.0, 1.0) : 0.0;
      final completionPct = (calPct + proPct) / 2;
      await ScoreService(forUid: userId).addNutritionPoints(completionPct);
      // 12 Circle Score goal bonuses (each once-per-day via server dedup).
      final engine = ScoreEngine(forUid: userId);
      if (proPct >= 1.0) await engine.proteinGoalHit();
      if (calPct >= 0.9) await engine.nutritionDayComplete();
    } catch (e, st) {
      // Scoring never breaks meal logging; it is recorded.
      reportError('NutritionService._awardNutritionScore', e, st);
    }
  }

  // The three reads below throw when they fail. They returned zeros and `[]`,
  // which is "nothing logged today": FIT-022's failure state on the meals
  // dashboard could never be shown, and a client who had logged three meals
  // saw 0 kcal and "+ Log a meal" — and may well have logged them again.
  //
  // The day is the user's own: local midnight to local midnight, sent as the UTC
  // instants they are. A zoneless local string is read by Postgres as UTC.
  // M18 · CL-2: by calendar date, not `start + 24 h`. Across a DST change a
  // 24 h day ended at 23:00 (a late meal on no day) or 01:00 (an early meal on
  // two days).
  static (DateTime, DateTime) _localDay(DateTime d) => (
        DateTime(d.year, d.month, d.day),
        DateTime(d.year, d.month, d.day + 1),
      );

  Future<Map<String, double>> getTodayTotals() async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return {'calories': 0, 'protein': 0, 'carbs': 0, 'fat': 0};
    return _todayTotalsOf(userId);
  }

  Future<Map<String, double>> _todayTotalsOf(String userId) async {
    {
      final (start, end) = _localDay(DateTime.now());
      final data = await _supabase
          .from('nutrition_logs')
          .select()
          .eq('user_id', userId)
          .gte('logged_at', start.toUtc().toIso8601String())
          .lt('logged_at', end.toUtc().toIso8601String());
      double calories = 0, protein = 0, carbs = 0, fat = 0;
      // M25 · NUM-07: the four are unconstrained numeric, so a row can hold
      // NaN/±Infinity (sent as strings: the cast threw, and Nutrition, Meals
      // and Activity failed all day) or a 1e400 (read as Infinity: Activity's
      // .round() threw). Not a finite number is 0, as a missing value is,
      // recorded with its row.
      double v(Map row, String column) =>
          finiteNumberOrNull(row[column], 'nutrition_logs.$column ${row['id']}') ??
          0;
      for (final row in (data as List)) {
        calories += v(row, 'calories');
        protein  += v(row, 'protein');
        carbs    += v(row, 'carbs');
        fat      += v(row, 'fat');
      }
      return {'calories': calories, 'protein': protein, 'carbs': carbs, 'fat': fat};
    }
  }

  Future<List<Map<String, dynamic>>> getLogsForDate(DateTime date) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return [];
    {
      final (start, end) = _localDay(date);
      final data = await _supabase
          .from('nutrition_logs')
          .select()
          .eq('user_id', userId)
          .gte('logged_at', start.toUtc().toIso8601String())
          .lt('logged_at', end.toUtc().toIso8601String())
          .order('logged_at', ascending: true);
      return List<Map<String, dynamic>>.from(data);
    }
  }

  Future<List<Map<String, dynamic>>> getTodayLogs() async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) return [];
    {
      final (start, end) = _localDay(DateTime.now());
      final data = await _supabase
          .from('nutrition_logs')
          .select()
          .eq('user_id', userId)
          .gte('logged_at', start.toUtc().toIso8601String())
          .lt('logged_at', end.toUtc().toIso8601String())
          .order('logged_at', ascending: true);
      return List<Map<String, dynamic>>.from(data);
    }
  }

  List<Food> getSampleFoods() {
    return [..._builtInFoods(), ..._customFoods];
  }

  List<Food> _builtInFoods() {
    return [
      Food(id: '1',  name: 'Chicken Breast',  brand: 'Generic',           calories: 165, protein: 31,  carbs: 0,  fat: 3.6, fiber: 0,   sugar: 0,   servingSize: 100, servingUnit: 'g'),
      Food(id: '2',  name: 'Brown Rice',       brand: 'Generic',           calories: 216, protein: 5,   carbs: 45, fat: 1.8, fiber: 3.5, sugar: 0,   servingSize: 195, servingUnit: 'g'),
      Food(id: '3',  name: 'Broccoli',         brand: 'Generic',           calories: 55,  protein: 3.7, carbs: 11, fat: 0.6, fiber: 5.1, sugar: 2.6, servingSize: 148, servingUnit: 'g'),
      Food(id: '4',  name: 'Whole Eggs',       brand: 'Generic',           calories: 78,  protein: 6,   carbs: 0.6,fat: 5,   fiber: 0,   sugar: 0.6, servingSize: 50,  servingUnit: 'g'),
      Food(id: '5',  name: 'Greek Yogurt',     brand: 'Chobani',           calories: 100, protein: 17,  carbs: 6,  fat: 0.7, fiber: 0,   sugar: 4,   servingSize: 170, servingUnit: 'g'),
      Food(id: '6',  name: 'Oatmeal',          brand: 'Quaker',            calories: 150, protein: 5,   carbs: 27, fat: 2.5, fiber: 4,   sugar: 1,   servingSize: 40,  servingUnit: 'g'),
      Food(id: '7',  name: 'Banana',           brand: 'Generic',           calories: 105, protein: 1.3, carbs: 27, fat: 0.4, fiber: 3.1, sugar: 14,  servingSize: 118, servingUnit: 'g'),
      Food(id: '8',  name: 'Almonds',          brand: 'Generic',           calories: 164, protein: 6,   carbs: 6,  fat: 14,  fiber: 3.5, sugar: 1.2, servingSize: 28,  servingUnit: 'g'),
      Food(id: '9',  name: 'Salmon',           brand: 'Generic',           calories: 208, protein: 20,  carbs: 0,  fat: 13,  fiber: 0,   sugar: 0,   servingSize: 100, servingUnit: 'g'),
      Food(id: '10', name: 'Sweet Potato',     brand: 'Generic',           calories: 103, protein: 2.3, carbs: 24, fat: 0.1, fiber: 3.8, sugar: 7.4, servingSize: 130, servingUnit: 'g'),
      Food(id: '11', name: 'Whey Protein',     brand: 'Optimum Nutrition', calories: 120, protein: 24,  carbs: 3,  fat: 1.5, fiber: 0,   sugar: 2,   servingSize: 32,  servingUnit: 'g'),
      Food(id: '12', name: 'Avocado',          brand: 'Generic',           calories: 234, protein: 2.9, carbs: 12, fat: 21,  fiber: 9.8, sugar: 0.4, servingSize: 150, servingUnit: 'g'),
      Food(id: '13', name: 'Cottage Cheese',   brand: 'Generic',           calories: 110, protein: 14,  carbs: 6,  fat: 3,   fiber: 0,   sugar: 4,   servingSize: 113, servingUnit: 'g'),
      Food(id: '14', name: 'Tuna',             brand: 'Generic',           calories: 109, protein: 25,  carbs: 0,  fat: 0.5, fiber: 0,   sugar: 0,   servingSize: 100, servingUnit: 'g'),
      Food(id: '15', name: 'Protein Bar',      brand: 'Quest',             calories: 190, protein: 21,  carbs: 21, fat: 7,   fiber: 14,  sugar: 1,   servingSize: 60,  servingUnit: 'g'),
    ];
  }

  List<Food> searchFoods(String query) {
    final foods = getSampleFoods(); // includes custom foods
    if (query.isEmpty) return foods;
    return foods.where((f) =>
      f.name.toLowerCase().contains(query.toLowerCase()) ||
      f.brand.toLowerCase().contains(query.toLowerCase())
    ).toList();
  }

  /// Caches an OpenFoodFacts hit into the local `foods` table (dedup by the
  /// UNIQUE barcode) so repeat lookups are instant/offline. Fire-and-forget.
  Future<void> _cacheFoods(
      String? searcher, List<Map<String, dynamic>> rows) async {
    // P0-FL-59e · what one member looked up is not sent by another.
    if (_supabase.auth.currentUser?.id != searcher) return;
    final withCode = rows.where((r) => (r['barcode'] as String?)?.isNotEmpty == true).toList();
    if (withCode.isEmpty) return;
    try {
      await _supabase.from('foods').upsert(withCode, onConflict: 'barcode');
    } catch (e, st) {
      // M25 · EA-I4-16: still never thrown (nothing waits for it), but no
      // longer dropped: a write that fails every time (RLS, a schema change)
      // was invisible, and offline lookups silently never warmed.
      reportError('NutritionService._cacheFoods', e, st);
    }
  }

  /// Barcode → nutrition. Checks the local `foods` table first, then falls back
  /// to OpenFoodFacts (and caches the hit). Returns {name, calories, protein,
  /// carbs, fat} per 100g, or null if not found anywhere. A value the product
  /// does not give is null: it was 0, and was logged (and cached) as 0.
  ///
  /// M17 · NUT-1: null means every source answered and none has the product
  /// (OpenFoodFacts answers one it does not know with a 404). Both sources
  /// ended in `catch (_) {}`, so a lookup that failed — offline, a server
  /// error — returned null too, and the scanner said "not found". A failure
  /// is now recorded; when nothing was found it is thrown, for the caller to
  /// say that the barcode could not be looked up.
  Future<Map<String, dynamic>?> lookupBarcode(String code) async {
    final searcher = _supabase.auth.currentUser?.id;
    Object? failure;
    StackTrace? failureStack;
    void failed(Object e, StackTrace s) {
      reportError('NutritionService.lookupBarcode', e, s);
      failure = e;
      failureStack = s;
    }

    try {
      final row = await _supabase
          .from('foods')
          .select('name, calories_per_100g, protein_per_100g, carbs_per_100g, fat_per_100g')
          .eq('barcode', code)
          .maybeSingle();
      if (row != null) {
        return {
          'name': row['name'],
          'calories': _known(row['calories_per_100g']),
          'protein': _known(row['protein_per_100g']),
          'carbs': _known(row['carbs_per_100g']),
          'fat': _known(row['fat_per_100g']),
        };
      }
    } catch (e, s) {
      failed(e, s);
    }
    try {
      final res = await _off.get(
        'https://world.openfoodfacts.org/api/v2/product/$code.json',
        queryParameters: {'fields': 'product_name,brands,nutriments'});
      final data = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (data is Map && data['status'] == 1 && data['product'] is Map) {
        final p = data['product'] as Map;
        final n = (p['nutriments'] as Map?) ?? {};
        final name = (p['product_name'] as String?)?.trim();
        if (name == null || name.isEmpty) return null;
        final cal = _known(n['energy-kcal_100g']);
        final protein = _known(n['proteins_100g']);
        final carbs = _known(n['carbohydrates_100g']);
        final fat = _known(n['fat_100g']);
        // Cache for instant/offline future lookups.
        _cacheFoods(searcher, [{
          'barcode': code, 'name': name,
          'brand': (p['brands'] as String?)?.split(',').first.trim(),
          'calories_per_100g': cal, 'protein_per_100g': protein,
          'carbs_per_100g': carbs, 'fat_per_100g': fat,
        }]);
        return {'name': name, 'calories': cal, 'protein': protein, 'carbs': carbs, 'fat': fat};
      }
    } on DioException catch (e, s) {
      // Its answer for a barcode it does not know: "product not found".
      if (e.response?.statusCode != 404) failed(e, s);
    } catch (e, s) {
      failed(e, s);
    }
    final error = failure;
    if (error != null) Error.throwWithStackTrace(error, failureStack!);
    return null;
  }

  /// Searches the cached `foods` table (previously-seen OpenFoodFacts hits +
  /// any seeded foods). Fast and works offline.
  ///
  /// M17 · NUT-2: a failed search is recorded and thrown (it returned [], as a
  /// search that found nothing).
  Future<List<Food>> searchFoodsCached(String query) async {
    if (query.trim().length < 2) return [];
    try {
      final rows = await _supabase
          .from('foods')
          .select('barcode,name,brand,calories_per_100g,protein_per_100g,carbs_per_100g,fat_per_100g')
          .ilike('name', '%${query.trim()}%')
          .limit(25);
      // M18 · CL-1: a value the row does not give is unknown (NaN, as the
      // barcode path's completion data), never 0: the barcode path caches
      // nulls on purpose, and they came back here as 0 and were logged.
      double v(dynamic x) => _known(x) ?? double.nan;
      return (rows as List).map((r) => Food(
        id: 'db_${r['barcode'] ?? r['name']}',
        name: r['name'] as String? ?? '',
        brand: r['brand'] as String? ?? 'Generic',
        calories: v(r['calories_per_100g']), protein: v(r['protein_per_100g']),
        carbs: v(r['carbs_per_100g']), fat: v(r['fat_per_100g']),
        fiber: 0, sugar: 0, servingSize: 100, servingUnit: 'g',
        barcode: r['barcode'] as String?,
      )).where((f) => f.name.isNotEmpty).toList();
    } catch (e, s) {
      reportError('NutritionService.searchFoodsCached', e, s);
      rethrow;
    }
  }

  /// Searches the OpenFoodFacts database (per-100g values) for `query`.
  /// M17 · NUT-2: a failed search is recorded and thrown (it returned []).
  Future<List<Food>> searchFoodsOnline(String query) async {
    if (query.trim().length < 2) return [];
    final searcher = _supabase.auth.currentUser?.id;
    try {
      final res = await _off.get(
        'https://world.openfoodfacts.org/cgi/search.pl',
        queryParameters: {
          'search_terms': query, 'search_simple': 1, 'action': 'process',
          'json': 1, 'page_size': 25,
          'fields': 'code,product_name,brands,nutriments',
        });
      final data = res.data is String ? jsonDecode(res.data as String) : res.data;
      final products = (data is Map ? data['products'] as List? : null) ?? const [];
      final out = <Food>[];
      final cache = <Map<String, dynamic>>[];
      for (final p in products) {
        if (p is! Map) continue;
        final name = (p['product_name'] as String?)?.trim();
        if (name == null || name.isEmpty) continue;
        final n = (p['nutriments'] as Map?) ?? {};
        // M18 · CL-1: read as the barcode path reads (`_known`): a value
        // given as text is unknown and no longer throws (one product's
        // "unknown" failed the whole search). A macro not given is unknown
        // (NaN), not 0: it was logged as 0 g. Fibre and sugar, not logged,
        // stay 0 when not given, as before.
        double nv(String k) => _known(n[k]) ?? 0;
        double macro(String k) => _known(n[k]) ?? double.nan;
        final cal = nv('energy-kcal_100g');
        if (cal <= 0) continue;
        out.add(Food(
          id: 'off_${p['code'] ?? name}',
          name: name,
          brand: (p['brands'] as String?)?.split(',').first.trim() ?? 'Generic',
          calories: cal, protein: macro('proteins_100g'),
          carbs: macro('carbohydrates_100g'), fat: macro('fat_100g'),
          fiber: nv('fiber_100g'), sugar: nv('sugars_100g'),
          servingSize: 100, servingUnit: 'g',
          barcode: p['code'] as String?,
        ));
        // As given: a barcode scanned later reads these, and a value not given
        // is not 0.
        final f = out.last;
        cache.add({
          'barcode': f.barcode, 'name': f.name, 'brand': f.brand,
          'calories_per_100g': f.calories,
          'protein_per_100g': _known(n['proteins_100g']),
          'carbs_per_100g': _known(n['carbohydrates_100g']),
          'fat_per_100g': _known(n['fat_100g']),
        });
      }
      // Cache the barcoded results for instant future lookups.
      _cacheFoods(searcher, cache);
      return out;
    } catch (e, s) {
      reportError('NutritionService.searchFoodsOnline', e, s);
      rethrow;
    }
  }
}
