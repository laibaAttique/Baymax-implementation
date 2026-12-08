// Allergy & Ingredient Scanner (report Module 10): label parsing, RapidFuzz-compatible matching, allergy retrieval
// from the health profile, and the scanner/result screens. OCR itself runs on the backend (backend/test/scan.test.js);
// here it is replaced by a fake that returns text, so no network or Google credential is involved.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Point;
import 'dart:typed_data';

import 'package:app/models/health_profile.dart';
import 'package:app/screens/allergy/allergen_result_screen.dart';
import 'package:app/screens/allergy/allergy_scanner.dart';
import 'package:app/services/allergen_matcher.dart';
import 'package:app/services/api_client.dart' show ApiException;
import 'package:app/services/ingredient_parser.dart';
import 'package:app/services/ocr_service.dart';
import 'package:app/services/on_device_ocr.dart';
import 'package:app/services/user_allergies.dart';
import 'package:app/theme/app_theme.dart';
import 'package:app/utils/fuzzy.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

/// The text of the backend's hand-written Vision fixture (backend/test/fixtures/vision_label_response.json).
const visionFixtureText = 'INGREDIENTS: Wheat flour, sugar, vegetable oil (palm), skimmed mi1k powder (8%), soy lecithin (E322), salt.\n'
    'May contain traces of peanuts.\nNutrition information per 100 g\n';

// A valid 1x1 PNG.
final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');

UserAllergyService allergiesFrom(List<String> saved) =>
    UserAllergyService(fetchProfile: () async => {'foodAllergies': saved}, sessionProfile: () => null);

Future<void> pump(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(1170, 2532); // 390x844 logical @3x
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: screen));
  await tester.pumpAndSettle();
}

void main() {
  group('RapidFuzz-compatible scorers', () {
    final fixture = jsonDecode(File('test/fixtures/rapidfuzz_reference.json').readAsStringSync()) as Map<String, dynamic>;
    final pairs = (fixture['pairs'] as List).cast<Map<String, dynamic>>();

    test('reference was produced by the real RapidFuzz library', () {
      expect(fixture['rapidfuzz_version'], isNotEmpty);
      expect(pairs.length, greaterThan(400));
    });

    test('Fuzzy.ratio equals rapidfuzz.fuzz.ratio on every reference pair', () {
      for (final p in pairs) {
        expect(Fuzzy.ratio(p['a'] as String, p['b'] as String), closeTo((p['ratio'] as num).toDouble(), 1e-4), reason: '${p['a']} | ${p['b']}');
      }
    });

    test('Fuzzy.partialRatio equals rapidfuzz.fuzz.partial_ratio on every reference pair', () {
      for (final p in pairs) {
        expect(Fuzzy.partialRatio(p['a'] as String, p['b'] as String), closeTo((p['partial_ratio'] as num).toDouble(), 1e-4),
            reason: '${p['a']} | ${p['b']}');
      }
    });
  });

  group('Ingredient parser', () {
    test('takes the list after the heading and stops at the nutrition panel', () {
      final p = IngredientParser.parse(visionFixtureText);
      expect(p.headingFound, isTrue);
      expect(p.ingredients, ['Wheat flour', 'sugar', 'vegetable oil', 'palm', 'skimmed mi1k powder', 'soy lecithin', 'E322', 'salt']);
      expect(p.precautions, ['May contain traces of peanuts.']);
      expect(p.ingredients.any((i) => i.toLowerCase().contains('nutrition')), isFalse);
    });

    test('re-joins words hyphenated across lines and ignores nutrition lines', () {
      final p = IngredientParser.parse('Nutrition facts\nCalories 120\nIngredients: whole whe-\nat flour, sugar,\nsalt\nProtein 3 g');
      expect(p.ingredients, ['whole wheat flour', 'sugar', 'salt']);
    });

    test('drops percentages and "2% or less of" clauses', () {
      final p = IngredientParser.parse('Ingredients: corn (62%), sugar, contains 2% or less of: salt, soy lecithin.');
      expect(p.ingredients, ['corn', 'sugar', 'salt', 'soy lecithin']);
      expect(p.declarations, isEmpty, reason: '"contains 2% or less of" is not an allergen statement');
    });

    test('separates the label\'s allergen statement and precautionary statements', () {
      final p = IngredientParser.parse('Ingredients: sugar, cocoa mass, emulsifier. Contains: milk, soy. '
          'Produced in a factory that also handles nuts. Best before: see lid');
      expect(p.ingredients, ['sugar', 'cocoa mass', 'emulsifier']);
      expect(p.declarations, ['milk', 'soy']);
      expect(p.precautions, ['Produced in a factory that also handles nuts.']);
    });

    test('"Allergy advice:" statements before the heading are kept', () {
      final p = IngredientParser.parse('ALLERGY ADVICE: Contains wheat and egg. INGREDIENTS: flour, eggs, water');
      expect(p.declarations, ['wheat', 'egg']);
      expect(p.ingredients, ['flour', 'eggs', 'water']);
    });

    test('without a heading all readable text is used, duplicates removed', () {
      final p = IngredientParser.parse('Sugar, MILK, salt, milk');
      expect(p.headingFound, isFalse);
      expect(p.ingredients, ['Sugar', 'MILK', 'salt']);
    });

    test('text with no ingredients gives an empty result', () {
      expect(IngredientParser.parse('').isEmpty, isTrue);
      expect(IngredientParser.parse('12345 ### 100 g').isEmpty, isTrue);
    });
  });

  group('Allergen matching', () {
    test('Vision fixture text: wheat, OCR-damaged milk and soy found; peanuts only as a precaution', () {
      final r = AllergenMatcher.analyze(visionFixtureText, ['Gluten', 'Dairy', 'Soy', 'Nuts'], ocrConfidence: 0.95);
      expect(r.allergensFound, {'Gluten', 'Dairy', 'Soy'});
      expect(r.traceAllergens, {'Nuts'});
      expect(r.verdict, ScanVerdict.allergenMatch);
      final milk = r.directMatches.firstWhere((m) => m.hit.allergen == 'Dairy');
      expect(milk.ingredient, 'skimmed mi1k powder');
    });

    test('ingredient words fused by OCR are a possible match', () {
      final r = AllergenMatcher.analyze('Ingredients: wheatflour, skimmilk, sugar', ['Gluten', 'Dairy']);
      expect(r.allergensFound, {'Gluten', 'Dairy'});
      expect(r.ingredients[0].hits.single.kind, MatchKind.embedded);
      expect(r.ingredients[1].hits.single.kind, MatchKind.embedded);
      expect(r.ingredients[2].flagged, isFalse);
    });

    test('spelling variations carry the RapidFuzz ratio as their score', () {
      final hit = AllergenMatcher.matchOne('roasted peanul pieces', 'Nuts')!;
      expect(hit.kind, MatchKind.fuzzy);
      expect(hit.score, closeTo(83.33, 0.01));
      expect(AllergenMatcher.matchOne('texturd vegetable protien', 'Soy')?.kind, MatchKind.fuzzy);
    });

    test('the edit budget stops look-alikes that RapidFuzz alone would pass (almond/salmon = 83)', () {
      expect(Fuzzy.ratio('almond', 'salmon'), greaterThan(AllergenMatcher.minWordRatio));
      expect(AllergenMatcher.matchOne('smoked salmon', 'Nuts'), isNull);
      expect(AllergenMatcher.matchOne('sunflower lecithin', 'Soy'), isNull);
      expect(AllergenMatcher.matchOne('buckwheat', 'Gluten'), isNull);
      expect(AllergenMatcher.matchOne('cocoabutter', 'Dairy'), isNull);
    });

    test('lactose-free milk is still dairy; a nut-free statement is not a nut warning', () {
      expect(AllergenMatcher.matchOne('lactose free milk', 'Dairy')?.exact, isTrue);
      final r = AllergenMatcher.analyze('Ingredients: oats, honey. Made in a nut-free facility.', ['Nuts']);
      expect(r.precautions.single.flagged, isFalse);
      expect(r.verdict, ScanVerdict.noMatch);
    });

    test('a precaution that names an allergy is a precautionary warning, not an ingredient match', () {
      final r = AllergenMatcher.analyze('Ingredients: rice, salt. May contain traces of milk.', ['Dairy']);
      expect(r.hasDirectHit, isFalse);
      expect(r.verdict, ScanVerdict.precautionMatch);
      expect(r.precautions.single.statement, 'May contain traces of milk.');
    });

    test('"Contains:" statement on the label counts as a direct match', () {
      final r = AllergenMatcher.analyze('Ingredients: sugar, cocoa. Contains: milk.', ['Dairy']);
      expect(r.verdict, ScanVerdict.allergenMatch);
      expect(r.directMatches.single.ingredient, 'milk');
    });

    test('missing or unnamed allergies are reported, never guessed', () {
      final none = AllergenMatcher.analyze('Ingredients: milk, sugar', const ['None']);
      expect(none.verdict, ScanVerdict.noAllergiesSaved);
      expect(none.ingredients.any((i) => i.flagged), isFalse);
      final other = AllergenMatcher.analyze('Ingredients: milk, sugar', const ['Other']);
      expect(other.hasUnnamedAllergy, isTrue);
      expect(other.userAllergies, isEmpty);
    });

    test('text without ingredients is its own verdict; low OCR confidence is flagged', () {
      final r = AllergenMatcher.analyze('100 g 250 kcal', ['Dairy'], ocrConfidence: 0.42);
      expect(r.verdict, ScanVerdict.noIngredients);
      expect(r.lowOcrConfidence, isTrue);
      expect(AllergenMatcher.analyze('Ingredients: rice', ['Dairy'], ocrConfidence: 0.93).lowOcrConfidence, isFalse);
    });
  });

  group('Saved allergies come from the health profile', () {
    test('uses the profile already loaded in the session without a database read', () async {
      var reads = 0;
      final s = UserAllergyService(
        fetchProfile: () async {
          reads++;
          return null;
        },
        sessionProfile: () => HealthProfile(foodAllergies: const ['Dairy', 'Other']),
      );
      final a = await s.load();
      expect(a.status, AllergyLoadStatus.loaded);
      expect(a.named, ['Dairy']);
      expect(a.hasUnnamed, isTrue);
      expect(reads, 0);
    });

    test('reads users/{uid}/profile when the session has no profile yet', () async {
      final a = await allergiesFrom(const ['Nuts', 'Soy']).load();
      expect(a.named, ['Nuts', 'Soy']);
    });

    test('no profile and database errors are distinct states', () async {
      expect((await UserAllergyService(fetchProfile: () async => null, sessionProfile: () => null).load()).status, AllergyLoadStatus.noProfile);
      final failed = await UserAllergyService(
        fetchProfile: () async => throw const ApiException('Could not reach the database. Check your internet connection.'),
        sessionProfile: () => null,
      ).load();
      expect(failed.status, AllergyLoadStatus.error);
      expect(failed.error, contains('Could not reach the database'));
    });

    test('loaded allergies cannot be modified', () async {
      final a = await allergiesFrom(const ['Dairy']).load();
      expect(() => a.saved.add('Nuts'), throwsUnsupportedError);
    });
  });

  group('Result screen', () {
    testWidgets('allergen match: dialog, red banner naming ingredient and allergy, red/green rows, disclaimer', (tester) async {
      final r = AllergenMatcher.analyze(visionFixtureText, ['Dairy', 'Nuts']);
      await pump(tester, AllergenResultScreen(result: r));
      expect(find.text('POSSIBLE ALLERGEN MATCH'), findsOneWidget);
      await tester.tap(find.text('OK, Got It'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('1 possible allergen match'), findsOneWidget);
      expect(find.text('Warning: possible allergen'), findsOneWidget);
      expect(find.textContaining('"skimmed mi1k powder" may match your Dairy allergy'), findsOneWidget);
      expect(find.text('Precautionary statements'), findsOneWidget);
      expect(find.textContaining('mentions your Nuts allergy'), findsOneWidget);
      expect(find.byIcon(Icons.error_rounded), findsWidgets); // red rows
      expect(find.byIcon(Icons.check_circle_rounded), findsWidgets); // green rows
      expect(find.textContaining('No match does not mean a product is safe'), findsOneWidget);
      expect(find.textContaining('Recommendation'), findsNothing);
      expect(find.textContaining('alternatives'), findsNothing);
    });

    testWidgets('no match never claims the product is safe', (tester) async {
      await pump(tester, AllergenResultScreen(result: AllergenMatcher.analyze('Ingredients: rice, salt, water', ['Dairy'])));
      expect(find.text('No match found'), findsOneWidget);
      expect(find.textContaining('does not guarantee'), findsOneWidget);
      for (final claim in ['Safe', 'No allergens found', 'Safe to eat', 'This product is safe']) {
        expect(find.text(claim), findsNothing);
      }
      expect(find.byIcon(Icons.verified_rounded), findsNothing);
    });

    testWidgets('precaution-only label shows an amber warning without the alert dialog', (tester) async {
      await pump(tester, AllergenResultScreen(result: AllergenMatcher.analyze('Ingredients: rice. May contain traces of milk.', ['Dairy'])));
      expect(find.text('POSSIBLE ALLERGEN MATCH'), findsNothing);
      expect(find.text('Precautionary warning'), findsOneWidget);
      expect(find.text('May contain traces of milk.'), findsOneWidget);
    });

    testWidgets('no saved allergies, no ingredient list, low confidence and "Other" are explained', (tester) async {
      await pump(tester, AllergenResultScreen(result: AllergenMatcher.analyze('Ingredients: milk', const ['Other'])));
      expect(find.text('No saved allergies to check'), findsOneWidget);
      expect(find.textContaining('"Other" without a name'), findsOneWidget);

      await pump(tester, AllergenResultScreen(result: AllergenMatcher.analyze('250 kcal 100 g', ['Dairy'], ocrConfidence: 0.4)));
      expect(find.text('No ingredient list found'), findsOneWidget);
      expect(find.textContaining('hard to read'), findsOneWidget);
    });

    testWidgets('"Scan another product" returns to the scanner', (tester) async {
      bool? popped;
      await pump(tester, Builder(builder: (context) {
        return Scaffold(body: Center(child: TextButton(
          onPressed: () async {
            popped = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => AllergenResultScreen(result: AllergenMatcher.analyze('Ingredients: rice', ['Dairy']))));
          },
          child: const Text('open'),
        )));
      }));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Scan another product'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Scan another product'));
      await tester.pumpAndSettle();
      expect(popped, isTrue);
    });
  });

  group('Scanner screen', () {
    testWidgets('shows the saved allergies from the profile and asks for none', (tester) async {
      await pump(tester, AllergyScanner(allergyService: allergiesFrom(const ['Dairy', 'Nuts']), ocr: (_) async => const OcrResult('')));
      expect(find.text('Dairy'), findsOneWidget);
      expect(find.text('Nuts'), findsOneWidget);
      expect(find.textContaining('From your health profile'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget, reason: 'only the ingredient text box; no allergy input');
      expect(find.text('No photo yet'), findsOneWidget);
    });

    testWidgets('photo → preview with scanning indicator → results → scan another', (tester) async {
      final ocr = Completer<OcrResult>();
      Uint8List? sent;
      await pump(tester, AllergyScanner(
        allergyService: allergiesFrom(const ['Dairy']),
        pickImage: (_) async => LabelPhoto(png, path: 'label.png'),
        ocr: (photo) {
          sent = photo.bytes;
          return ocr.future;
        },
      ));
      await tester.tap(find.text('Camera'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Reading the label…'), findsOneWidget);
      expect(find.bySemanticsLabel('Photo of the product label'), findsOneWidget);
      expect(sent, png);

      ocr.complete(const OcrResult('Ingredients: sugar, milk powder', confidence: 0.96));
      await tester.pumpAndSettle();
      expect(find.text('POSSIBLE ALLERGEN MATCH'), findsOneWidget);
      await tester.tap(find.text('OK, Got It'));
      await tester.pumpAndSettle();
      expect(find.textContaining('"milk powder" may match your Dairy allergy'), findsOneWidget);

      await tester.ensureVisible(find.text('Scan another product'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Scan another product'));
      await tester.pumpAndSettle();
      expect(find.text('Allergy scanner'), findsOneWidget);
      expect(find.text('No photo yet'), findsOneWidget);
    });

    testWidgets('a photo without text explains how to retake it', (tester) async {
      await pump(tester, AllergyScanner(allergyService: allergiesFrom(const ['Dairy']), pickImage: (_) async => LabelPhoto(png, path: 'label.png'), ocr: (_) async => const OcrResult('  ')));
      await tester.tap(find.text('Gallery'));
      await tester.pumpAndSettle();
      expect(find.text('No text found in this photo'), findsOneWidget);
      expect(find.text('Retake'), findsOneWidget);
    });

    testWidgets('OCR failure shows the server reason and retries with the same photo', (tester) async {
      var calls = 0;
      await pump(tester, AllergyScanner(
        allergyService: allergiesFrom(const ['Dairy']),
        pickImage: (_) async => LabelPhoto(png, path: 'label.png'),
        ocr: (_) async {
          calls++;
          if (calls == 1) throw const ApiException('Label scanning is not configured on the server.', statusCode: 503);
          return const OcrResult('Ingredients: rice');
        },
      ));
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      expect(find.text('Label scanning is unavailable'), findsOneWidget);
      expect(find.textContaining('not configured on the server'), findsOneWidget);

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('No match found'), findsOneWidget);
    });

    testWidgets('if the saved allergies cannot be loaded, the label is not checked', (tester) async {
      var ocrCalls = 0;
      await pump(tester, AllergyScanner(
        allergyService: UserAllergyService(
          fetchProfile: () async => throw const ApiException('Could not reach the database. Check your internet connection.'),
          sessionProfile: () => null,
        ),
        pickImage: (_) async => LabelPhoto(png, path: 'label.png'),
        ocr: (_) async {
          ocrCalls++;
          return const OcrResult('Ingredients: milk');
        },
      ));
      expect(find.text('Retry'), findsOneWidget);
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      expect(find.text('Could not load your saved allergies'), findsOneWidget);
      expect(ocrCalls, 0);
      expect(find.text('POSSIBLE ALLERGEN MATCH'), findsNothing);
    });

    testWidgets('typed ingredients are checked against the saved allergies too', (tester) async {
      await pump(tester, AllergyScanner(allergyService: allergiesFrom(const ['Nuts']), ocr: (_) async => const OcrResult('')));
      await tester.enterText(find.byType(TextField), 'Ingredients: oats, almonds, honey');
      await tester.ensureVisible(find.text('Check ingredients'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Check ingredients'));
      await tester.pumpAndSettle();
      expect(find.text('POSSIBLE ALLERGEN MATCH'), findsOneWidget);
    });
  });

  group('On-device OCR (Google ML Kit)', () {
    TextElement word(String t, double? c) =>
        TextElement(text: t, symbols: const [], boundingBox: Rect.zero, recognizedLanguages: const [], cornerPoints: const <Point<int>>[], confidence: c, angle: 0);
    TextLine line(List<TextElement> e) => TextLine(
        text: e.map((x) => x.text).join(' '), elements: e, boundingBox: Rect.zero, recognizedLanguages: const [], cornerPoints: const <Point<int>>[], confidence: null, angle: 0);
    TextBlock block(List<TextLine> l) =>
        TextBlock(text: l.map((x) => x.text).join('\n'), lines: l, boundingBox: Rect.zero, recognizedLanguages: const [], cornerPoints: const <Point<int>>[]);

    test('is the default engine (free, no key, photo stays on the phone)', () {
      expect(OcrConfig.engine, OcrEngine.onDevice);
    });

    test('ML Kit result becomes text plus mean word confidence', () {
      final r = RecognizedText(text: 'INGREDIENTS: milk\nsugar', blocks: [
        block([line([word('INGREDIENTS:', 0.9), word('milk', 0.7)]), line([word('sugar', 0.8)])]),
      ]);
      final o = OnDeviceOcr.fromRecognizedText(r);
      expect(o.text, 'INGREDIENTS: milk\nsugar');
      expect(o.confidence, closeTo(0.8, 1e-9));
    });

    test('iOS (no confidence) and empty photos give a null confidence', () {
      final ios = OnDeviceOcr.fromRecognizedText(RecognizedText(text: 'salt', blocks: [block([line([word('salt', null)])])]));
      expect(ios.confidence, isNull);
      final empty = OnDeviceOcr.fromRecognizedText(RecognizedText(text: '', blocks: const []));
      expect(empty.hasText, isFalse);
      expect(empty.confidence, isNull);
    });

    testWidgets('an on-device OCR failure is explained, with retake', (tester) async {
      await pump(tester, AllergyScanner(
        allergyService: allergiesFrom(const ['Dairy']),
        pickImage: (_) async => LabelPhoto(png, path: 'label.png'),
        ocr: (_) async => throw const OcrException('The phone could not read this photo. Try another photo.'),
      ));
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      expect(find.text('This photo could not be read'), findsOneWidget);
      expect(find.text('Retake'), findsOneWidget);
    });
  });
}
