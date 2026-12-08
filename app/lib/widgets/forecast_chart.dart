import 'package:flutter/material.dart';

import '../services/body_forecast_service.dart';
import '../services/calorie_optimizer.dart' show WeightPoint;
import '../theme/app_theme.dart';

DateTime _day(DateTime d) => DateTime.utc(d.year, d.month, d.day);

/// Weigh-ins, completed workouts and a 30-day prediction with its likely range.
///
/// * [comparison] (optional) is drawn as a dashed line, e.g. the prediction without the user's workouts; the gap between it
///   and the prediction is shaded, so the effect of the workouts is visible.
/// * [workouts] are completed workouts (date -> kcal), marked along the bottom; [plannedDays] are planned workouts not done yet.
/// * Tap or drag to read a day. The prediction draws itself in when it changes (e.g. after a workout is marked done).
class ForecastChart extends StatefulWidget {
  final List<WeightPoint> history; // weigh-ins up to the anchor
  final OutlookCurve forecast;
  final List<WeightPoint> actual; // weigh-ins after the anchor (for "earlier prediction vs actual")
  final double? targetKg;
  final OutlookCurve? comparison;
  final String comparisonLabel;
  final Map<DateTime, int> workouts;
  final List<DateTime> plannedDays;
  const ForecastChart({
    super.key,
    required this.history,
    required this.forecast,
    this.actual = const [],
    this.targetKg,
    this.comparison,
    this.comparisonLabel = 'Without workouts',
    this.workouts = const {},
    this.plannedDays = const [],
  });

  @override
  State<ForecastChart> createState() => _ForecastChartState();
}

class _ForecastChartState extends State<ForecastChart> with SingleTickerProviderStateMixin {
  int? _sel; // selected day relative to the anchor (negative = before it)
  late final AnimationController _draw = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..forward();

  static const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  static String date(DateTime d) => '${d.day} ${_months[d.month - 1]}';

  @override
  void didUpdateWidget(covariant ForecastChart old) {
    super.didUpdateWidget(old);
    final changed = (old.forecast.at(30).centreKg - widget.forecast.at(30).centreKg).abs() > 1e-9 || old.workouts.length != widget.workouts.length;
    if (changed) _draw.forward(from: 0);
  }

  @override
  void dispose() {
    _draw.dispose();
    super.dispose();
  }

  void _select(Offset pos, _Layout l) {
    final d = l.dayAt(pos.dx);
    setState(() => _sel = d.clamp(-l.daysBefore, BodyForecastRules.horizonDays));
  }

  Map<DateTime, int> get _workoutsByDay => {for (final e in widget.workouts.entries) _day(e.key): e.value};

  String _readout() {
    final d = _sel;
    if (d == null) return 'Tap the chart to read a day.';
    final f = widget.forecast;
    final when = _day(f.anchor).add(Duration(days: d));
    final kcal = _workoutsByDay[when];
    final workout = kcal == null ? '' : ' · workout done ($kcal kcal)';
    if (d < 0) {
      final w = widget.history.where((p) => _day(p.date) == when).firstOrNull;
      final parts = [if (w != null) 'weighed ${w.kg.toStringAsFixed(1)} kg', if (kcal != null) 'workout done ($kcal kcal)'];
      return '${date(when)}: ${parts.isEmpty ? 'nothing logged' : parts.join(' · ')}';
    }
    final p = f.at(d);
    final actual = widget.actual.where((a) => _day(a.date) == _day(p.date)).firstOrNull;
    final cmp = widget.comparison;
    return '${date(p.date)} (day ${p.day}): ${p.centreKg.toStringAsFixed(1)} kg (${p.lowKg.toStringAsFixed(1)}–${p.highKg.toStringAsFixed(1)})'
        '${cmp != null && d > 0 ? ' · ${widget.comparisonLabel.toLowerCase()} ${cmp.at(d).centreKg.toStringAsFixed(1)} kg' : ''}'
        '${actual != null ? ' · you logged ${actual.kg.toStringAsFixed(1)} kg' : ''}$workout';
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.forecast;
    final markers = widget.workouts.isNotEmpty || widget.plannedDays.isNotEmpty;
    final height = markers ? 200.0 : 170.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: height,
          width: double.infinity,
          child: LayoutBuilder(
            builder: (context, c) {
              final size = Size(c.maxWidth, height);
              final l = _Layout(
                size,
                widget.history,
                f,
                widget.actual,
                widget.targetKg,
                widget.comparison,
                _workoutsByDay,
                widget.plannedDays.map(_day).toList(),
              );
              return Semantics(
                label:
                    'Weight prediction chart: ${widget.history.length} weigh-ins, ${widget.workouts.length} completed workouts, '
                    '${f.at(30).centreKg.toStringAsFixed(1)} kg predicted in 30 days',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => _select(d.localPosition, l),
                  onHorizontalDragUpdate: (d) => _select(d.localPosition, l),
                  child: AnimatedBuilder(
                    animation: _draw,
                    builder: (_, _) => CustomPaint(painter: _ForecastPainter(l, _sel, Curves.easeOutCubic.transform(_draw.value)), size: size),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 6),
        Text(
          _readout(),
          key: const Key('forecast-readout'),
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textPrimary),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 14,
          runSpacing: 4,
          children: [
            const _Key(color: AppTheme.textSecondary, label: 'Weigh-ins', shape: _KeyShape.dot),
            const _Key(color: AppTheme.primary, label: 'Prediction', shape: _KeyShape.line),
            if (widget.comparison != null) _Key(color: AppTheme.textSecondary, label: widget.comparisonLabel, shape: _KeyShape.dashed),
            if (widget.workouts.isNotEmpty) const _Key(color: AppTheme.success, label: 'Workout done', shape: _KeyShape.dot),
            if (widget.plannedDays.isNotEmpty) const _Key(color: AppTheme.textSecondary, label: 'Planned', shape: _KeyShape.ring),
            if (widget.actual.isNotEmpty) const _Key(color: AppTheme.macroFat, label: 'Logged after', shape: _KeyShape.dot),
            if (widget.targetKg != null) const _Key(color: AppTheme.success, label: 'Target', shape: _KeyShape.dashed),
          ],
        ),
      ],
    );
  }
}

enum _KeyShape { dot, ring, line, dashed }

class _Key extends StatelessWidget {
  final Color color;
  final String label;
  final _KeyShape shape;
  const _Key({required this.color, required this.label, required this.shape});
  @override
  Widget build(BuildContext context) {
    final Widget mark = switch (shape) {
      _KeyShape.dot => Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      _KeyShape.ring => Container(
        width: 9,
        height: 9,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 1.5),
        ),
      ),
      _KeyShape.line => Container(width: 14, height: 3, color: color),
      _KeyShape.dashed => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 5, height: 2, color: color),
          const SizedBox(width: 3),
          Container(width: 5, height: 2, color: color),
        ],
      ),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        mark,
        const SizedBox(width: 5),
        Text(label, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ],
    );
  }
}

class _Layout {
  final Size size;
  final List<WeightPoint> history, actual;
  final OutlookCurve f;
  final OutlookCurve? comparison;
  final double? target;
  final Map<DateTime, int> workouts;
  final List<DateTime> planned;
  late final DateTime anchor, start, end;
  late final double lo, hi;
  static const pad = 10.0;
  late final double padBottom;

  _Layout(this.size, this.history, this.f, this.actual, this.target, this.comparison, this.workouts, this.planned) {
    anchor = _day(f.anchor);
    end = anchor.add(const Duration(days: BodyForecastRules.horizonDays));
    final earliest = anchor.subtract(const Duration(days: 27));
    final candidates = [
      for (final p in history) _day(p.date),
      for (final d in workouts.keys) d,
      for (final d in planned) d,
    ].where((d) => !d.isBefore(earliest) && !d.isAfter(anchor)).toList()..sort();
    start = candidates.isEmpty ? anchor : candidates.first;
    padBottom = workouts.isEmpty && planned.isEmpty ? pad : 30;
    final ys = [
      for (final p in history) p.kg,
      for (final p in actual) p.kg,
      for (final p in f.points) ...[p.lowKg, p.highKg],
      if (comparison != null)
        for (final p in comparison!.points) p.centreKg,
      ?target,
    ];
    var a = ys.reduce((x, y) => x < y ? x : y), b = ys.reduce((x, y) => x > y ? x : y);
    if (b - a < 1) {
      a -= 0.5;
      b += 0.5;
    }
    lo = a;
    hi = b;
  }

  int get daysBefore => anchor.difference(start).inDays;
  double get spanDays => end.difference(start).inHours / 24.0;
  double x(DateTime d) => pad + (size.width - 2 * pad) * (_day(d).difference(start).inHours / 24.0) / (spanDays == 0 ? 1 : spanDays);
  double y(double kg) => size.height - padBottom - (size.height - pad - padBottom) * (kg - lo) / (hi - lo);
  double get markerY => size.height - 11;
  int dayAt(double px) {
    final days = (px - pad) / (size.width - 2 * pad) * spanDays;
    return (days - daysBefore).round();
  }
}

class _ForecastPainter extends CustomPainter {
  final _Layout l;
  final int? selected;
  final double progress; // 0..1: how much of the prediction is drawn
  _ForecastPainter(this.l, this.selected, this.progress);

  static final _dumbbell = String.fromCharCode(Icons.fitness_center_rounded.codePoint);

  @override
  void paint(Canvas canvas, Size size) {
    final f = l.f;
    final shown = (BodyForecastRules.horizonDays * progress).ceil().clamp(0, BodyForecastRules.horizonDays);
    final pts = f.points.take(shown + 1).toList();

    // Today divider.
    final ax = l.x(f.anchor);
    canvas.drawLine(
      Offset(ax, 4),
      Offset(ax, size.height - l.padBottom + 4),
      Paint()
        ..color = AppTheme.border
        ..strokeWidth = 1,
    );
    _text(canvas, 'Today', Offset(ax + 3, 2), 9, AppTheme.textSecondary);

    if (l.target != null) {
      final dash = Paint()
        ..color = AppTheme.success
        ..strokeWidth = 1.5;
      for (double x = _Layout.pad; x < size.width - _Layout.pad; x += 10) {
        canvas.drawLine(Offset(x, l.y(l.target!)), Offset(x + 5, l.y(l.target!)), dash);
      }
    }

    // Likely range.
    if (pts.length > 1) {
      final band = Path()..moveTo(l.x(pts.first.date), l.y(pts.first.highKg));
      for (final p in pts.skip(1)) {
        band.lineTo(l.x(p.date), l.y(p.highKg));
      }
      for (final p in pts.reversed) {
        band.lineTo(l.x(p.date), l.y(p.lowKg));
      }
      band.close();
      canvas.drawPath(band, Paint()..color = AppTheme.glow.withValues(alpha: 0.16));
    }

    // Effect of the workouts: shaded gap between the comparison and the prediction, and the comparison as a dashed line.
    final cmp = l.comparison;
    if (cmp != null && pts.length > 1) {
      final cpts = cmp.points.take(pts.length).toList();
      final gap = Path()..moveTo(l.x(pts.first.date), l.y(pts.first.centreKg));
      for (final p in pts.skip(1)) {
        gap.lineTo(l.x(p.date), l.y(p.centreKg));
      }
      for (final p in cpts.reversed) {
        gap.lineTo(l.x(p.date), l.y(p.centreKg));
      }
      gap.close();
      canvas.drawPath(gap, Paint()..color = AppTheme.success.withValues(alpha: 0.18));
      final dash = Paint()
        ..color = AppTheme.textSecondary
        ..strokeWidth = 1.6;
      for (var i = 0; i < cpts.length - 1; i += 2) {
        canvas.drawLine(Offset(l.x(cpts[i].date), l.y(cpts[i].centreKg)), Offset(l.x(cpts[i + 1].date), l.y(cpts[i + 1].centreKg)), dash);
      }
    }

    // Prediction line.
    if (pts.length > 1) {
      final path = Path()..moveTo(l.x(pts.first.date), l.y(pts.first.centreKg));
      for (final p in pts.skip(1)) {
        path.lineTo(l.x(p.date), l.y(p.centreKg));
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = AppTheme.glow.withValues(alpha: 0.3)
          ..strokeWidth = 7
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5),
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = AppTheme.primary
          ..strokeWidth = 2.6
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round,
      );
      final last = pts.last;
      canvas.drawCircle(Offset(l.x(last.date), l.y(last.centreKg)), 4, Paint()..color = AppTheme.primary);
    }

    final dot = Paint()..color = AppTheme.textSecondary;
    for (final p in l.history) {
      canvas.drawCircle(Offset(l.x(p.date), l.y(p.kg)), 3, dot);
    }
    final actualDot = Paint()..color = AppTheme.macroFat;
    for (final p in l.actual) {
      canvas.drawCircle(Offset(l.x(p.date), l.y(p.kg)), 3.5, actualDot);
    }

    // Workout markers along the bottom.
    if (l.workouts.isNotEmpty || l.planned.isNotEmpty) {
      canvas.drawLine(
        Offset(_Layout.pad, l.markerY),
        Offset(size.width - _Layout.pad, l.markerY),
        Paint()
          ..color = AppTheme.border.withValues(alpha: 0.6)
          ..strokeWidth = 1,
      );
      final ring = Paint()
        ..color = AppTheme.textSecondary
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4;
      for (final d in l.planned) {
        if (d.isBefore(l.start) || d.isAfter(l.end)) continue;
        canvas.drawCircle(Offset(l.x(d), l.markerY), 5.5, Paint()..color = Colors.white);
        canvas.drawCircle(Offset(l.x(d), l.markerY), 5.5, ring);
      }
      final done = Paint()..color = AppTheme.success;
      for (final d in l.workouts.keys) {
        if (d.isBefore(l.start) || d.isAfter(l.end)) continue;
        final c = Offset(l.x(d), l.markerY);
        canvas.drawLine(
          Offset(c.dx, l.y(l.hi)),
          Offset(c.dx, c.dy - 7),
          Paint()
            ..color = AppTheme.success.withValues(alpha: 0.12)
            ..strokeWidth = 1,
        );
        canvas.drawCircle(c, 7, done);
        _text(canvas, _dumbbell, c - const Offset(4.5, 5), 9, Colors.white, icon: true);
      }
    }

    if (selected != null) {
      final d = selected!;
      final when = l.anchor.add(Duration(days: d));
      final sx = l.x(when);
      canvas.drawLine(
        Offset(sx, 4),
        Offset(sx, size.height - 4),
        Paint()
          ..color = AppTheme.primary.withValues(alpha: 0.6)
          ..strokeWidth = 1.5,
      );
      if (d >= 0 && d < f.points.length) canvas.drawCircle(Offset(sx, l.y(f.at(d).centreKg)), 4.5, Paint()..color = AppTheme.primary);
    }
  }

  void _text(Canvas canvas, String s, Offset at, double size, Color color, {bool icon = false}) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontSize: size,
          color: color,
          fontWeight: FontWeight.w700,
          fontFamily: icon ? Icons.fitness_center_rounded.fontFamily : null,
          package: icon ? Icons.fitness_center_rounded.fontPackage : null,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, at);
  }

  @override
  bool shouldRepaint(covariant _ForecastPainter old) => old.selected != selected || old.progress != progress || old.l.f != l.f || old.l.size != l.size;
}
