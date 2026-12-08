"""Writes test/fixtures/body_forecast_reference.json: features and model outputs computed by train.py's own code for a few
hand-written weigh-in histories, so the Dart port (lib/services/body_forecast_service.dart) can be checked against it.

These histories are TEST INPUTS for checking arithmetic only; they are not training data and are not used by train.py.
Run after train.py: python -I make_test_fixture.py
"""
import json
import os
import sys
from datetime import date, timedelta

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np  # noqa: E402
from train import FEATURES, MILESTONES, anchor_features  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL = os.path.join(HERE, '..', '..', 'assets', 'models', 'body_forecast_gbr.json')
OUT = os.path.join(HERE, '..', '..', 'test', 'fixtures', 'body_forecast_reference.json')
TODAY = date(2026, 10, 14)


def predict(model, x):
    s = model['init']
    for t in model['trees']:
        n = 0
        while t['left'][n] != -1:
            n = t['left'][n] if x[t['feature'][n]] <= t['threshold'][n] else t['right'][n]
        s += model['learning_rate'] * t['value'][n]
    return s


def history(spec):
    """spec: list of (days_before_today, kg)."""
    return [((TODAY - timedelta(days=d)).isoformat(), kg) for d, kg in spec]


CASES = [
    {'name': 'steady, male', 'profile': {'dob': '1996-10-01', 'gender': 'Male', 'height_cm': 175.0},
     'weights': history([(27 - i, 70 + (0.4 if i % 3 == 0 else -0.2 if i % 3 == 1 else 0.0)) for i in range(0, 28, 2)])},
    {'name': 'losing, female', 'profile': {'dob': '1981-03-15', 'gender': 'Female', 'height_cm': 160.0},
     'weights': history([(26 - 2 * i, 82 - 0.12 * 2 * i + (0.3 if i % 2 else 0)) for i in range(14)])},
    {'name': 'gaining, sparse, last 14 days only', 'profile': {'dob': '2001-06-30', 'gender': 'Male', 'height_cm': 182.0},
     'weights': history([(14, 63.0), (9, 63.5), (4, 64.0), (0, 64.6)])},
    {'name': 'older weigh-ins outside the window are ignored', 'profile': {'dob': '1990-01-01', 'gender': 'Female', 'height_cm': 168.0},
     'weights': history([(40, 90.0), (35, 89.0), (20, 72.0), (13, 71.6), (6, 71.9), (1, 71.2)])},
    {'name': 'too few weigh-ins', 'profile': {'dob': '1990-01-01', 'gender': 'Male', 'height_cm': 170.0},
     'weights': history([(20, 80.0), (10, 79.5), (0, 79.0)])},
]


def age_on(dob, today):
    b = date.fromisoformat(dob)
    return today.year - b.year - ((today.month, today.day) < (b.month, b.day))


def main():
    model = json.load(open(MODEL))
    out = {'today': TODAY.isoformat(), 'model_gate_passed': model['gate_passed'], 'cases': []}
    for c in CASES:
        p = c['profile']
        person = {'age': float(age_on(p['dob'], TODAY)), 'height_cm': p['height_cm'], 'male': 1.0 if p['gender'] == 'Male' else 0.0}
        dates = sorted(c['weights'])
        origin = date.fromisoformat(dates[0][0])
        days = np.array([(date.fromisoformat(d) - origin).days for d, _ in dates])
        kg = np.array([w for _, w in dates], float)
        keep = days >= (date.fromisoformat(dates[-1][0]) - origin).days - 27  # the app reads only the 28-day window
        f = anchor_features(person, days[keep], kg[keep]) if keep.sum() else None
        case = {**c, 'features': None, 'predictions': None}
        if f is not None:
            case['features'] = {k: f[k] for k in FEATURES if k not in ('horizon_days', 'trend_change_kg')}
            case['current_kg'] = f['current_kg']
            preds = {}
            for h in MILESTONES:
                x = [h if k == 'horizon_days' else f['slope28_kg_week'] / 7 * h if k == 'trend_change_kg' else f[k] for k in FEATURES]
                preds[str(h)] = predict(model, x)
            case['predictions'] = preds
        out['cases'].append(case)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    json.dump(out, open(OUT, 'w'), indent=1)
    print(f'wrote {OUT}: {[(c["name"], c["features"] is not None) for c in out["cases"]]}')


if __name__ == '__main__':
    main()
