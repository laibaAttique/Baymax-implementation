"""Module 11: 30-day body-weight forecast with Gradient Boosting Regression.

Dataset: PMData (Thambawita et al., MMSys 2020), 16 people logging their weight for about 5 months, CC BY-NC 4.0.
Download it with `python download_pmdata.py` (into data/pmdata, git-ignored). No records are invented: every
training row comes from a real weigh-in history.

What is predicted: the change in body weight 1..30 days ahead, relative to the person's current trend weight.
Inputs are only things the app also has: age, sex, height (Module 2 profile) and the user's own weigh-ins
(users/{uid}/weights). PMData has no body-fat measurements and no fitness goals, so neither is modelled.

Evaluation: leave-one-person-out (every test person is unseen in training), against two baselines:
  * no change   -> predicts the current trend weight stays the same
  * trend line  -> the app's existing straight-line projection (weight_projection.dart)
The model ships only if it passes the gate in `gate()`; otherwise the app keeps the trend line.

Run: python -I train.py --data data/pmdata --out ../../assets/models
"""
import argparse
import json
import os
import re
import sys
from datetime import date

import numpy as np
import pandas as pd
from sklearn.ensemble import GradientBoostingRegressor
from sklearn.metrics import mean_absolute_error, mean_squared_error, r2_score
from sklearn.model_selection import GroupKFold

# Must match lib/services/weight_projection.dart.
WINDOW_DAYS = 28
MIN_WEIGH_INS = 4
MIN_SPAN_DAYS = 14
HORIZONS = list(range(1, 31))
MILESTONES = [7, 14, 21, 30]
TARGET_TOLERANCE_DAYS = 1  # the future weight is the mean of weigh-ins within +-1 day of t+h
MAX_DAILY_JUMP_KG = 3.0  # a reading this far from its neighbours' median is treated as a typo
MIN_GAIN_OVER_NO_CHANGE = 0.05  # gate: at least 5 % lower MAE than "no change"
PARAMS = dict(n_estimators=200, learning_rate=0.03, max_depth=2, min_samples_leaf=40, subsample=0.8, random_state=42)

FEATURES = [
    'age', 'male', 'height_cm', 'bmi',
    'n_weigh_ins', 'span_days', 'slope28_kg_week', 'slope14_kg_week', 'resid_sd_kg', 'last_minus_fit_kg',
    'horizon_days', 'trend_change_kg',
]


# ---------------------------------------------------------------- data
def load_people(root):
    ov = pd.read_excel(os.path.join(root, 'participant-overview.xlsx'), header=1)
    people = {}
    for _, r in ov.iterrows():
        pid = str(r['Participant ID']).strip()
        gender = re.sub(r'[^a-z]', '', str(r['Gender']).lower())  # p06 has a stray byte after "male"
        people[pid] = {'age': float(r['Age']), 'height_cm': float(r['Height']), 'male': 1.0 if gender == 'male' else 0.0}
    return people


def load_weights(root, pid, audit):
    path = os.path.join(root, pid, 'reporting.csv')
    try:
        df = pd.read_csv(path)
    except Exception as e:  # p15's file is missing on the mirror
        audit['skipped'][pid] = f'reporting.csv unreadable ({type(e).__name__})'
        return None
    if 'weight' not in df.columns:
        audit['skipped'][pid] = 'no weight column'
        return None
    df = df[['date', 'weight']].copy()
    n_raw = len(df)
    df['weight'] = pd.to_numeric(df['weight'], errors='coerce')
    missing = int(df['weight'].isna().sum())
    df = df.dropna(subset=['weight'])
    df['date'] = pd.to_datetime(df['date'], format='%d/%m/%Y', errors='coerce')
    bad_dates = int(df['date'].isna().sum())
    df = df.dropna(subset=['date'])
    # Typos first, on the raw rows (a same-day 65/78 pair must not be averaged): a reading far from the median of
    # its 7-reading neighbourhood.
    df = df.sort_values('date', kind='stable').reset_index(drop=True)
    med = df['weight'].rolling(7, center=True, min_periods=3).median()
    out = (df['weight'] - med).abs() > MAX_DAILY_JUMP_KG
    outliers = df.loc[out, ['date', 'weight']].assign(date=lambda d: d['date'].dt.strftime('%Y-%m-%d')).to_dict('records')
    df = df[~out]
    # Same-day duplicates: the app stores one weight per day (users/{uid}/weights/{YYYY-MM-DD}); keep the median.
    dups = int(df['date'].duplicated().sum())
    df = df.groupby('date', as_index=False)['weight'].median().sort_values('date').reset_index(drop=True)
    audit['people'][pid] = {'rows': n_raw, 'missing_weight': missing, 'bad_dates': bad_dates, 'same_day_duplicates': dups,
                            'outliers_removed': outliers, 'weigh_ins': len(df),
                            'first': df['date'].min().strftime('%Y-%m-%d') if len(df) else None,
                            'last': df['date'].max().strftime('%Y-%m-%d') if len(df) else None,
                            'min_kg': float(df['weight'].min()) if len(df) else None,
                            'max_kg': float(df['weight'].max()) if len(df) else None,
                            'share_whole_kg': float((df['weight'] % 1 == 0).mean()) if len(df) else None}
    return df


# ---------------------------------------------------------------- features (mirrors body_forecast_service.dart)
def fit_line(days, kg):
    """Ordinary least squares, as fitWeights() in calorie_optimizer.dart. Returns (slope/day, fit at last point, resid sd)."""
    n = len(days)
    if n < 3:
        return None
    x = np.asarray(days, float)
    y = np.asarray(kg, float)
    mx, my = x.mean(), y.mean()
    sxx = ((x - mx) ** 2).sum()
    if sxx == 0:
        return None
    slope = ((x - mx) * (y - my)).sum() / sxx
    intercept = my - slope * mx
    resid = y - (intercept + slope * x)
    return slope, intercept + slope * x[-1], float(np.sqrt((resid ** 2).sum() / (n - 2))) if n > 2 else 0.0


def anchor_features(person, days, kg):
    """Features at the last weigh-in in `days` (days since some origin, ascending), or None if the app would not forecast."""
    t = days[-1]
    in28 = days >= t - (WINDOW_DAYS - 1)
    d28, w28 = days[in28], kg[in28]
    if len(d28) < MIN_WEIGH_INS or d28[-1] - d28[0] < MIN_SPAN_DAYS:
        return None
    f28 = fit_line(d28, w28)
    if f28 is None:
        return None
    slope28, current, sd = f28
    in14 = d28 >= t - 13
    f14 = fit_line(d28[in14], w28[in14]) if in14.sum() >= 3 else None
    slope14 = f14[0] if f14 is not None else slope28
    h_m = person['height_cm'] / 100
    return {
        'age': person['age'], 'male': person['male'], 'height_cm': person['height_cm'], 'bmi': current / (h_m * h_m),
        'n_weigh_ins': float(len(d28)), 'span_days': float(d28[-1] - d28[0]),
        'slope28_kg_week': slope28 * 7, 'slope14_kg_week': slope14 * 7, 'resid_sd_kg': sd,
        'last_minus_fit_kg': float(w28[-1] - current), 'current_kg': current,
    }


def build_samples(people, weights):
    rows = []
    for pid, df in weights.items():
        origin = df['date'].min()
        days = (df['date'] - origin).dt.days.to_numpy()
        kg = df['weight'].to_numpy(float)
        for i in range(len(days)):
            f = anchor_features(people[pid], days[: i + 1], kg[: i + 1])
            if f is None:
                continue
            t = days[i]
            for h in HORIZONS:
                near = np.abs(days - (t + h)) <= TARGET_TOLERANCE_DAYS
                near &= days > t  # only future readings: no leakage from the anchor day
                if not near.any():
                    continue
                rows.append({**f, 'pid': pid, 'anchor_day': int(t), 'horizon_days': float(h),
                             'trend_change_kg': f['slope28_kg_week'] / 7 * h,
                             'target_change_kg': float(kg[near].mean() - f['current_kg'])})
    return pd.DataFrame(rows)


# ---------------------------------------------------------------- evaluation
def metrics(y, p):
    return {'mae': float(mean_absolute_error(y, p)), 'rmse': float(np.sqrt(mean_squared_error(y, p))), 'r2': float(r2_score(y, p))}


def evaluate(samples):
    X, y, g = samples[FEATURES].to_numpy(), samples['target_change_kg'].to_numpy(), samples['pid'].to_numpy()
    pred = np.zeros_like(y)
    for tr, te in GroupKFold(n_splits=samples['pid'].nunique()).split(X, y, g):
        assert not set(g[tr]) & set(g[te])
        pred[te] = GradientBoostingRegressor(**PARAMS).fit(X[tr], y[tr]).predict(X[te])
    samples = samples.assign(pred_gb=pred, pred_none=0.0, pred_trend=samples['trend_change_kg'])
    report = {}
    for h in MILESTONES:
        s = samples[samples['horizon_days'] == h]
        per_person = s.groupby('pid').apply(
            lambda d: pd.Series({k: mean_absolute_error(d['target_change_kg'], d[f'pred_{k}']) for k in ('gb', 'none', 'trend')}),
            include_groups=False)
        report[str(h)] = {
            'samples': int(len(s)), 'people': int(s['pid'].nunique()),
            'gradient_boosting': metrics(s['target_change_kg'], s['pred_gb']),
            'no_change': metrics(s['target_change_kg'], s['pred_none']),
            'trend_line': metrics(s['target_change_kg'], s['pred_trend']),
            'people_where_gb_beats_no_change': int((per_person['gb'] < per_person['none']).sum()),
            'people_where_gb_beats_trend': int((per_person['gb'] < per_person['trend']).sum()),
            'per_person_mae': {pid: {k: round(float(v), 3) for k, v in r.items()} for pid, r in per_person.iterrows()},
            # Interval from the held-out errors: 80 % of unseen-person errors fell inside +-this many kg.
            'abs_error_p80_kg': float(np.quantile(np.abs(s['target_change_kg'] - s['pred_gb']), 0.8)),
        }
    abs_err = np.abs(samples['target_change_kg'] - samples['pred_gb'])
    band = samples.assign(abs_err=abs_err).groupby('horizon_days')['abs_err'].quantile(0.8)
    # Range of real change around the current trend weight ("no change"), used by the app when the model is not.
    none_band = samples.assign(abs_chg=samples['target_change_kg'].abs()).groupby('horizon_days')['abs_chg'].quantile(0.8)
    return report, {str(int(h)): float(v) for h, v in band.items()}, {str(int(h)): float(v) for h, v in none_band.items()}


def gate(report):
    """The model is used only if, at every milestone, on people it never saw:
      * its MAE is at least 5 % lower than "no change" and lower than the trend line, and
      * it beats both baselines for at least half of the people."""
    reasons = []
    for h, r in report.items():
        gb, none, trend = r['gradient_boosting']['mae'], r['no_change']['mae'], r['trend_line']['mae']
        if gb > none * (1 - MIN_GAIN_OVER_NO_CHANGE):
            reasons.append(f'day {h}: MAE {gb:.2f} kg is not at least {MIN_GAIN_OVER_NO_CHANGE:.0%} better than "no change" ({none:.2f} kg)')
        if gb >= trend:
            reasons.append(f'day {h}: MAE {gb:.2f} kg is not better than the trend line ({trend:.2f} kg)')
        for key, name in (('people_where_gb_beats_no_change', '"no change"'), ('people_where_gb_beats_trend', 'the trend line')):
            if r[key] * 2 < r['people']:
                reasons.append(f'day {h}: beats {name} for only {r[key]} of {r["people"]} people')
    return not reasons, reasons


def sensitivity(samples):
    """Other settings, for the report only (NOT used to pick the shipped model, which would bias the evaluation)."""
    variants = {
        'deeper (depth 3, 400 trees)': dict(PARAMS, max_depth=3, n_estimators=400),
        'weigh-ins only (no age/sex/height/BMI)': None,
    }
    X_cols = {k: FEATURES for k in variants}
    X_cols['weigh-ins only (no age/sex/height/BMI)'] = [f for f in FEATURES if f not in ('age', 'male', 'height_cm', 'bmi')]
    s30 = samples['horizon_days'] == 30
    out = {}
    for name, params in variants.items():
        cols = X_cols[name]
        X, y, g = samples[cols].to_numpy(), samples['target_change_kg'].to_numpy(), samples['pid'].to_numpy()
        pred = np.zeros_like(y)
        for tr, te in GroupKFold(n_splits=samples['pid'].nunique()).split(X, y, g):
            pred[te] = GradientBoostingRegressor(**(params or PARAMS)).fit(X[tr], y[tr]).predict(X[te])
        out[name] = {'day30_mae': float(mean_absolute_error(y[s30], pred[s30])), 'day30_r2': float(r2_score(y[s30], pred[s30]))}
    return out


def tree_to_dict(est):
    t = est.tree_
    return {'left': t.children_left.tolist(), 'right': t.children_right.tolist(), 'feature': t.feature.tolist(),
            'threshold': [round(float(v), 6) for v in t.threshold], 'value': [round(float(v), 6) for v in t.value[:, 0, 0]]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--data', default='data/pmdata')
    ap.add_argument('--out', default='../../assets/models')
    ap.add_argument('--report', default='evaluation.json')
    args = ap.parse_args()

    audit = {'people': {}, 'skipped': {}}
    people = load_people(args.data)
    weights = {}
    for pid in sorted(people):
        df = load_weights(args.data, pid, audit)
        if df is not None and len(df) >= MIN_WEIGH_INS:
            weights[pid] = df
        elif df is not None:
            audit['skipped'][pid] = f'only {len(df)} weigh-ins'
    print(f'people used: {len(weights)} ({", ".join(weights)}); skipped: {audit["skipped"]}')
    for pid, a in audit['people'].items():
        print(f'  {pid}: {a["weigh_ins"]:3d} weigh-ins {a["first"]}..{a["last"]}  {a["min_kg"]}-{a["max_kg"]} kg  '
              f'dups {a["same_day_duplicates"]}  outliers {a["outliers_removed"]}  whole-kg {a["share_whole_kg"]:.0%}')

    samples = build_samples(people, weights)
    assert samples[FEATURES].notna().all().all(), 'missing feature values'
    print(f'samples: {len(samples)} (anchors {samples.groupby(["pid", "anchor_day"]).ngroups}), '
          f'target change: mean {samples.target_change_kg.mean():+.2f} kg, sd {samples.target_change_kg.std():.2f} kg')

    report, band, none_band = evaluate(samples)
    for h, r in report.items():
        gb, nc, tl = r['gradient_boosting'], r['no_change'], r['trend_line']
        print(f'  day {h:>2}: n={r["samples"]:4d}  GB MAE {gb["mae"]:.2f} RMSE {gb["rmse"]:.2f} R2 {gb["r2"]:+.2f} | '
              f'no change MAE {nc["mae"]:.2f} R2 {nc["r2"]:+.2f} | trend MAE {tl["mae"]:.2f} R2 {tl["r2"]:+.2f} | '
              f'GB better than trend for {r["people_where_gb_beats_trend"]}/{r["people"]} people, 80% band +-{r["abs_error_p80_kg"]:.2f} kg')
    passed, reasons = gate(report)
    print('GATE:', 'PASSED' if passed else 'FAILED')
    for r in reasons:
        print('  -', r)
    sens = sensitivity(samples)
    print('sensitivity (report only):', {k: {m: round(v, 3) for m, v in d.items()} for k, d in sens.items()})
    print('80% range of real change around the current trend weight:', {h: round(none_band[h], 2) for h in map(str, MILESTONES)})

    final = GradientBoostingRegressor(**PARAMS).fit(samples[FEATURES].to_numpy(), samples['target_change_kg'].to_numpy())
    importances = dict(sorted(zip(FEATURES, map(float, final.feature_importances_)), key=lambda kv: -kv[1]))
    ranges = {f: [float(samples[f].min()), float(samples[f].max())] for f in FEATURES}
    evaluation = {
        'trained_on': date.today().isoformat(), 'dataset': 'PMData (Thambawita et al., 2020), CC BY-NC 4.0',
        'method': 'leave-one-person-out cross-validation', 'params': PARAMS, 'features': FEATURES,
        'samples': int(len(samples)), 'people': sorted(weights), 'audit': audit, 'milestones': report,
        'interval_p80_kg_by_horizon': band, 'no_change_range_p80_kg_by_horizon': none_band,
        'sensitivity_not_used_for_selection': sens, 'gate_passed': passed, 'gate_reasons': reasons,
        'feature_importance': importances, 'feature_ranges': ranges,
    }
    with open(args.report, 'w') as f:
        json.dump(evaluation, f, indent=1)
    print('feature importance:', {k: round(v, 3) for k, v in importances.items()})

    model = {
        'init': float(final.init_.constant_[0][0]), 'learning_rate': final.learning_rate,
        'trees': [tree_to_dict(e[0]) for e in final.estimators_], 'features': FEATURES,
        'target': 'weight change (kg) at horizon_days, relative to the current 28-day trend weight',
        'window_days': WINDOW_DAYS, 'min_weigh_ins': MIN_WEIGH_INS, 'min_span_days': MIN_SPAN_DAYS,
        'gate_passed': passed, 'gate_reasons': reasons,
        'interval_p80_kg_by_horizon': band, 'no_change_range_p80_kg_by_horizon': none_band,
        'feature_ranges': ranges, 'milestones': MILESTONES,
        'metrics': {h: {k: report[h][k] for k in ('samples', 'people', 'gradient_boosting', 'no_change', 'trend_line',
                                                    'people_where_gb_beats_no_change', 'people_where_gb_beats_trend')}
                    for h in report},
        'people': len(weights),
        'dataset': evaluation['dataset'], 'trained_on': evaluation['trained_on'],
    }
    os.makedirs(args.out, exist_ok=True)
    out = os.path.join(args.out, 'body_forecast_gbr.json')
    with open(out, 'w') as f:
        json.dump(model, f, separators=(',', ':'))
    print(f'wrote {out} ({os.path.getsize(out) // 1024} KB) and {args.report}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
