// Module 11: calorie-based (energy-balance) weight prediction from the user's own food log, workouts and weigh-ins.
// The logs below are hand-written test inputs.
import 'package:app/models/health_profile.dart';
import 'package:app/screens/analytics/body_transform_screen.dart';
import 'package:app/services/api_client.dart';
import 'package:app/services/calorie_optimizer.dart';
import 'package:app/services/energy_forecast_service.dart';
import 'package:app/theme/app_theme.dart';
import 'package:app/widgets/forecast_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _today = DateTime(2026, 10, 14);

// Female, 31, 165 cm, 72 kg, moderately active: BMR 1435 kcal, formula use 2225 kcal a day.
HealthProfile _profile({String dob = '1995-05-05', double weight = 72, String goal = 'Lose Weight', double target = 0}) => HealthProfile(
  fullName: 'T',
  dob: dob,
  gender: 'Female',
  heightValue: 165,
  weightValue: weight,
  medicalConditions: const [],
  foodAllergies: const [],
  primaryGoal: goal,
  activityLevel: 'Moderately Active',
  workoutFrequency: 3,
  targetWeightValue: target,
);

DateTime _ago(int d) => _today.subtract(Duration(days: d));
Map<DateTime, double> _eats(double kcal, {int days = 28, int from = 0}) => {for (var i = from; i < from + days; i++) _ago(i): kcal};
Map<DateTime, int> _workouts(int kcal, {int every = 2, int days = 28}) => {for (var i = 0; i < days; i += every) _ago(i): kcal};
List<WeightPoint> _weights(double start, double perDay, {int days = 28, int step = 2}) => [
  for (var d = days - 1; d >= 0; d -= step) WeightPoint(_ago(d), start + perDay * (days - 1 - d)),
];

EnergyInputs _inputs({
  HealthProfile? profile,
  List<WeightPoint> weights = const [],
  Map<DateTime, double>? intake,
  Map<DateTime, int> workouts = const {},
  int? planTarget,
  double? planned,
}) => energyInputs(
  profile: profile ?? _profile(),
  weights: weights,
  intake: intake ?? _eats(2225),
  workoutKcal: workouts,
  asOf: _today,
  planTargetKcal: planTarget,
  plannedExerciseKcalPerDay: planned,
).inputs!;

Future<void> _pump(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: AppTheme.lightTheme, home: screen));
  await tester.pumpAndSettle();
}

void main() {
  group('energy balance', () {
    test('eating what the body uses keeps weight steady', () {
      final f = energyForecast(_inputs(intake: _eats(2225)))!;
      expect(f.at(30).centreKg, closeTo(72, 0.05));
    });

    test('a 500 kcal daily deficit loses about 0.45 kg a week at first, and the curve flattens over time', () {
      final x = _inputs(intake: _eats(2225 - 500));
      final f = energyForecast(x)!;
      expect(f.balanceKcal, closeTo(-500, 2));
      expect(f.at(7).centreKg - 72, closeTo(-7 * 500 / 7700, 0.02));
      expect(f.kgPerWeek, lessThan(0));
      final first = 72 - f.at(15).centreKg, second = f.at(15).centreKg - f.at(30).centreKg;
      expect(second, lessThan(first)); // a lighter body uses less, so loss slows
      expect(f.goal, isNull); // no target set
    });

    test('the uncertainty band widens with time and contains the middle line', () {
      final f = energyForecast(_inputs(intake: _eats(1900)))!;
      for (final p in f.points) {
        expect(p.lowKg, lessThanOrEqualTo(p.centreKg + 1e-12));
        expect(p.highKg, greaterThanOrEqualTo(p.centreKg - 1e-12));
      }
      expect(f.at(30).highKg - f.at(30).lowKg, greaterThan(f.at(7).highKg - f.at(7).lowKg));
    });
  });

  group('inputs from the logs', () {
    test('days with only a snack logged do not count as eating days', () {
      final intake = {..._eats(2000, days: 10), ..._eats(300, days: 18, from: 10)};
      final x = _inputs(intake: intake);
      expect(x.intakeDays, 10);
      expect(x.meanIntakeKcal, 2000);
    });

    test('workout calories are averaged over the days since logging started', () {
      final x = _inputs(intake: _eats(2000, days: 14), workouts: _workouts(280, every: 2, days: 14));
      expect(x.days, 14);
      expect(x.workoutsDone, 7);
      expect(x.exerciseKcalPerDay, closeTo(7 * 280 / 14, 1e-9));
    });

    test('every workout marked done raises the calories used and lowers the predicted weight', () {
      final none = energyForecast(_inputs(intake: _eats(2000), planned: 140))!;
      final week = energyForecast(_inputs(intake: _eats(2000), workouts: _workouts(250, every: 1, days: 7), planned: 140))!;
      final more = energyForecast(_inputs(intake: _eats(2000), workouts: _workouts(250, every: 2, days: 28), planned: 140))!;
      expect(week.useKcal, greaterThan(none.useKcal));
      expect(more.useKcal, greaterThan(week.useKcal));
      expect(week.at(30).centreKg, lessThan(none.at(30).centreKg));
      expect(more.at(30).centreKg, lessThan(week.at(30).centreKg));
    });

    test('completed workouts count even when the meals come from the diet plan', () {
      final none = energyForecast(_inputs(intake: const {}, planTarget: 1725, planned: 140))!;
      final done = energyForecast(_inputs(intake: const {}, workouts: _workouts(250, every: 2, days: 14), planTarget: 1725, planned: 140))!;
      expect(none.mealSource, MealSource.plan);
      expect(done.at(30).centreKg, lessThan(none.at(30).centreKg));
    });

    test('"what if" all planned workouts were done swaps the completed workouts for the planned ones', () {
      final x = _inputs(intake: _eats(2000), workouts: _workouts(200, every: 7), planned: 120);
      expect(x.workoutDifferenceKcal, lessThan(0));
      final done = energyForecast(x)!, all = energyForecast(x, allPlannedWorkouts: true)!;
      expect(all.useKcal - done.useKcal, closeTo(-x.workoutDifferenceKcal, 1e-9));
      expect(all.at(30).centreKg, lessThan(done.at(30).centreKg));
    });

    test('start weight: weigh-in trend, else the last weigh-in, else the profile', () {
      expect(_inputs(weights: _weights(73, -0.02)).startSource, contains('trend'));
      expect(_inputs(weights: [WeightPoint(_ago(1), 71.4)]).startKg, 71.4);
      expect(_inputs().startKg, 72);
      expect(_inputs().startSource, contains('profile'));
    });

    test('meals: the food log once 7 days are logged, otherwise the diet plan, otherwise no prediction', () {
      expect(_inputs(intake: _eats(2000, days: 7), planTarget: 1725).mealSource, MealSource.logged);
      final x = _inputs(intake: _eats(2000, days: 5), planTarget: 1725);
      expect(x.mealSource, MealSource.plan);
      expect(energyForecast(x)!.eatKcal, 1725);
      final y = _inputs(intake: _eats(2000, days: 5));
      expect(y.mealSource, isNull);
      expect(energyForecast(y), isNull);
    });

    test('children and incomplete profiles get a reason, not a prediction', () {
      final kid = energyInputs(
        profile: _profile(dob: '2012-01-01'),
        weights: const [],
        intake: _eats(2000),
        workoutKcal: const {},
        asOf: _today,
      );
      expect(kid.inputs, isNull);
      expect(kid.reason, contains('only for adults'));
      final noDob = energyInputs(
        profile: _profile(dob: ''),
        weights: const [],
        intake: _eats(2000),
        workoutKcal: const {},
        asOf: _today,
      );
      expect(noDob.reason, contains('date of birth'));
    });
  });

  group('self-correction against real weigh-ins', () {
    test('weight falling faster than the logs explain: the body is assumed to use more, within the safety limit', () {
      final x = _inputs(intake: _eats(2000), weights: _weights(73, -0.1));
      expect(x.checkedAgainstWeighIns, isTrue);
      expect(x.check.status, EstimateStatus.adapted);
      expect(x.usedKcal, greaterThan(x.formulaKcal));
      expect(x.usedKcal, lessThanOrEqualTo(x.formulaKcal * 1.15 + 1e-9));
    });

    test('a personalised prediction has a narrower band than one from the formula alone', () {
      final plain = energyForecast(_inputs(intake: _eats(2225)))!;
      final checked = energyForecast(_inputs(intake: _eats(2225), weights: _weights(72, 0)))!;
      expect(plain.inputs.checkedAgainstWeighIns, isFalse);
      expect(checked.inputs.checkedAgainstWeighIns, isTrue);
      expect(checked.uncertaintyKcal, lessThan(plain.uncertaintyKcal));
    });
  });

  group('goal date', () {
    test('a reachable target gets a date and a range around it', () {
      final f = energyForecast(_inputs(intake: _eats(1725)), targetKg: 70)!;
      final g = f.goal!;
      expect(g.days, isNotNull);
      expect(g.days, inInclusiveRange(30, 40)); // 2 kg at roughly 0.45 kg a week
      expect(g.earliestDays!, lessThanOrEqualTo(g.days!));
      expect(g.latestDays == null || g.latestDays! >= g.days!, isTrue);
      expect(g.message, contains('about'));
    });

    test('a target beyond where weight levels off is not given a date', () {
      final f = energyForecast(_inputs(intake: _eats(2125)), targetKg: 60)!; // levels off around 65.5 kg
      expect(f.goal!.days, isNull);
      expect(f.goal!.message, contains('level off'));
    });

    test('moving away from the target says so', () {
      final f = energyForecast(_inputs(intake: _eats(2600)), targetKg: 65)!;
      expect(f.goal!.message, contains('not moving toward'));
    });
  });

  group('safety wording', () {
    test('very fast loss and eating below resting needs are flagged, without telling the user what to eat', () {
      final f = energyForecast(_inputs(intake: _eats(1000)))!;
      expect(f.warnings.join(' '), contains('faster than the 0.5–1 kg a week'));
      expect(f.warnings.join(' '), contains('below what your body needs at rest'));
      for (final w in f.warnings) {
        expect(w, isNot(contains('eat less')));
        expect(w, isNot(contains('kcal')));
      }
    });

    test('gaining muscle: scale weight is not presented as muscle', () {
      final f = energyForecast(
        _inputs(
          profile: _profile(goal: 'Gain Muscle'),
          intake: _eats(2500),
        ),
        goal: 'Gain Muscle',
      )!;
      expect(f.warnings.join(' '), contains('cannot tell muscle from fat'));
    });
  });

  group('earlier prediction vs what happened', () {
    test('a prediction from 30 days ago is compared with the weigh-ins since', () {
      final intake = _eats(2225, days: 58);
      final weights = _weights(72, 0, days: 58);
      final r = replayEnergyForecast(profile: _profile(), weights: weights, intake: intake, workoutKcal: const {}, today: _today)!;
      expect(DateTime.utc(2026, 10, 14).difference(r.forecast.anchor).inDays, 30);
      expect(r.actual, isNotEmpty);
      expect(r.insideRange, r.actual.length);
    });

    test('nothing to compare before there were a week of logs', () {
      expect(replayEnergyForecast(profile: _profile(), weights: _weights(72, 0), intake: _eats(2000, days: 6), workoutKcal: const {}, today: _today), isNull);
    });
  });

  group('screen', () {
    BodyTransformScreen screen({Map<DateTime, double>? intake, Map<DateTime, int>? workouts, int? plan = 1725}) => BodyTransformScreen(
      loader: () async => BodyTransformData(
        profile: _profile(target: 70),
        weights: _weights(72.5, -0.02, days: 58),
        intake: intake ?? _eats(1900, days: 58),
        workoutKcal: workouts ?? _workouts(250, every: 3, days: 58),
        planTargetKcal: plan,
        plannedExerciseKcalPerDay: 140,
        plannedWeekdays: const {0, 2, 4},
        today: _today,
      ),
    );

    testWidgets('one clean prediction: inputs, chart, change, goal, milestones, disclaimer; no AI model section', (tester) async {
      await _pump(tester, screen());
      expect(tester.takeException(), isNull);
      expect(find.text('Your 30-day prediction'), findsOneWidget);
      expect(find.textContaining('Meals logged: 1900 kcal/day'), findsOneWidget);
      expect(find.text('1 of 3 done'), findsOneWidget); // Wednesday 14 Oct done; Monday missed, Friday to come
      expect(find.textContaining('Your 10 workouts'), findsOneWidget);
      final chart = tester.widget<ForecastChart>(find.byType(ForecastChart).first);
      expect(chart.workouts, hasLength(10));
      expect(chart.comparison, isNotNull);
      expect(chart.plannedDays, [DateTime(2026, 10, 12), DateTime(2026, 10, 16)]);
      expect(find.byKey(const Key('change-line')), findsOneWidget);
      expect(find.byKey(const Key('goal-message')), findsOneWidget);
      expect(find.byKey(const Key('all-workouts-line')), findsOneWidget); // 10 done vs 140 kcal/day planned
      expect(find.textContaining('Gradient Boosting'), findsNothing);
      await tester.scrollUntilVisible(find.text('Day 30'), 300);
      await tester.scrollUntilVisible(find.byKey(const Key('forecast-disclaimer')), 300);
      expect(find.textContaining('not a guarantee'), findsOneWidget);
    });

    testWidgets('the calculation and the accuracy check open on tap', (tester) async {
      await _pump(tester, screen());
      await tester.scrollUntilVisible(find.byKey(const Key('calculation')), 300);
      await tester.tap(find.text('How it\'s calculated'));
      await tester.pumpAndSettle();
      expect(find.text('Workouts completed'), findsOneWidget);
      expect(find.text('1900 kcal/day'), findsOneWidget);
      await tester.scrollUntilVisible(find.byKey(const Key('accuracy')), 300);
      await tester.tap(find.text('How accurate it has been'));
      await tester.pumpAndSettle();
      expect(find.textContaining('weigh-ins since were inside the predicted range'), findsOneWidget);
    });

    testWidgets('more workouts done shows a lower weight in 30 days', (tester) async {
      String in30() => tester.widgetList<Text>(find.textContaining(' kg')).map((t) => t.data!).elementAt(1);
      await _pump(tester, screen(workouts: const {}));
      final before = double.parse(in30().split(' ').first);
      await tester.pumpWidget(const SizedBox()); // close the screen so it opens fresh
      await _pump(tester, screen(workouts: _workouts(300, every: 1, days: 58)));
      final after = double.parse(in30().split(' ').first);
      expect(after, lessThan(before));
    });

    testWidgets("marking this week's missed workout done updates the week, the chart and the effect", (tester) async {
      final before = _workouts(250, every: 3, days: 58);
      await _pump(tester, screen(workouts: before));
      final chart1 = tester.widget<ForecastChart>(find.byType(ForecastChart).first);
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, screen(workouts: {...before, DateTime(2026, 10, 12): 250}));
      expect(find.text('2 of 3 done'), findsOneWidget);
      expect(find.textContaining('Your 11 workouts'), findsOneWidget);
      final chart2 = tester.widget<ForecastChart>(find.byType(ForecastChart).first);
      expect(chart2.workouts, hasLength(11));
      expect(chart2.plannedDays, [DateTime(2026, 10, 16)]);
      expect(chart2.forecast.at(30).centreKg, lessThan(chart1.forecast.at(30).centreKg));
    });

    testWidgets('no workouts yet: the chart invites the user to mark one done', (tester) async {
      await _pump(tester, screen(workouts: const {}));
      expect(find.textContaining('Mark a workout done'), findsOneWidget);
      expect(find.text('0 of 3 done'), findsOneWidget);
    });

    testWidgets('no meals logged and no diet plan: a reason and progress toward a week of logs', (tester) async {
      await _pump(tester, screen(intake: _eats(1900, days: 3), plan: null));
      expect(find.textContaining('Log your meals on at least 7 days'), findsOneWidget);
      expect(find.text('Days with meals logged: 3 of 7'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    });

    testWidgets('meals not logged yet: the diet plan is used and the screen says so', (tester) async {
      await _pump(tester, screen(intake: const {}));
      expect(find.textContaining('Diet plan: 1725 kcal/day'), findsOneWidget);
    });

    testWidgets('a loading error shows a retry message', (tester) async {
      await _pump(tester, BodyTransformScreen(loader: () async => throw const ApiException('Complete your health profile first.')));
      expect(find.text('Complete your health profile first.'), findsOneWidget);
    });
  });
}
