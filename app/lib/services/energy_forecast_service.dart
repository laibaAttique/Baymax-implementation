import 'dart:math';

import '../models/health_profile.dart';
import '../utils/health_calc.dart';
import 'body_forecast_service.dart' show BodyForecastRules, ForecastPoint, ForecastReplay, OutlookCurve;
import 'calorie_optimizer.dart';

/// Module 11: calorie-based weight prediction ("energy balance").
///
/// Weight changes with the gap between calories eaten and calories used: about 7,700 kcal per kg (the same rule as the
/// Module 3 calorie target). This is a physiological model, not a trained one. It uses the user's own logs:
///   * calories eaten: the food log (days with at least 60 % of BMR logged count, as in Module 3),
///   * calories burned in workouts: completed workouts (users/{uid}/activity),
///   * the body's daily use: the Module 2 formula (Mifflin-St Jeor x activity level), corrected by the difference between
///     the workouts actually done and the ones planned, and then checked against the user's real weigh-ins with the Module 3
///     estimator ([estimateMaintenance]); when the weigh-ins disagree with the formula, the prediction follows the weigh-ins
///     (within the same safety limits).
/// As weight changes, the body uses fewer (or more) calories: 10 kcal per kg of BMR times the activity factor, so a
/// prediction levels off instead of falling in a straight line forever.
class EnergyRules {
  EnergyRules._();
  static const windowDays = 28;
  static const minIntakeDays = 7; // logged days needed for "like my last weeks"
  static const horizonDays = BodyForecastRules.horizonDays;
  static const goalSearchDays = 730; // goal dates are searched up to two years ahead
  static const bmrKcalPerKg = 10.0; // Mifflin-St Jeor weight coefficient
  static const fastLossKgPerWeek = 1.0;
  static const fastGainKgPerWeek = 0.5;
  static const minAgeYears = 18;
}

/// Where the calories eaten come from: the food log (when enough days are logged) or the diet plan's daily target.
enum MealSource { logged, plan }

DateTime _d(DateTime x) => DateTime.utc(x.year, x.month, x.day);

/// What the logs say for the [EnergyRules.windowDays] days up to [asOf].
class EnergyInputs {
  final DateTime asOf;
  final int days; // days in the window that count (from the first log, at most 28)
  final int intakeDays; // days with a complete food log
  final double? meanIntakeKcal;
  final int workoutsDone;
  final double exerciseKcalPerDay; // logged workout calories, averaged over [days]
  final double? plannedExerciseKcalPerDay;
  final int? planTargetKcal;
  final double startKg;
  final String startSource;
  final double formulaKcal; // Module 2 formula maintenance (BMR x activity factor)
  final double activityFactor;
  final CalorieEstimate check; // the formula checked against weigh-ins and food logs
  final double usedKcal; // daily use during the window, after the check

  const EnergyInputs({
    required this.asOf,
    required this.days,
    required this.intakeDays,
    required this.meanIntakeKcal,
    required this.workoutsDone,
    required this.exerciseKcalPerDay,
    required this.plannedExerciseKcalPerDay,
    required this.planTargetKcal,
    required this.startKg,
    required this.startSource,
    required this.formulaKcal,
    required this.activityFactor,
    required this.check,
    required this.usedKcal,
  });

  bool get checkedAgainstWeighIns => check.status == EstimateStatus.adapted || check.status == EstimateStatus.confirmsFormula;
  double get workoutDifferenceKcal => plannedExerciseKcalPerDay == null ? 0 : exerciseKcalPerDay - plannedExerciseKcalPerDay!;

  /// Logged meals when at least [EnergyRules.minIntakeDays] full days are logged, else the plan's target, else none.
  MealSource? get mealSource => intakeDays >= EnergyRules.minIntakeDays ? MealSource.logged : (planTargetKcal != null ? MealSource.plan : null);
}

/// Inputs from the user's logs, or a reason why no prediction can be made.
({EnergyInputs? inputs, String? reason}) energyInputs({
  required HealthProfile profile,
  required List<WeightPoint> weights,
  required Map<DateTime, double> intake,
  required Map<DateTime, int> workoutKcal,
  required DateTime asOf,
  int? planTargetKcal,
  double? plannedExerciseKcalPerDay,
}) {
  final age = profile.age;
  if (age == null || profile.heightCm <= 0 || profile.weightKg <= 0) {
    return (inputs: null, reason: 'Your health profile needs a date of birth, height and weight for the prediction.');
  }
  if (age < EnergyRules.minAgeYears) {
    return (inputs: null, reason: 'The calorie-based prediction is only for adults: while you are still growing, weight changes for other reasons.');
  }
  final t = _d(asOf);
  final windowStart = t.subtract(const Duration(days: EnergyRules.windowDays - 1));
  bool inWindow(DateTime d) => !_d(d).isBefore(windowStart) && !_d(d).isAfter(t);

  final logDates = [
    for (final d in intake.keys)
      if (inWindow(d)) _d(d),
    for (final d in workoutKcal.keys)
      if (inWindow(d)) _d(d),
  ]..sort();
  final start = logDates.isEmpty ? t : logDates.first;
  final days = t.difference(start).inDays + 1;

  final minDay = CalorieOptimizerRules.completeDayShareOfBmr * profile.bmr;
  final complete = [
    for (final e in intake.entries)
      if (inWindow(e.key) && e.value >= minDay) e.value,
  ];
  final mean = complete.isEmpty ? null : complete.reduce((a, b) => a + b) / complete.length;
  final done = [
    for (final e in workoutKcal.entries)
      if (inWindow(e.key) && e.value > 0) e.value,
  ];
  final exPerDay = done.fold(0, (s, k) => s + k) / days;

  final w = [
    for (final p in weights)
      if (inWindow(p.date)) p,
  ]..sort((a, b) => a.date.compareTo(b.date));
  var startKg = profile.weightKg;
  var startSource = 'your profile weight';
  final fit = w.length >= CalorieOptimizerRules.minWeighIns && _d(w.last.date).difference(_d(w.first.date)).inDays >= CalorieOptimizerRules.minSpanDays
      ? fitWeights(w)
      : null;
  if (fit != null) {
    startKg = fit.lastFitKg;
    startSource = 'the trend of your weigh-ins';
  } else if (w.isNotEmpty) {
    startKg = w.last.kg;
    startSource = 'your last weigh-in';
  }

  final formula = profile.tdee;
  final prior = formula + (plannedExerciseKcalPerDay == null ? 0 : exPerDay - plannedExerciseKcalPerDay);
  final check = estimateMaintenance(
    priorTdee: prior,
    bmr: profile.bmr,
    weights: w,
    intake: [
      for (final e in intake.entries)
        if (inWindow(e.key)) IntakeDay(_d(e.key), e.value),
    ],
    today: t,
  );
  return (
    inputs: EnergyInputs(
      asOf: t,
      days: days,
      intakeDays: complete.length,
      meanIntakeKcal: mean,
      workoutsDone: done.length,
      exerciseKcalPerDay: exPerDay,
      plannedExerciseKcalPerDay: plannedExerciseKcalPerDay,
      planTargetKcal: planTargetKcal,
      startKg: startKg,
      startSource: startSource,
      formulaKcal: formula,
      activityFactor: HealthCalc.activityFactor(profile.activityLevel),
      check: check,
      usedKcal: check.tdee,
    ),
    reason: null,
  );
}

class GoalEstimate {
  final double targetKg;
  final int? days; // middle estimate; null when not reached within two years at this pace
  final int? earliestDays, latestDays;
  final double levelsOffKg; // where weight settles if nothing changes
  final String message;
  const GoalEstimate({
    required this.targetKg,
    required this.days,
    required this.earliestDays,
    required this.latestDays,
    required this.levelsOffKg,
    required this.message,
  });
}

class EnergyForecast extends OutlookCurve {
  final MealSource mealSource;
  final bool allPlannedWorkouts; // "what if": planned workouts instead of the ones actually completed
  final EnergyInputs inputs;
  final double eatKcal; // calories eaten per day in this scenario
  final double useKcal; // calories used per day at the start
  final double uncertaintyKcal; // +- band on the daily balance
  @override
  final List<ForecastPoint> points;
  final GoalEstimate? goal;
  final List<String> warnings;

  const EnergyForecast({
    required this.mealSource,
    required this.allPlannedWorkouts,
    required this.inputs,
    required this.eatKcal,
    required this.useKcal,
    required this.uncertaintyKcal,
    required this.points,
    required this.goal,
    required this.warnings,
  });

  @override
  DateTime get anchor => inputs.asOf;
  double get balanceKcal => eatKcal - useKcal;
  double get kgPerWeek => (at(28).centreKg - at(0).centreKg) / 4;
}

/// Weight after each day, starting at [startKg], eating [eat] and using [use] kcal a day at the start weight.
List<double> _simulate(double startKg, double eat, double use, double activityFactor, int days) {
  final out = <double>[startKg];
  var kg = startKg;
  for (var i = 0; i < days; i++) {
    final usedToday = use + EnergyRules.bmrKcalPerKg * activityFactor * (kg - startKg);
    kg += (eat - usedToday) / CalorieOptimizerRules.kcalPerKg;
    out.add(kg);
  }
  return out;
}

int? _firstReach(List<double> path, double target, bool down) {
  for (var i = 1; i < path.length; i++) {
    if (down ? path[i] <= target : path[i] >= target) return i;
  }
  return null;
}

String _when(int days) => days < 14 ? '$days days' : (days < 120 ? '${(days / 7).round()} weeks' : '${(days / 30.4).round()} months');

/// The prediction: meals from [EnergyInputs.mealSource], workouts as actually completed (so every workout marked done
/// counts), or, with [allPlannedWorkouts], as if every planned workout were done, or, with [withoutWorkouts], as if none
/// had been done (the difference shows what the completed workouts are worth).
EnergyForecast? energyForecast(EnergyInputs x, {double? targetKg, String goal = '', bool allPlannedWorkouts = false, bool withoutWorkouts = false}) {
  final source = x.mealSource;
  if (source == null) return null;
  final recent = source == MealSource.logged;
  final eat = recent ? x.meanIntakeKcal! : x.planTargetKcal!.toDouble();
  final use = withoutWorkouts
      ? x.usedKcal - x.exerciseKcalPerDay
      : allPlannedWorkouts
      ? x.usedKcal - x.workoutDifferenceKcal
      : x.usedKcal;
  // Uncertainty of the daily balance: the formula (+-10 %) and, for logged meals, logging (+-10 %); the weigh-in check removes
  // part of both (dataShare), since it measures what the logs and the formula got wrong.
  final keep = 1 - x.check.dataShare;
  final f = CalorieOptimizerRules.formulaUncertainty * use, l = recent ? CalorieOptimizerRules.loggingUncertainty * eat : 0.0;
  final sigma = keep * sqrt(f * f + l * l);

  final n = EnergyRules.goalSearchDays;
  final mid = _simulate(x.startKg, eat, use, x.activityFactor, n);
  final lo = _simulate(x.startKg, eat - sigma, use, x.activityFactor, n);
  final hi = _simulate(x.startKg, eat + sigma, use, x.activityFactor, n);
  final points = [for (var d = 0; d <= EnergyRules.horizonDays; d++) ForecastPoint(d, x.asOf.add(Duration(days: d)), mid[d], lo[d], hi[d])];
  final levelsOff = x.startKg + (eat - use) / (EnergyRules.bmrKcalPerKg * x.activityFactor);

  GoalEstimate? g;
  if (targetKg != null && (targetKg - x.startKg).abs() >= 0.5) {
    final down = targetKg < x.startKg;
    final dMid = _firstReach(mid, targetKg, down);
    final dFast = _firstReach(down ? lo : hi, targetKg, down);
    final dSlow = _firstReach(down ? hi : lo, targetKg, down);
    final t = targetKg.toStringAsFixed(1);
    final String msg;
    if (dMid == null) {
      final away = down ? eat >= use : eat <= use;
      msg = away
          ? 'At this pace you are not moving toward $t kg.'
          : 'At this pace your weight would level off around ${levelsOff.toStringAsFixed(1)} kg, so $t kg would not be reached within two years.';
    } else {
      final range = dFast == null || dSlow == null || dFast == dSlow
          ? (dSlow == null ? ' (it could take more than two years)' : '')
          : ' (likely between ${_when(dFast)} and ${_when(dSlow)})';
      msg = 'At this pace you would reach $t kg in about ${_when(dMid)}$range.';
    }
    g = GoalEstimate(targetKg: targetKg, days: dMid, earliestDays: dFast, latestDays: dSlow, levelsOffKg: levelsOff, message: msg);
  }

  final warnings = <String>[];
  final perWeek = (mid[28] - mid[0]) / 4;
  if (perWeek < -EnergyRules.fastLossKgPerWeek) {
    warnings.add(
      'This is faster than the 0.5–1 kg a week usually advised. Losing weight this fast can cost muscle and energy; please talk to a doctor or dietitian.',
    );
  } else if (perWeek > EnergyRules.fastGainKgPerWeek) {
    warnings.add('This is faster weight gain than usual for building muscle (about 0.25–0.5 kg a week); much of it would likely be fat.');
  }
  if (recent && eat < _bmrAt(x)) {
    warnings.add(
      'Your logged meals are below what your body needs at rest. If that is really all you eat, please talk to a doctor or dietitian. If some meals were not logged, the prediction will be too low.',
    );
  }
  if (goal == 'Gain Muscle') {
    warnings.add('Scale weight cannot tell muscle from fat or water: strength and measurements show muscle gain better.');
  }
  return EnergyForecast(
    mealSource: source,
    allPlannedWorkouts: allPlannedWorkouts,
    inputs: x,
    eatKcal: eat,
    useKcal: use,
    uncertaintyKcal: sigma,
    points: points,
    goal: g,
    warnings: warnings,
  );
}

double _bmrAt(EnergyInputs x) => x.formulaKcal / x.activityFactor;

/// "Earlier prediction vs what happened": the prediction as it would have been made on an earlier
/// day, from the logs up to that day only, compared with the weigh-ins since. Nothing extra is stored.
ForecastReplay? replayEnergyForecast({
  required HealthProfile profile,
  required List<WeightPoint> weights,
  required Map<DateTime, double> intake,
  required Map<DateTime, int> workoutKcal,
  required DateTime today,
  int? planTargetKcal,
  double? plannedExerciseKcalPerDay,
  List<int> daysBack = const [30, 21, 14, 7],
}) {
  final t = _d(today);
  for (final back in daysBack) {
    final asOf = t.subtract(Duration(days: back));
    bool upTo(DateTime d) => !_d(d).isAfter(asOf);
    final r = energyInputs(
      profile: profile,
      weights: [
        for (final w in weights)
          if (upTo(w.date)) w,
      ],
      intake: {
        for (final e in intake.entries)
          if (upTo(e.key)) e.key: e.value,
      },
      workoutKcal: {
        for (final e in workoutKcal.entries)
          if (upTo(e.key)) e.key: e.value,
      },
      asOf: asOf,
      planTargetKcal: planTargetKcal,
      plannedExerciseKcalPerDay: plannedExerciseKcalPerDay,
    );
    final x = r.inputs;
    final f = x == null ? null : energyForecast(x);
    if (f == null) continue;
    final actual = [
      for (final w in weights)
        if (_d(w.date).isAfter(asOf) && !_d(w.date).isAfter(t)) w,
    ]..sort((a, b) => a.date.compareTo(b.date));
    if (actual.isEmpty) continue;
    return ForecastReplay(f, actual);
  }
  return null;
}
