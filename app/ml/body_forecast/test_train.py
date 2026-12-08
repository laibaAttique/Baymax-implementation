"""Unit tests for train.py (run: python -I test_train.py -v; does not need the dataset).

The small weigh-in series below are hand-written TEST INPUTS for the arithmetic; they are not training data.
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402

import train  # noqa: E402

PERSON = {'age': 30.0, 'height_cm': 175.0, 'male': 1.0}


class FitLine(unittest.TestCase):
    def test_matches_numpy_polyfit(self):
        days = np.array([0, 2, 5, 9, 14, 20])
        kg = np.array([80.0, 79.6, 79.9, 79.1, 78.8, 78.5])
        slope, last_fit, sd = train.fit_line(days, kg)
        p = np.polyfit(days, kg, 1)
        self.assertAlmostEqual(slope, p[0], places=10)
        self.assertAlmostEqual(last_fit, np.polyval(p, 20), places=10)
        resid = kg - np.polyval(p, days)
        self.assertAlmostEqual(sd, np.sqrt((resid ** 2).sum() / 4), places=10)

    def test_needs_three_points_and_spread_dates(self):
        self.assertIsNone(train.fit_line(np.array([0, 1]), np.array([70.0, 70.1])))
        self.assertIsNone(train.fit_line(np.array([3, 3, 3]), np.array([70.0, 70.1, 70.2])))


class AnchorRules(unittest.TestCase):
    def test_same_rules_as_the_app(self):
        self.assertIsNone(train.anchor_features(PERSON, np.array([0, 7, 14]), np.array([70.0, 70, 70])))  # 3 weigh-ins
        self.assertIsNone(train.anchor_features(PERSON, np.array([0, 4, 8, 13]), np.array([70.0, 70, 70, 70])))  # span 13
        f = train.anchor_features(PERSON, np.array([0, 5, 10, 14]), np.array([70.0, 70.5, 70.2, 70.4]))
        self.assertIsNotNone(f)
        self.assertEqual(f['n_weigh_ins'], 4)

    def test_only_the_last_28_days_are_used(self):
        days = np.array([0, 3, 30, 40, 50, 57])
        kg = np.array([99.0, 99.0, 70.0, 70.2, 70.1, 70.3])
        f = train.anchor_features(PERSON, days, kg)
        self.assertEqual(f['n_weigh_ins'], 4)
        self.assertLess(abs(f['current_kg'] - 70.2), 0.2)


class Samples(unittest.TestCase):
    def setUp(self):
        dates = pd.date_range('2020-01-01', periods=40, freq='2D')
        self.weights = {'pA': pd.DataFrame({'date': dates, 'weight': 70 + 0.01 * np.arange(40)}),
                        'pB': pd.DataFrame({'date': dates, 'weight': 90 - 0.02 * np.arange(40)})}
        self.people = {'pA': PERSON, 'pB': {'age': 50.0, 'height_cm': 160.0, 'male': 0.0}}

    def test_targets_come_only_from_later_weigh_ins(self):
        s = train.build_samples(self.people, self.weights)
        self.assertGreater(len(s), 0)
        self.assertTrue(s[train.FEATURES].notna().all().all())
        for _, r in s.sample(50, random_state=0).iterrows():
            df = self.weights[r['pid']]
            day = (df['date'] - df['date'].min()).dt.days.to_numpy()
            t, h = r['anchor_day'], r['horizon_days']
            near = (np.abs(day - (t + h)) <= train.TARGET_TOLERANCE_DAYS) & (day > t)
            self.assertAlmostEqual(r['target_change_kg'], df['weight'].to_numpy()[near].mean() - r['current_kg'], places=9)

    def test_leave_one_person_out_never_mixes_people(self):
        s = train.build_samples(self.people, self.weights)
        from sklearn.model_selection import GroupKFold
        for tr, te in GroupKFold(n_splits=2).split(s, groups=s['pid']):
            self.assertFalse(set(s['pid'].iloc[tr]) & set(s['pid'].iloc[te]))


class Gate(unittest.TestCase):
    @staticmethod
    def report(gb, none, trend, beats_none=10, beats_trend=10, people=15):
        r = {'gradient_boosting': {'mae': gb}, 'no_change': {'mae': none}, 'trend_line': {'mae': trend},
             'people': people, 'people_where_gb_beats_no_change': beats_none, 'people_where_gb_beats_trend': beats_trend}
        return {str(h): r for h in train.MILESTONES}

    def test_passes_only_with_a_clear_margin_over_both_baselines(self):
        self.assertTrue(train.gate(self.report(0.80, 0.92, 1.6))[0])
        self.assertFalse(train.gate(self.report(0.91, 0.92, 1.6))[0])  # under 5 % better than no change
        self.assertFalse(train.gate(self.report(0.80, 0.92, 0.79))[0])  # worse than the trend line
        self.assertFalse(train.gate(self.report(0.80, 0.92, 1.6, beats_none=5))[0])  # only for a minority of people


class Cleaning(unittest.TestCase):
    def test_same_day_typo_is_dropped_before_duplicates_are_merged(self):
        import tempfile
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, 'pX'))
            rows = [('%02d/01/2020' % d, 65.0) for d in range(1, 11)] + [('05/01/2020', 78.0)]
            pd.DataFrame(rows, columns=['date', 'weight']).to_csv(os.path.join(root, 'pX', 'reporting.csv'), index=False)
            audit = {'people': {}, 'skipped': {}}
            df = train.load_weights(root, 'pX', audit)
        self.assertEqual(len(df), 10)
        self.assertTrue((df['weight'] == 65.0).all())
        self.assertEqual(audit['people']['pX']['outliers_removed'][0]['weight'], 78.0)


if __name__ == '__main__':
    unittest.main()
