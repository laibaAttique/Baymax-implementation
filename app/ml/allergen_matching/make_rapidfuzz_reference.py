"""Reference scores from the real RapidFuzz library for the allergy scanner (report Module 10).

The app matches ingredients on the phone in Dart, so it cannot import RapidFuzz (a Python/C++ library).
`app/lib/utils/fuzzy.dart` ports RapidFuzz 3.x `fuzz.ratio` and `fuzz.partial_ratio`. This script writes the
scores RapidFuzz itself gives for a fixed set of string pairs to `app/test/fixtures/rapidfuzz_reference.json`;
`app/test/allergy_scanner_test.dart` fails if the Dart port disagrees with any of them.

Run (from app/), in an isolated environment:
    python -m venv D:/tmp/rapidfuzz-venv
    D:/tmp/rapidfuzz-venv/Scripts/python -m pip install rapidfuzz==3.14.3
    D:/tmp/rapidfuzz-venv/Scripts/python -I ml/allergen_matching/make_rapidfuzz_reference.py
"""
import json
import random
from pathlib import Path

import rapidfuzz
from rapidfuzz import fuzz

OUT = Path(__file__).resolve().parents[2] / "test" / "fixtures" / "rapidfuzz_reference.json"

# Pairs that occur in label matching: allergen terms against OCR'd ingredient words and phrases.
DOMAIN_PAIRS = [
    ("butter", "buttter"), ("butter", "buttor"), ("butter", "batter"), ("peanut", "peanul"), ("peanut", "paenut"),
    ("almond", "salmon"), ("gluten", "glutamate"), ("lactose", "lactase"), ("casein", "caseinate"),
    ("milk", "mi1k"), ("milk", "milkpowder"), ("milk", "skimmilk"), ("wheat", "wheatflour"), ("wheat", "buckwheat"),
    ("wheat", "whealflour"), ("shrimp", "shrimps"), ("hazelnut", "hazlenut"), ("pistachio", "pistacio"),
    ("sesame", "sesamе"), ("soy lecithin", "s0y lecithn"), ("soy lecithin", "emulsifier soy lecithin e322"),
    ("textured vegetable protein", "texturd vegetable protien"), ("milk powder", "skimmed milk powder"),
    ("egg white", "dried eggwhite powder"), ("fish sauce", "fishsauce"), ("brazil nut", "brazil nuts"),
    ("mayonnaise", "mayonaise"), ("albumin", "albumen"), ("yogurt", "yoghurt"), ("cheese", "cheddar cheese"),
    ("nut", "nutmeg"), ("egg", "eggplant"), ("cream", "creamer"), ("whey", "whey protein concentrate"),
    ("", ""), ("a", ""), ("", "abc"), ("abc", "abc"), ("abc", "cba"), ("abcd", "dcba"),
]


def random_pairs(n, seed=20261203):
    rng = random.Random(seed)
    alphabet = "abcde "
    pairs = []
    for _ in range(n):
        a = "".join(rng.choice(alphabet) for _ in range(rng.randint(1, 10)))
        b = "".join(rng.choice(alphabet) for _ in range(rng.randint(1, 14)))
        pairs.append((a, b))
    return pairs


def main():
    rows = []
    for a, b in DOMAIN_PAIRS + random_pairs(400):
        rows.append({
            "a": a,
            "b": b,
            "ratio": round(fuzz.ratio(a, b), 6),
            "partial_ratio": round(fuzz.partial_ratio(a, b), 6),
        })
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps({
        "_generated_by": "app/ml/allergen_matching/make_rapidfuzz_reference.py",
        "rapidfuzz_version": rapidfuzz.__version__,
        "processor": None,
        "pairs": rows,
    }, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"wrote {len(rows)} pairs with RapidFuzz {rapidfuzz.__version__} to {OUT}")


if __name__ == "__main__":
    main()
