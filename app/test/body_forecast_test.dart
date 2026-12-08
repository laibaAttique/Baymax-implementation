// Module 11: Predictive Body Transformation Engine (30-day weight outlook).
import 'dart:convert';
import 'dart:io';

import 'package:app/models/health_profile.dart';
import 'package:app/services/body_forecast_service.dart';
import 'package:app/services/calorie_optimizer.dart';
import 'package:app/theme/app_theme.dart';
import 'package:app/widgets/forecast_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _modelJson = File('assets/models/body_forecast_gbr.json').readAsStringSync();
final _model = BodyForecastModel.fromJsonString(_modelJson);
final _fixture = jsonDecode(File('test/fixtures/body_forecast_reference.json').readAsStringSync()) as Map<String, dynamic>;

/// The same trees with the gate forced open, to test the code path a model that passes its check would take.
BodyForecastModel _passingModel() {
  final j = jsonDecode(_modelJson) as Map<String, dynamic>;
  j['gate_passed'] = true;
  j['gate_reasons'] = <String>[];
  return BodyForecastModel.fromJsonString(jsonEncode(j));
}

HealthProfile _profile({
  String dob = '1995-05-05',
  String gender = 'Female',
  double height = 165,
  double weight = 72,
  String goal = 'Lose Weight',
  double target = 0,
}) => HealthProfile(
  fullName: 'T',
  dob: dob,
  gender: gender,
  heightValue: height,
  weightValue: weight,
  medicalConditions: const [],
  foodAllergies: const [],
  primaryGoal: goal,
  activityLevel: 'Moderately Active',
  workoutFrequency: 3,
  targetWeightValue: target,
);

final _today = DateTime(2026, 10, 14);

/// Weigh-ins every [step] days ending today, falling by [perDay] kg a day from [start].
List<WeightPoint> _series({int days = 28, int step = 2, double start = 72, double perDay = 0}) => [
  for (var d = days - 1; d >= 0; d -= step) WeightPoint(_today.subtract(Duration(days: d)), start + perDay * (days - 1 - d)),
];

Future<void> _pump(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: screen));
  await tester.pumpAndSettle();
}

void main() {
  group('feature parity with the Python training code (fixture from ml/body_forecast/make_test_fixture.py)', () {
    final today = DateTime.parse(_fixture['today'] as String);
    for (final c in (_fixture['cases'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'] as String, () {
        final p = c['profile'] as Map<String, dynamic>;
        final profile = _profile(dob: p['dob'] as String, gender: p['gender'] as String, height: (p['height_cm'] as num).toDouble());
        final weights = [for (final w in c['weights'] as List) WeightPoint(DateTime.parse(w[0] as String), (w[1] as num).toDouble())];
        final r = buildFeatures(profile: profile, weights: weights, asOf: today);
        if (c['features'] == null) {
          expect(r.features, isNull);
          expect(r.reason, contains('at least 4'));
          return;
        }
        final f = r.features!;
        (c['features'] as Map<String, dynamic>).forEach((k, v) => expect(f.values[k], closeTo((v as num).toDouble(), 1e-9), reason: k));
        expect(f.currentKg, closeTo((c['current_kg'] as num).toDouble(), 1e-9));
        (c['predictions'] as Map<String, dynamic>).forEach((h, v) {
          expect(_model.gbr.predict(f.vector(_model.gbr.features, int.parse(h))), closeTo((v as num).toDouble(), 1e-6), reason: 'day $h');
        });
      });
    }
  });

  group('model file and its evaluation', () {
    test('loads with the expected features, all four milestones and held-out metrics', () {
      expect(_model.gbr.features, containsAll(['age', 'male', 'height_cm', 'bmi', 'slope28_kg_week', 'horizon_days']));
      expect(_model.gbr.treeCount, greaterThan(0));
      expect([for (final m in _model.metrics) m.day], [7, 14, 21, 30]);
      expect(_model.people, 15);
      for (final m in _model.metrics) {
        expect(m.gbMae, greaterThan(0));
        expect(m.samples, greaterThan(100));
      }
      for (var h = 1; h <= 30; h++) {
        expect(_model.observedRangeKg[h], greaterThan(0), reason: 'range for day $h');
        expect(_model.modelBandKg[h], greaterThan(0));
      }
    });

    test('a model that did not pass its check carries the reasons, consistent with its own metrics', () {
      if (_model.gatePassed) {
        for (final m in _model.metrics) {
          expect(m.gbMae, lessThan(m.noChangeMae * 0.95));
          expect(m.gbMae, lessThan(m.trendMae));
        }
      } else {
        expect(_model.gateReasons, isNotEmpty);
        expect(_model.metrics.any((m) => m.gbMae > m.noChangeMae * 0.95 || m.gbMae >= m.trendMae || m.gbBeatsNoChange * 2 < m.people), isTrue);
      }
    });
  });

  group('outlook', () {
    test('when the model did not pass its check, the centre stays at the trend weight and the band is the measured range', () {
      final f = makeForecast(
        _model.gatePassed ? BodyForecastModel.fromJsonString(_modelJson.replaceFirst('"gate_passed":true', '"gate_passed":false')) : _model,
        buildFeatures(profile: _profile(), weights: _series(perDay: -0.05), asOf: _today).features!,
      );
      expect(f.source, ForecastSource.observedRange);
      expect(f.points, hasLength(31));
      for (final p in f.points.skip(1)) {
        expect(p.centreKg, closeTo(f.currentKg, 1e-12));
        expect(p.highKg - p.centreKg, closeTo(_model.observedRangeKg[p.day]!, 1e-12));
      }
      expect([for (final m in f.milestones) m.day], [7, 14, 21, 30]);
      expect(f.anchor, DateTime.utc(2026, 10, 13)); // last weigh-in
      expect(f.at(30).date, DateTime.utc(2026, 11, 12));
    });

    test('a model that passed its check is used for the centre, with its own error band', () {
      final m = _passingModel();
      final feats = buildFeatures(profile: _profile(), weights: _series(perDay: -0.05), asOf: _today).features!;
      final f = makeForecast(m, feats);
      expect(f.source, ForecastSource.gradientBoosting);
      expect(f.at(14).centreKg, closeTo(feats.currentKg + m.gbr.predict(feats.vector(m.gbr.features, 14)), 1e-9));
      expect(f.at(14).highKg - f.at(14).centreKg, closeTo(m.modelBandKg[14]!, 1e-12));
    });

    test('inputs outside the training data are flagged, not silently trusted', () {
      final f = makeForecast(
        _model,
        buildFeatures(
          profile: _profile(dob: '1940-01-01', gender: 'Other'),
          weights: _series(),
          asOf: _today,
        ).features!,
      );
      expect(f.outsideTrainingData, contains('age'));
      expect(f.outsideTrainingData.first, startsWith('sex'));
      final ok = makeForecast(
        _model,
        buildFeatures(
          profile: _profile(dob: '1990-01-01', gender: 'Male', height: 178, weight: 80),
          weights: _series(start: 80),
          asOf: _today,
        ).features!,
      );
      expect(ok.outsideTrainingData, isEmpty);
    });
  });

  group('missing data', () {
    test('no weigh-ins, too few, or too short a span give a reason instead of an outlook', () {
      expect(buildFeatures(profile: _profile(), weights: const [], asOf: _today).reason, contains('so far 0'));
      expect(buildFeatures(profile: _profile(), weights: _series(days: 28, step: 10), asOf: _today).reason, contains('so far 3'));
      expect(buildFeatures(profile: _profile(), weights: _series(days: 10, step: 1), asOf: _today).reason, contains('less than two weeks'));
    });

    test('weigh-ins older than 28 days do not count', () {
      final old = [for (var d = 60; d > 30; d -= 3) WeightPoint(_today.subtract(Duration(days: d)), 70)];
      expect(buildFeatures(profile: _profile(), weights: old, asOf: _today).features, isNull);
    });

    test('a profile without date of birth or height is reported, not guessed', () {
      expect(
        buildFeatures(
          profile: _profile(dob: ''),
          weights: _series(),
          asOf: _today,
        ).reason,
        contains('date of birth'),
      );
      expect(buildFeatures(profile: _profile(height: 0), weights: _series(), asOf: _today).reason, contains('height'));
    });

    test('two readings on one calendar day count once (the app stores one per day)', () {
      final w = [..._series(), WeightPoint(_today.subtract(const Duration(days: 1)).add(const Duration(hours: 9)), 72)]; // day 1 is already in the series
      expect(buildFeatures(profile: _profile(), weights: w, asOf: _today).features!.values['n_weigh_ins'], 14);
    });
  });

  group('earlier outlook vs actual (recomputed from stored weigh-ins)', () {
    test('compares the outlook from 30 days ago with the weigh-ins since', () {
      final w = _series(days: 58, step: 2, start: 72, perDay: 0);
      final r = replayEarlierForecast(model: _model, profile: _profile(), weights: w, today: _today)!;
      expect(DateTime.utc(_today.year, _today.month, _today.day).difference(r.forecast.anchor).inDays, inInclusiveRange(30, 31));
      expect(r.actual, isNotEmpty);
      expect(r.actual.every((a) => a.date.isAfter(r.forecast.anchor)), isTrue);
      expect(r.insideRange, r.actual.length); // flat weight stays inside the range
      expect(r.meanAbsErrorKg, closeTo(0, 1e-9));
    });

    test('a weight jump outside the range is counted as outside', () {
      final w = [
        ..._series(days: 58, step: 2, start: 72).where((p) => p.date.isBefore(_today.subtract(const Duration(days: 20)))),
        WeightPoint(_today.subtract(const Duration(days: 1)), 80),
      ];
      final r = replayEarlierForecast(model: _model, profile: _profile(), weights: w, today: _today)!;
      expect(r.insideRange, lessThan(r.actual.length));
    });

    test('nothing to compare without later weigh-ins', () {
      // 20 days of weigh-ins: no earlier day had the 14-day span an outlook needs.
      expect(replayEarlierForecast(model: _model, profile: _profile(), weights: _series(days: 20), today: _today), isNull);
    });
  });

  group('goal-aware wording', () {
    final f = makeForecast(_model, buildFeatures(profile: _profile(), weights: _series(), asOf: _today).features!);

    test('a target outside the 30-day range gets no date', () {
      final m = goalMessage(goal: 'Lose Weight', f: f, targetKg: 60);
      expect(m, contains('outside the 30-day range'));
      expect(m, contains('no date is given'));
    });

    test('a target inside the range is not presented as a promise', () {
      expect(goalMessage(goal: 'Lose Weight', f: f, targetKg: f.currentKg - 0.8), contains('not a promise'));
    });

    test('each goal gets its own message and none prescribes calories or exercise', () {
      final lose = goalMessage(goal: 'Lose Weight', f: f),
          gain = goalMessage(goal: 'Gain Muscle', f: f, targetKg: 80),
          keep = goalMessage(goal: 'Maintain & Stay Fit', f: f);
      expect(gain, contains('muscle from fat'));
      expect(keep, contains('staying fit'));
      expect({lose, gain, keep}, hasLength(3));
      for (final m in [lose, gain, keep]) {
        expect(m.toLowerCase(), isNot(contains('kcal')));
        expect(m.toLowerCase(), isNot(contains('calorie')));
        expect(m.toLowerCase(), isNot(contains('guarantee')));
      }
    });
  });

  group('chart', () {
    testWidgets('tapping the chart reads out that day', (tester) async {
      final f = makeForecast(_model, buildFeatures(profile: _profile(), weights: _series(), asOf: _today).features!);
      await _pump(
        tester,
        Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(20),
            child: ForecastChart(history: _series(), forecast: f),
          ),
        ),
      );
      expect(find.text('Tap the chart to read a day.'), findsOneWidget);
      final chart = find.descendant(of: find.byType(ForecastChart), matching: find.byType(GestureDetector)).first;
      final readout = find.byKey(const Key('forecast-readout'));
      await tester.tapAt(tester.getTopRight(chart) + const Offset(-2, 80)); // right edge
      await tester.pump();
      expect(tester.widget<Text>(readout).data, contains('(day 30)'));
      await tester.tapAt(tester.getTopLeft(chart) + const Offset(2, 80)); // left edge: the first weigh-in, before the outlook
      await tester.pump();
      expect(tester.widget<Text>(readout).data, contains('weighed 72.0 kg'));
    });
  });
}
