import 'dart:math';

import 'package:flutter/services.dart' show rootBundle;

import '../models/health_profile.dart';
import 'calorie_optimizer.dart' show WeightPoint;
import 'ml/gradient_boosting_model.dart';

/// Module 11: 30-day body-weight outlook.
///
/// The Gradient Boosting model is trained in `ml/body_forecast/train.py` on PMData (15 real people's weigh-in histories)
/// and checked on people it never saw. It is used only if it passed that check (`gate_passed` in the model file). If it did
/// not, the app shows the range of change that real people's weight actually moved within over the same number of days,
/// centred on the user's current trend weight, and says plainly that it is not a model prediction.
///
/// Feature arithmetic here must match `anchor_features()` in train.py (checked by test/body_forecast_test.dart).
class BodyForecastRules {
  static const windowDays = 28;
  static const minWeighIns = 4;
  static const minSpanDays = 14;
  static const horizonDays = 30;
  static const milestones = [7, 14, 21, 30];
  static const modelAsset = 'assets/models/body_forecast_gbr.json';
}

enum ForecastSource { gradientBoosting, observedRange }

class ForecastPoint {
  final int day; // days after the anchor
  final DateTime date;
  final double centreKg, lowKg, highKg;
  const ForecastPoint(this.day, this.date, this.centreKg, this.lowKg, this.highKg);
}

/// A day-by-day weight outlook (day 0 = [anchor]): shared by the Gradient Boosting outlook and the calorie-based prediction.
abstract class OutlookCurve {
  const OutlookCurve();
  DateTime get anchor;
  List<ForecastPoint> get points;
  ForecastPoint at(int day) => points[day];
  List<ForecastPoint> get milestones => [
    for (final d in BodyForecastRules.milestones)
      if (d < points.length) points[d],
  ];
}

class MilestoneMetrics {
  final int day, samples, people;
  final double gbMae, gbRmse, gbR2, noChangeMae, noChangeR2, trendMae, trendR2;
  final int gbBeatsNoChange, gbBeatsTrend;
  const MilestoneMetrics({
    required this.day,
    required this.samples,
    required this.people,
    required this.gbMae,
    required this.gbRmse,
    required this.gbR2,
    required this.noChangeMae,
    required this.noChangeR2,
    required this.trendMae,
    required this.trendR2,
    required this.gbBeatsNoChange,
    required this.gbBeatsTrend,
  });
}

/// The bundled model file: trees plus the evaluation the training script stored with them.
class BodyForecastModel {
  final GradientBoostingModel gbr;
  final bool gatePassed;
  final List<String> gateReasons;
  final Map<int, double> modelBandKg; // 80 % of held-out model errors were within +- this
  final Map<int, double> observedRangeKg; // 80 % of real changes were within +- this
  final Map<String, List<double>> featureRanges;
  final List<MilestoneMetrics> metrics;
  final int people;
  final String dataset;

  BodyForecastModel._(
    this.gbr,
    this.gatePassed,
    this.gateReasons,
    this.modelBandKg,
    this.observedRangeKg,
    this.featureRanges,
    this.metrics,
    this.people,
    this.dataset,
  );

  factory BodyForecastModel.fromJsonString(String source) {
    final gbr = GradientBoostingModel.fromJsonString(source);
    final j = gbr.metadata;
    Map<int, double> byDay(String key) => {for (final e in (j[key] as Map<String, dynamic>).entries) int.parse(e.key): (e.value as num).toDouble()};
    final m = j['metrics'] as Map<String, dynamic>;
    double d(Map v, String k) => (v[k] as num).toDouble();
    return BodyForecastModel._(
      gbr,
      j['gate_passed'] == true,
      [for (final r in (j['gate_reasons'] as List? ?? const [])) r as String],
      byDay('interval_p80_kg_by_horizon'),
      byDay('no_change_range_p80_kg_by_horizon'),
      {
        for (final e in (j['feature_ranges'] as Map<String, dynamic>).entries) e.key: [for (final v in e.value as List) (v as num).toDouble()],
      },
      [
        for (final e in m.entries)
          () {
            final v = e.value as Map<String, dynamic>;
            final gb = v['gradient_boosting'] as Map, nc = v['no_change'] as Map, tl = v['trend_line'] as Map;
            return MilestoneMetrics(
              day: int.parse(e.key),
              samples: (v['samples'] as num).toInt(),
              people: (v['people'] as num).toInt(),
              gbMae: d(gb, 'mae'),
              gbRmse: d(gb, 'rmse'),
              gbR2: d(gb, 'r2'),
              noChangeMae: d(nc, 'mae'),
              noChangeR2: d(nc, 'r2'),
              trendMae: d(tl, 'mae'),
              trendR2: d(tl, 'r2'),
              gbBeatsNoChange: (v['people_where_gb_beats_no_change'] as num).toInt(),
              gbBeatsTrend: (v['people_where_gb_beats_trend'] as num).toInt(),
            );
          }(),
      ]..sort((a, b) => a.day.compareTo(b.day)),
      (j['people'] as num?)?.toInt() ?? 0,
      j['dataset'] as String? ?? '',
    );
  }

  static BodyForecastModel? _cached;
  static Future<BodyForecastModel> load() async => _cached ??= BodyForecastModel.fromJsonString(await rootBundle.loadString(BodyForecastRules.modelAsset));
}

/// Inputs computed from the user's own data, in the model's feature order.
class ForecastFeatures {
  final Map<String, double> values;
  final double currentKg; // value of the 28-day fitted line at the last weigh-in
  final DateTime anchor; // date of the last weigh-in used
  final bool knownSex; // profile gender is Male or Female, the only values in the training data
  const ForecastFeatures(this.values, this.currentKg, this.anchor, {this.knownSex = true});

  List<double> vector(List<String> order, int horizon) => [
    for (final f in order)
      f == 'horizon_days'
          ? horizon.toDouble()
          : f == 'trend_change_kg'
          ? values['slope28_kg_week']! / 7 * horizon
          : values[f]!,
  ];
}

DateTime _day(DateTime d) => DateTime.utc(d.year, d.month, d.day);

/// Least squares through (day, kg); returns slope per day, fitted value at the last point and the residual SD.
({double slope, double lastFit, double residSd})? _fit(List<int> days, List<double> kg) {
  final n = days.length;
  if (n < 3) return null;
  final mx = days.reduce((a, b) => a + b) / n;
  final my = kg.reduce((a, b) => a + b) / n;
  var sxx = 0.0, sxy = 0.0;
  for (var i = 0; i < n; i++) {
    sxx += (days[i] - mx) * (days[i] - mx);
    sxy += (days[i] - mx) * (kg[i] - my);
  }
  if (sxx == 0) return null;
  final slope = sxy / sxx;
  final intercept = my - slope * mx;
  var sse = 0.0;
  for (var i = 0; i < n; i++) {
    final r = kg[i] - (intercept + slope * days[i]);
    sse += r * r;
  }
  return (slope: slope, lastFit: intercept + slope * days.last, residSd: sqrt(sse / (n - 2)));
}

/// Why no outlook can be made, or null when it can.
String? notEnoughData(List<WeightPoint> recent) {
  if (recent.length < BodyForecastRules.minWeighIns) {
    return 'Log your weight at least ${BodyForecastRules.minWeighIns} times over ${BodyForecastRules.minSpanDays} or more days to see a 30-day outlook '
        '(so far ${recent.length} in the last ${BodyForecastRules.windowDays} days).';
  }
  if (_day(recent.last.date).difference(_day(recent.first.date)).inDays < BodyForecastRules.minSpanDays) {
    return 'Your weigh-ins in the last ${BodyForecastRules.windowDays} days cover less than two weeks. Keep logging, so real change can be told apart from daily ups and downs.';
  }
  return null;
}

/// Features at [asOf], from the weigh-ins on or before it (one per day, as stored under users/{uid}/weights).
/// Returns null with [reason] set when there is not enough data. Missing profile values are reported, never guessed.
({ForecastFeatures? features, String? reason}) buildFeatures({required HealthProfile profile, required List<WeightPoint> weights, required DateTime asOf}) {
  final t = _day(asOf);
  final from = t.subtract(const Duration(days: BodyForecastRules.windowDays - 1));
  final byDay = <DateTime, double>{};
  for (final p in weights) {
    final d = _day(p.date);
    if (!d.isBefore(from) && !d.isAfter(t) && p.kg > 0) byDay[d] = p.kg;
  }
  final dates = byDay.keys.toList()..sort();
  final recent = [for (final d in dates) WeightPoint(d, byDay[d]!)];
  final why = notEnoughData(recent);
  if (why != null) return (features: null, reason: why);

  final age = profile.age, height = profile.heightCm;
  if (age == null || age <= 0 || height <= 0) return (features: null, reason: 'Your health profile needs a date of birth and a height for the outlook.');

  final origin = dates.first;
  final days = [for (final d in dates) d.difference(origin).inDays];
  final kg = [for (final d in dates) byDay[d]!];
  final f28 = _fit(days, kg);
  if (f28 == null) return (features: null, reason: 'Not enough variation in the weigh-in dates yet.');
  final last = days.last;
  final i14 = [
    for (var i = 0; i < days.length; i++)
      if (days[i] >= last - 13) i,
  ];
  final f14 = i14.length >= 3 ? _fit([for (final i in i14) days[i]], [for (final i in i14) kg[i]]) : null;
  final hm = height / 100;
  return (
    features: ForecastFeatures(
      {
        'age': age.toDouble(),
        'male': profile.gender.toLowerCase() == 'male' ? 1 : 0,
        'height_cm': height,
        'bmi': f28.lastFit / (hm * hm),
        'n_weigh_ins': days.length.toDouble(),
        'span_days': (days.last - days.first).toDouble(),
        'slope28_kg_week': f28.slope * 7,
        'slope14_kg_week': (f14?.slope ?? f28.slope) * 7,
        'resid_sd_kg': f28.residSd,
        'last_minus_fit_kg': kg.last - f28.lastFit,
      },
      f28.lastFit,
      dates.last,
      knownSex: const ['male', 'female'].contains(profile.gender.toLowerCase()),
    ),
    reason: null,
  );
}

class BodyForecast extends OutlookCurve {
  final ForecastSource source;
  final ForecastFeatures features;
  @override
  final List<ForecastPoint> points; // day 0..30
  final List<String> outsideTrainingData; // feature names outside what the model was trained/checked on
  const BodyForecast(this.source, this.features, this.points, this.outsideTrainingData);

  double get currentKg => features.currentKg;
  @override
  DateTime get anchor => features.anchor;
}

const _featureLabels = {'age': 'age', 'height_cm': 'height', 'bmi': 'BMI', 'slope28_kg_week': 'recent rate of change', 'resid_sd_kg': 'day-to-day variation'};

/// The 30-day outlook from [features]. Uses the Gradient Boosting model only when it passed its check.
BodyForecast makeForecast(BodyForecastModel model, ForecastFeatures features) {
  final useModel = model.gatePassed;
  final points = <ForecastPoint>[];
  for (var h = 0; h <= BodyForecastRules.horizonDays; h++) {
    final date = features.anchor.add(Duration(days: h));
    if (h == 0) {
      points.add(ForecastPoint(0, date, features.currentKg, features.currentKg, features.currentKg));
      continue;
    }
    final centre = useModel ? features.currentKg + model.gbr.predict(features.vector(model.gbr.features, h)) : features.currentKg;
    final half = (useModel ? model.modelBandKg[h] : model.observedRangeKg[h]) ?? 0;
    points.add(ForecastPoint(h, date, centre, centre - half, centre + half));
  }
  final outside = <String>[
    if (!features.knownSex) 'sex (the training data had only men and women)',
    for (final e in _featureLabels.entries)
      if (model.featureRanges[e.key] case final r? when r.length == 2)
        if (features.values[e.key]! < r[0] || features.values[e.key]! > r[1]) e.value,
  ];
  return BodyForecast(useModel ? ForecastSource.gradientBoosting : ForecastSource.observedRange, features, points, outside);
}

/// "Previous outlook vs actual": the outlook as it would have been made from the user's weigh-ins up to an earlier day
/// (recomputed from stored weigh-ins, nothing extra is saved), compared with the weigh-ins logged after it.
class ForecastReplay {
  final OutlookCurve forecast;
  final List<WeightPoint> actual; // weigh-ins after the anchor, within 30 days
  const ForecastReplay(this.forecast, this.actual);

  int get insideRange => actual.where((a) {
    final d = _day(a.date).difference(_day(forecast.anchor)).inDays;
    final p = forecast.points[d];
    return a.kg >= p.lowKg - 1e-9 && a.kg <= p.highKg + 1e-9;
  }).length;

  double get meanAbsErrorKg {
    if (actual.isEmpty) return 0;
    var s = 0.0;
    for (final a in actual) {
      s += (a.kg - forecast.points[_day(a.date).difference(_day(forecast.anchor)).inDays].centreKg).abs();
    }
    return s / actual.length;
  }
}

ForecastReplay? replayEarlierForecast({
  required BodyForecastModel model,
  required HealthProfile profile,
  required List<WeightPoint> weights,
  required DateTime today,
  List<int> daysBack = const [30, 21, 14, 7],
}) {
  final t = _day(today);
  for (final back in daysBack) {
    final asOf = t.subtract(Duration(days: back));
    final r = buildFeatures(profile: profile, weights: weights, asOf: asOf);
    if (r.features == null) continue;
    final f = makeForecast(model, r.features!);
    final anchor = _day(f.anchor);
    final actual = [
      for (final p in weights)
        if (_day(p.date).isAfter(anchor) && !_day(p.date).isAfter(t) && _day(p.date).difference(anchor).inDays <= BodyForecastRules.horizonDays) p,
    ]..sort((a, b) => a.date.compareTo(b.date));
    if (actual.isEmpty) continue;
    return ForecastReplay(f, actual);
  }
  return null;
}

/// Goal-aware wording. It never prescribes calories or exercise and never estimates a date for a target beyond what the
/// 30-day range supports.
String goalMessage({required String goal, required BodyForecast f, double? targetKg}) {
  final end = f.at(BodyForecastRules.horizonDays);
  final range = '${end.lowKg.toStringAsFixed(1)}–${end.highKg.toStringAsFixed(1)} kg';
  final toTarget = targetKg == null ? null : targetKg - f.currentKg;
  String targetLine() {
    if (targetKg == null || toTarget == null) return '';
    if (toTarget.abs() < 0.5) return ' You are already within half a kilo of your target of ${targetKg.toStringAsFixed(1)} kg.';
    final inRange = targetKg >= end.lowKg && targetKg <= end.highKg;
    return inRange
        ? ' Your target of ${targetKg.toStringAsFixed(1)} kg is inside this 30-day range, but the range is not a promise that you will reach it.'
        : ' Your target of ${targetKg.toStringAsFixed(1)} kg is ${toTarget.abs().toStringAsFixed(1)} kg ${toTarget < 0 ? 'below' : 'above'} your trend weight, '
              'outside the 30-day range. The data cannot say when you would reach it, so no date is given.';
  }

  switch (goal) {
    case 'Lose Weight':
      return 'In 30 days your weight would most likely be in the range $range.${targetLine()} Steady, gradual change is what lasts; follow your plan rather than cutting harder.';
    case 'Gain Muscle':
      return 'In 30 days your weight would most likely be in the range $range.${targetLine()} Scale weight cannot tell muscle from fat or water, so strength and how you feel matter more for this goal.';
    default:
      return 'In 30 days your weight would most likely be in the range $range.${targetLine()} For your goal of staying fit, a weight that stays inside this range is normal day-to-day variation.';
  }
}
