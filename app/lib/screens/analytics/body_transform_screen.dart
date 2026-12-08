import 'package:flutter/material.dart';
import '../../models/health_profile.dart';
import '../../models/plan.dart';
import '../../services/activity_service.dart';
import '../../services/api_client.dart';
import '../../services/body_forecast_service.dart' show ForecastPoint, ForecastReplay;
import '../../services/calorie_optimizer.dart';
import '../../services/energy_forecast_service.dart';
import '../../services/food_log_service.dart';
import '../../services/user_session.dart';
import '../../services/weight_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/forecast_chart.dart';
import '../../widgets/glass.dart';
import '../nutrition/calorie_target_screen.dart';
import 'transform_forecast_screens.dart';

/// Everything the screen needs, read through the existing services: the Module 2 profile (UserSession), the user's own
/// weigh-ins, food log and completed workouts (users/{uid}/..., which the database rules let only that user read) and the
/// current plan's calorie target and workouts. Nothing is written.
class BodyTransformData {
  final HealthProfile profile;
  final List<WeightPoint> weights;
  final Map<DateTime, double> intake; // kcal eaten per day
  final Map<DateTime, int> workoutKcal; // kcal burned in completed workouts per day
  final int? planTargetKcal;
  final double? plannedExerciseKcalPerDay;
  final Set<int> plannedWeekdays; // plan days with a workout, 0 = Monday
  final DateTime today;
  const BodyTransformData({
    required this.profile,
    required this.weights,
    required this.today,
    this.intake = const {},
    this.workoutKcal = const {},
    this.planTargetKcal,
    this.plannedExerciseKcalPerDay,
    this.plannedWeekdays = const {},
  });

  double? get targetKg => profile.targetWeightValue > 0 ? profile.targetWeightKg : null;

  /// Planned workout calories per day: the week's workouts at the user's weight, spread over 7 days.
  static double plannedKcalPerDay(PersonalizedPlan plan, double weightKg) => plan.week.fold<int>(0, (s, d) => s + (d?.kcal(weightKg) ?? 0)) / 7;

  static Set<int> workoutWeekdays(PersonalizedPlan plan) => {
    for (var i = 0; i < plan.week.length; i++)
      if (plan.week[i] != null) i,
  };
}

/// One day of the current week (Monday first) for the workout strip.
class WeekDayStatus {
  final DateTime date;
  final bool planned, done, future, today;
  const WeekDayStatus(this.date, {required this.planned, required this.done, required this.future, required this.today});
}

/// What the screen shows, computed without Flutter so it can be tested.
class BodyTransformView {
  final BodyTransformData data;
  final EnergyInputs? inputs;
  final String? notReadyReason;
  final EnergyForecast? forecast; // with the workouts actually completed
  final EnergyForecast? allWorkouts; // "what if" every planned workout were done
  final EnergyForecast? withoutWorkouts; // as if no workout had been done: the gap is what the workouts are worth
  final ForecastReplay? replay;

  BodyTransformView._(this.data, this.inputs, this.notReadyReason, this.forecast, this.allWorkouts, this.withoutWorkouts, this.replay);

  factory BodyTransformView.of(BodyTransformData d) {
    final r = energyInputs(
      profile: d.profile,
      weights: d.weights,
      intake: d.intake,
      workoutKcal: d.workoutKcal,
      asOf: d.today,
      planTargetKcal: d.planTargetKcal,
      plannedExerciseKcalPerDay: d.plannedExerciseKcalPerDay,
    );
    final x = r.inputs;
    final f = x == null ? null : energyForecast(x, targetKg: d.targetKg, goal: d.profile.primaryGoal);
    final all = x == null || x.plannedExerciseKcalPerDay == null ? null : energyForecast(x, targetKg: d.targetKg, allPlannedWorkouts: true);
    final none = x == null || x.workoutsDone == 0 ? null : energyForecast(x, withoutWorkouts: true);
    var why = r.reason;
    if (x != null && f == null) {
      why = 'Log your meals on at least ${EnergyRules.minIntakeDays} days (so far ${x.intakeDays}), or get a diet plan, so the prediction knows what you eat.';
    }
    return BodyTransformView._(
      d,
      x,
      why,
      f,
      all,
      none,
      x == null
          ? null
          : replayEnergyForecast(
              profile: d.profile,
              weights: d.weights,
              intake: d.intake,
              workoutKcal: d.workoutKcal,
              today: d.today,
              planTargetKcal: d.planTargetKcal,
              plannedExerciseKcalPerDay: d.plannedExerciseKcalPerDay,
            ),
    );
  }

  /// Weight in 30 days if every planned workout were done, when that differs noticeably from the prediction.
  double? get allWorkoutsIn30Kg {
    final a = allWorkouts, f = forecast;
    if (a == null || f == null) return null;
    final kg = a.at(EnergyRules.horizonDays).centreKg;
    return (kg - f.at(EnergyRules.horizonDays).centreKg).abs() >= 0.1 ? kg : null;
  }

  /// How much lower (negative) or higher the 30-day weight is thanks to the workouts done; null without workouts.
  double? get workoutEffectKg {
    final f = forecast, n = withoutWorkouts;
    if (f == null || n == null) return null;
    return f.at(EnergyRules.horizonDays).centreKg - n.at(EnergyRules.horizonDays).centreKg;
  }

  /// The current week, Monday to Sunday: which days have a planned workout and which were marked done.
  List<WeekDayStatus> get week {
    final t = DateTime(data.today.year, data.today.month, data.today.day);
    final monday = t.subtract(Duration(days: t.weekday - 1));
    final done = {for (final d in data.workoutKcal.keys) DateTime(d.year, d.month, d.day)};
    return [
      for (var i = 0; i < 7; i++)
        () {
          final d = monday.add(Duration(days: i));
          return WeekDayStatus(d, planned: data.plannedWeekdays.contains(i), done: done.contains(d), future: d.isAfter(t), today: d == t);
        }(),
    ];
  }

  /// Planned workouts this week not marked done (past and coming days), for the chart.
  List<DateTime> get plannedNotDone => [
    for (final w in week)
      if (w.planned && !w.done) w.date,
  ];

  /// First weigh-in in the loaded history: the "from" point of the progress bar.
  WeightPoint? get firstWeighIn {
    if (data.weights.isEmpty) return null;
    return ([...data.weights]..sort((a, b) => a.date.compareTo(b.date))).first;
  }

  /// Share of the way from the first weigh-in to the target, 0..1 (null without a target or a first weigh-in).
  double? get progressToTarget {
    final t = data.targetKg, first = firstWeighIn, x = inputs;
    if (t == null || first == null || x == null || (first.kg - t).abs() < 0.5) return null;
    return ((first.kg - x.startKg) / (first.kg - t)).clamp(0.0, 1.0).toDouble();
  }
}

class BodyTransformScreen extends StatefulWidget {
  final Future<BodyTransformData> Function()? loader;
  const BodyTransformScreen({super.key, this.loader});

  /// History needed: the 28-day window for today plus up to 30 days back for the accuracy check.
  static const historyDays = EnergyRules.windowDays + 31;

  static Future<BodyTransformData> defaultLoader() async {
    final HealthProfile? p = UserSession.instance.profile;
    if (p == null) throw const ApiException('Complete your health profile first.');
    final today = DateTime.now();
    final from = FoodLogService.dateKey(today.subtract(const Duration(days: historyDays))), to = FoodLogService.dateKey(today);
    final results = await Future.wait([
      WeightService.instance.range(from, to),
      FoodLogService.instance.kcalByDate(from, to),
      ActivityService.instance.range(from, to),
    ]);
    final kcal = results[1] as Map<String, double>;
    final activity = results[2] as Map<String, ActivityEntry>;
    final plan = UserSession.instance.plan;
    return BodyTransformData(
      profile: p,
      weights: results[0] as List<WeightPoint>,
      intake: {
        for (final e in kcal.entries)
          if (DateTime.tryParse(e.key) case final d?) d: e.value,
      },
      workoutKcal: {
        for (final e in activity.entries)
          if (DateTime.tryParse(e.key) case final d?) d: e.value.kcal,
      },
      planTargetKcal: plan?.nutrition.targetKcal,
      plannedExerciseKcalPerDay: plan == null ? null : BodyTransformData.plannedKcalPerDay(plan, p.weightKg),
      plannedWeekdays: plan == null ? const {} : BodyTransformData.workoutWeekdays(plan),
      today: today,
    );
  }

  @override
  State<BodyTransformScreen> createState() => _BodyTransformScreenState();
}

class _BodyTransformScreenState extends State<BodyTransformScreen> {
  BodyTransformView? _view;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    ActivityService.instance.changes.addListener(_load); // a workout marked done elsewhere updates the prediction
    _load();
  }

  @override
  void dispose() {
    ActivityService.instance.changes.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final d = await (widget.loader ?? BodyTransformScreen.defaultLoader)();
      final v = BodyTransformView.of(d);
      if (mounted) setState(() => _view = v);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not load your logs.');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  static const _h = TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: AppTheme.textPrimary);
  static const _body = TextStyle(color: AppTheme.textSecondary, fontSize: 13, height: 1.4);
  static const _small = TextStyle(fontSize: 11, color: AppTheme.textSecondary, height: 1.4);
  static const _strong = TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.textPrimary);

  Widget _stat(String value, String label) => Expanded(
    child: GlassCard(
      margin: const EdgeInsets.symmetric(horizontal: 4),
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 8),
      child: Column(
        children: [
          FittedBox(
            child: Text(
              value,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: AppTheme.primary, letterSpacing: -0.4),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary),
          ),
        ],
      ),
    ),
  );

  Widget _card(List<Widget> children, {Key? key}) => GlassCard(
    key: key,
    margin: const EdgeInsets.only(bottom: 14),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
  );

  Widget _expandable(String title, List<Widget> children, {Key? key}) => GlassCard(
    margin: const EdgeInsets.only(bottom: 14),
    padding: EdgeInsets.zero,
    child: Material(
      type: MaterialType.transparency,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: key,
          title: Text(title, style: _h),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    ),
  );

  Widget _chip(IconData icon, String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(color: AppTheme.primaryLight, borderRadius: BorderRadius.circular(20)),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: AppTheme.primary),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            text,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.primary),
          ),
        ),
      ],
    ),
  );

  Widget _bar(double value, {Color color = AppTheme.primary}) => ClipRRect(
    borderRadius: BorderRadius.circular(6),
    child: LinearProgressIndicator(value: value, minHeight: 8, backgroundColor: AppTheme.primaryLight, color: color),
  );

  static String _kg(double v) => '${v.toStringAsFixed(1)} kg';
  static String _kcal(double v) => '${v.round()} kcal';

  @override
  Widget build(BuildContext context) {
    final v = _view;
    return Scaffold(
      appBar: AppBar(title: const Text('Body transformation')),
      body: _loading && v == null
          ? const Center(child: CircularProgressIndicator())
          : _error != null && v == null
          ? MessageState(message: _error!, onRetry: _load)
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 40),
                children: [
                  if (v!.forecast == null) _notReady(v) else ..._ready(v, v.forecast!),
                  _logButton(),
                  if (v.data.profile.ageForCalc >= EnergyRules.minAgeYears) _whatIfButton(v),
                  const SizedBox(height: 14),
                  const Text(
                    'An estimate from your own logs (about 7,700 kcal per kg), not a guarantee or medical advice. Daily weight also moves 1–2 kg with water and food.',
                    key: Key('forecast-disclaimer'),
                    style: _small,
                  ),
                ],
              ),
            ),
    );
  }

  Widget _notReady(BodyTransformView v) {
    final x = v.inputs;
    return _card([
      const Text('Your 30-day prediction', style: _h),
      const SizedBox(height: 6),
      Text(v.notReadyReason ?? '', style: _body),
      if (x != null) ...[
        const SizedBox(height: 12),
        Text('Days with meals logged: ${x.intakeDays} of ${EnergyRules.minIntakeDays}', style: _strong),
        const SizedBox(height: 6),
        _bar((x.intakeDays / EnergyRules.minIntakeDays).clamp(0.0, 1.0)),
      ],
    ]);
  }

  List<Widget> _ready(BodyTransformView v, EnergyForecast f) {
    final d = v.data;
    final x = f.inputs;
    final end = f.at(EnergyRules.horizonDays);
    final cutoff = DateTime(d.today.year, d.today.month, d.today.day).subtract(const Duration(days: EnergyRules.windowDays - 1));
    final history = [
      for (final w in d.weights)
        if (!w.date.isBefore(cutoff) && !w.date.isAfter(d.today)) w,
    ]..sort((a, b) => a.date.compareTo(b.date));
    final g = f.goal;
    final change = end.centreKg - x.startKg;
    final allIn30 = v.allWorkoutsIn30Kg;
    return [
      Row(
        children: [
          _stat(_kg(x.startKg), 'Now'),
          _stat(_kg(end.centreKg), 'In 30 days'),
          _stat(g?.days == null ? '—' : _date(x.asOf.add(Duration(days: g!.days!))), 'Target date'),
        ],
      ),
      const SizedBox(height: 14),
      if (d.plannedWeekdays.isNotEmpty || x.workoutsDone > 0) _weekStrip(v),
      _card([
        const Text('Your 30-day prediction', style: _h),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _chip(Icons.restaurant_rounded, f.mealSource == MealSource.logged ? 'Meals logged: ${_kcal(f.eatKcal)}/day' : 'Diet plan: ${_kcal(f.eatKcal)}/day'),
          ],
        ),
        const SizedBox(height: 14),
        ForecastChart(
          history: history,
          forecast: f,
          targetKg: d.targetKg,
          comparison: v.withoutWorkouts,
          workouts: {
            for (final e in d.workoutKcal.entries)
              if (!e.key.isBefore(cutoff) && !e.key.isAfter(d.today)) e.key: e.value,
          },
          plannedDays: v.plannedNotDone,
        ),
        const SizedBox(height: 10),
        _effectBanner(v),
        const SizedBox(height: 10),
        Text(
          change.abs() < 0.2
              ? 'Your weight would stay about the same.'
              : 'About ${change.abs().toStringAsFixed(1)} kg ${change < 0 ? 'lost' : 'gained'} in 30 days.',
          key: const Key('change-line'),
          style: _strong,
        ),
        if (g != null) ...[const SizedBox(height: 6), Text(g.message, key: const Key('goal-message'), style: _body)],
        if (allIn30 != null) ...[
          const SizedBox(height: 6),
          Text('If you complete all planned workouts: ${_kg(allIn30)} in 30 days.', key: const Key('all-workouts-line'), style: _body),
        ],
        for (final w in f.warnings) ...[
          const SizedBox(height: 8),
          Text(
            w,
            style: const TextStyle(fontSize: 12, color: AppTheme.warning, fontWeight: FontWeight.w700, height: 1.4),
          ),
        ],
      ]),
      _card([
        const Text('Milestones', style: _h),
        const SizedBox(height: 4),
        for (final p in f.milestones) _milestone(p),
        if (v.progressToTarget != null) ...[
          const SizedBox(height: 10),
          Text('${(v.progressToTarget! * 100).round()}% of the way to ${_kg(d.targetKg!)}', style: _strong),
          const SizedBox(height: 6),
          _bar(v.progressToTarget!, color: AppTheme.success),
        ],
      ]),
      _expandable('How it\'s calculated', key: const Key('calculation'), [
        _row(f.mealSource == MealSource.logged ? 'Eaten (food log)' : 'Eaten (diet plan)', '${_kcal(f.eatKcal)}/day'),
        _row('Body and daily life', '${_kcal(f.useKcal - x.exerciseKcalPerDay)}/day'),
        _row('Workouts completed', '+${_kcal(x.exerciseKcalPerDay)}/day'),
        _row('Balance', '${f.balanceKcal >= 0 ? '+' : '−'}${_kcal(f.balanceKcal.abs())}/day'),
        const SizedBox(height: 6),
        Text(
          x.checkedAgainstWeighIns
              ? 'Adjusted to match your weigh-ins.'
              : 'Not yet adjusted to your weigh-ins (needs 4 weigh-ins over 2 weeks and 10 days of meals logged).',
          key: const Key('calibration-note'),
          style: _small,
        ),
        if (f.mealSource == MealSource.plan) const Text('Log your meals to use what you really eat.', style: _small),
      ]),
      if (v.replay != null) _accuracy(v, v.replay!),
    ];
  }

  /// This week's workouts, Monday to Sunday: done (green tick), planned (ring), missed (amber), rest (dash).
  Widget _weekStrip(BodyTransformView v) {
    final week = v.week;
    final planned = week.where((w) => w.planned).length;
    final done = week.where((w) => w.done).length;
    const letters = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];
    return _card(key: const Key('week-strip'), [
      Row(
        children: [
          const Expanded(child: Text("This week's workouts", style: _h)),
          Text(planned == 0 ? '$done done' : '$done of $planned done', key: const Key('week-count'), style: _strong),
        ],
      ),
      const SizedBox(height: 12),
      Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          for (var i = 0; i < 7; i++)
            Column(
              children: [
                Text(
                  letters[i],
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: week[i].today ? FontWeight.w900 : FontWeight.w600,
                    color: week[i].today ? AppTheme.primary : AppTheme.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                _dayBadge(week[i]),
              ],
            ),
        ],
      ),
      if (planned > 0) ...[const SizedBox(height: 12), _bar((done / planned).clamp(0.0, 1.0), color: AppTheme.success)],
    ]);
  }

  Widget _dayBadge(WeekDayStatus w) {
    final missed = w.planned && !w.done && !w.future && !w.today;
    final Color fill = w.done ? AppTheme.success : Colors.white.withValues(alpha: 0.6);
    final Color border = w.done ? AppTheme.success : (missed ? AppTheme.warning : (w.planned ? AppTheme.primary : AppTheme.border));
    final IconData? icon = w.done ? Icons.check_rounded : (w.planned ? Icons.fitness_center_rounded : null);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 350),
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: border, width: w.today ? 2.4 : 1.4),
        boxShadow: w.done ? [BoxShadow(color: AppTheme.success.withValues(alpha: 0.35), blurRadius: 8, offset: const Offset(0, 3))] : null,
      ),
      child: icon == null
          ? const Center(
              child: Text(
                '–',
                style: TextStyle(color: AppTheme.textSecondary, fontWeight: FontWeight.w700),
              ),
            )
          : Icon(icon, size: 17, color: w.done ? Colors.white : (missed ? AppTheme.warning : AppTheme.primary)),
    );
  }

  /// What the completed workouts change in the prediction (the shaded gap on the chart).
  Widget _effectBanner(BodyTransformView v) {
    final x = v.inputs!;
    final effect = v.workoutEffectKg;
    final has = effect != null && x.workoutsDone > 0;
    return Container(
      key: const Key('workout-effect'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(color: (has ? AppTheme.success : AppTheme.primary).withValues(alpha: 0.10), borderRadius: BorderRadius.circular(12)),
      child: Row(
        children: [
          Icon(has ? Icons.local_fire_department_rounded : Icons.touch_app_rounded, size: 20, color: has ? AppTheme.success : AppTheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              has
                  ? 'Your ${x.workoutsDone} workout${x.workoutsDone == 1 ? '' : 's'} (${_kcal(x.exerciseKcalPerDay * x.days)}) put you ${effect.abs().toStringAsFixed(1)} kg '
                        '${effect <= 0 ? 'lower' : 'higher'} in 30 days than without them (green area).'
                  : 'Mark a workout done in your plan and its effect will show on the chart.',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: has ? AppTheme.success : AppTheme.primary, height: 1.35),
            ),
          ),
        ],
      ),
    );
  }

  Widget _milestone(ForecastPoint p) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(
      children: [
        SizedBox(
          width: 60,
          child: Text(
            'Day ${p.day}',
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: AppTheme.primary),
          ),
        ),
        Expanded(child: Text(_kg(p.centreKg), style: _strong)),
        Text(_date(p.date), style: _small),
      ],
    ),
  );

  Widget _row(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      children: [
        Expanded(child: Text(label, style: _body)),
        Text(value, style: _strong),
      ],
    ),
  );

  Widget _accuracy(BodyTransformView v, ForecastReplay r) => _expandable('How accurate it has been', key: const Key('accuracy'), [
    Text('Predicted on ${_date(r.forecast.anchor)}: ${r.insideRange} of ${r.actual.length} weigh-ins since were inside the predicted range.', style: _body),
    const SizedBox(height: 12),
    ForecastChart(
      key: const Key('replay-chart'),
      history: [
        for (final w in v.data.weights)
          if (_ago(r.forecast.anchor, w.date) case final a when a >= 0 && a < EnergyRules.windowDays) w,
      ],
      forecast: r.forecast,
      actual: r.actual,
    ),
  ]);

  Widget _logButton() => GlowButton(
    label: 'Log today\'s weight',
    icon: Icons.monitor_weight_rounded,
    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CalorieTargetScreen())).then((_) => _load()),
  );

  /// Opens the what-if planner (choose a calorie change and workouts a week), starting from the latest weigh-in.
  Widget _whatIfButton(BodyTransformView v) {
    final latest = v.data.weights.isEmpty ? null : ([...v.data.weights]..sort((a, b) => a.date.compareTo(b.date))).last.kg;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Center(
        child: TextButton.icon(
          key: const Key('what-if'),
          icon: const Icon(Icons.tune_rounded, size: 18),
          label: const Text('Try a what-if plan'),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => TransformInputScreen(seed: ForecastSeed.fromProfile(v.data.profile, latestKg: latest))),
          ),
        ),
      ),
    );
  }

  /// Whole days from [d] back to [anchor], by calendar date (time zone safe).
  static int _ago(DateTime anchor, DateTime d) => DateTime.utc(anchor.year, anchor.month, anchor.day).difference(DateTime.utc(d.year, d.month, d.day)).inDays;

  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  static String _date(DateTime d) => '${d.day} ${_months[d.month - 1]}';
}
