import '../utils/fuzzy.dart';
import 'allergen_dictionary.dart';
import 'ingredient_parser.dart';

/// How an ingredient was linked to an allergy.
enum MatchKind {
  /// The ingredient contains an allergen word or phrase exactly (plurals allowed).
  exact,

  /// Spelling/OCR variation of an allergen word (RapidFuzz `ratio` within the edit budget).
  fuzzy,

  /// An allergen word fused with another word because OCR lost a space ("wheatflour").
  embedded,
}

class AllergenHit {
  /// The allergy from the user's profile (e.g. "Dairy").
  final String allergen;

  /// The dictionary word/phrase that matched (e.g. "milk powder", "butter").
  final String matchedTerm;

  final MatchKind kind;

  /// RapidFuzz-style similarity 0..100 between [matchedTerm] and the text on the label (100 for exact matches).
  final double score;

  const AllergenHit(this.allergen, this.matchedTerm, {this.kind = MatchKind.exact, this.score = 100});

  /// False when the match tolerated OCR/spelling errors ("possible match").
  bool get exact => kind == MatchKind.exact;
}

class IngredientCheck {
  final String text;
  final List<AllergenHit> hits;
  const IngredientCheck(this.text, this.hits);
  bool get flagged => hits.isNotEmpty;
}

/// A precautionary statement from the label ("May contain traces of nuts.") and the user's allergies it mentions.
class PrecautionCheck {
  final String statement;
  final List<AllergenHit> hits;
  const PrecautionCheck(this.statement, this.hits);
  bool get flagged => hits.isNotEmpty;
}

/// What the result screen leads with. None of these means "safe": a label can be misread or incomplete.
enum ScanVerdict {
  /// An ingredient or the label's allergen statement may match a saved allergy.
  allergenMatch,

  /// Only a "may contain" statement mentions a saved allergy.
  precautionMatch,

  /// The user has no named allergy saved, so nothing could be checked.
  noAllergiesSaved,

  /// No ingredient could be picked out of the text.
  noIngredients,

  /// Nothing in the text that was read matched a saved allergy.
  noMatch,
}

/// One flagged ingredient and the allergy it may match, for the warning banner.
class DirectMatch {
  final String ingredient;
  final AllergenHit hit;
  const DirectMatch(this.ingredient, this.hit);
}

class ScanResult {
  final String rawText;
  final List<IngredientCheck> ingredients;

  /// Items of the label's own allergen statement ("Contains: milk, soy").
  final List<IngredientCheck> declarations;

  /// Every precautionary statement on the label, whether or not it mentions a saved allergy.
  final List<PrecautionCheck> precautions;

  /// Named allergies that were checked.
  final List<String> userAllergies;

  /// True when the profile lists "Other" without a name: Baymax cannot check that allergy.
  final bool hasUnnamedAllergy;

  /// True when an "Ingredients" heading was found on the label.
  final bool headingFound;

  /// Mean OCR word confidence 0..1 (ML Kit on Android or Google Vision), when the text came from a photo.
  final double? ocrConfidence;

  const ScanResult({
    required this.rawText,
    required this.ingredients,
    this.declarations = const [],
    this.precautions = const [],
    required this.userAllergies,
    this.hasUnnamedAllergy = false,
    this.headingFound = true,
    this.ocrConfidence,
  });

  /// Allergens mentioned in "may contain" statements.
  List<AllergenHit> get traceHits => [for (final p in precautions) ...p.hits];

  /// Distinct allergies matched by the ingredient list or the label's allergen statement.
  Set<String> get allergensFound => {
        for (final i in [...ingredients, ...declarations])
          for (final h in i.hits) h.allergen,
      };

  Set<String> get traceAllergens => {for (final h in traceHits) h.allergen};

  /// Every (ingredient, allergy) pair behind [allergensFound], ingredient list first.
  List<DirectMatch> get directMatches => [
        for (final i in [...ingredients, ...declarations])
          for (final h in i.hits) DirectMatch(i.text, h),
      ];

  bool get hasDirectHit => allergensFound.isNotEmpty;
  bool get hasTraceHit => traceAllergens.isNotEmpty;

  /// Nothing matched. This is NOT a safety verdict: OCR and matching can miss allergens.
  bool get noMatchFound => !hasDirectHit && !hasTraceHit;

  bool get hasIngredients => ingredients.isNotEmpty || declarations.isNotEmpty;

  /// Below this mean OCR confidence the photo is reported as hard to read (a heuristic, not tuned on real photos).
  static const lowConfidence = 0.70;
  bool get lowOcrConfidence => ocrConfidence != null && ocrConfidence! < lowConfidence;

  ScanVerdict get verdict {
    if (hasDirectHit) return ScanVerdict.allergenMatch;
    if (hasTraceHit) return ScanVerdict.precautionMatch;
    if (userAllergies.isEmpty) return ScanVerdict.noAllergiesSaved;
    if (!hasIngredients) return ScanVerdict.noIngredients;
    return ScanVerdict.noMatch;
  }
}

/// Allergy scanner (report Module 10, FR-3/FR-4): compares the ingredients on a label with the allergies saved in
/// the user's health profile (Module 2). Matching uses synonym dictionaries, exclusion phrases and RapidFuzz-style
/// fuzzy scores ([Fuzzy.ratio], [Fuzzy.partialRatio]), and errs toward warning.
class AllergenMatcher {
  AllergenMatcher._();

  /// Allergen → words/phrases that indicate it.
  static const synonyms = <String, List<String>>{
    'gluten': [
      'wheat', 'barley', 'rye', 'malt', 'semolina', 'spelt', 'durum', 'farina', 'couscous', 'bulgur',
      'seitan', 'triticale', 'gluten', 'maida', 'atta', 'suji', 'sooji', 'flour', 'oats', 'oat',
    ],
    'dairy': [
      'milk', 'cream', 'butter', 'cheese', 'yogurt', 'yoghurt', 'whey', 'casein', 'caseinate', 'lactose',
      'ghee', 'paneer', 'curd', 'custard', 'buttermilk', 'milk powder', 'skimmed milk', 'dahi', 'khoya',
    ],
    'nuts': [
      'peanut', 'almond', 'cashew', 'walnut', 'pistachio', 'hazelnut', 'pecan', 'macadamia', 'brazil nut',
      'pine nut', 'groundnut', 'marzipan', 'praline', 'nut', 'badam', 'pista', 'kaju',
    ],
    'soy': [
      'soy', 'soya', 'soybean', 'soybeans', 'soy lecithin', 'tofu', 'edamame', 'miso', 'tempeh',
      'textured vegetable protein',
    ],
    'shellfish': [
      'shrimp', 'prawn', 'crab', 'lobster', 'crayfish', 'crawfish', 'clam', 'mussel', 'oyster', 'scallop',
      'shellfish', 'krill', 'langoustine',
    ],
    'eggs': [
      'egg', 'egg white', 'egg yolk', 'albumin', 'albumen', 'ovalbumin', 'lysozyme', 'mayonnaise',
      'meringue', 'ovomucoid', 'eggnog',
    ],
    'fish': ['fish', 'salmon', 'tuna', 'cod', 'anchovy', 'anchovies', 'sardine', 'mackerel', 'fish sauce'],
    'sesame': ['sesame', 'tahini', 'til'],
    'peanuts': ['peanut', 'groundnut', 'groundnuts', 'arachis', 'monkey nut', 'moongphali', 'mungfali'],
  };

  /// Phrases that contain an allergen word but are NOT that allergen.
  static const _exclusions = <String, List<String>>{
    'dairy': [
      'coconut milk', 'almond milk', 'soy milk', 'soya milk', 'oat milk', 'rice milk', 'cashew milk',
      'cocoa butter', 'shea butter', 'peanut butter', 'almond butter', 'coconut cream', 'cream of tartar',
      'nut butter', 'butter bean', 'butternut', 'milk free',
    ],
    'gluten': [
      'rice flour', 'corn flour', 'maize flour', 'gram flour', 'chickpea flour', 'potato flour',
      'tapioca flour', 'almond flour', 'coconut flour', 'soy flour', 'besan', 'gluten free', 'gluten-free',
      'cornflour', 'buckwheat flour', 'buckwheat', 'millet flour',
    ],
    'nuts': ['nutmeg', 'coconut', 'butternut', 'doughnut', 'donut', 'chestnut water', 'nut free', 'peanut free'],
    'eggs': ['eggplant', 'egg plant', 'egg free', 'eggless'],
    'soy': ['soy free'],
  };

  /// Minimum RapidFuzz [Fuzzy.ratio] for a single-word spelling variation; the Levenshtein edit budget
  /// ([Fuzzy.wordsMatch]) must also hold, which stops look-alikes such as almond/salmon (ratio 83).
  static const minWordRatio = 80.0;

  /// Minimum [Fuzzy.partialRatio] for a multi-word allergen phrase of 10+ characters.
  static const minPhraseRatio = 90.0;

  static String _key(String allergy) => allergy.trim().toLowerCase();

  static List<String> synonymsFor(String allergy) {
    final k = _key(allergy);
    return synonyms[k] ?? [k];
  }

  /// Profile values that are not a checkable allergy name.
  static bool _isPlaceholder(String a) {
    final k = _key(a);
    return k.isEmpty || k == 'none' || k == 'other';
  }

  /// Analyse OCR/pasted [text] against the user's saved [allergies] (as stored, "None"/"Other" included).
  static ScanResult analyze(String text, List<String> allergies, {double? ocrConfidence}) {
    final userAllergies = allergies.where((a) => !_isPlaceholder(a)).toList();
    final parsed = IngredientParser.parse(text);

    return ScanResult(
      rawText: text,
      ingredients: [for (final p in parsed.ingredients) IngredientCheck(p, _hitsIn(p, userAllergies))],
      declarations: [for (final d in parsed.declarations) IngredientCheck(d, _hitsIn(d, userAllergies))],
      precautions: [for (final s in parsed.precautions) PrecautionCheck(s, _hitsIn(s, userAllergies))],
      userAllergies: userAllergies,
      hasUnnamedAllergy: allergies.any((a) => _key(a) == 'other'),
      headingFound: parsed.headingFound,
      ocrConfidence: ocrConfidence,
    );
  }

  static List<AllergenHit> _hitsIn(String phrase, List<String> allergies) {
    final hits = <AllergenHit>[];
    for (final allergy in allergies) {
      // The built-in word lists and fuzzy matching first; the ingredient dictionary (Open Food Facts taxonomies, when the
      // file is present) then catches names they do not know, so adding the dictionary can only add warnings.
      final hit = matchOne(phrase, allergy) ?? _fromDictionary(phrase, allergy);
      if (hit != null) hits.add(hit);
    }
    return hits;
  }

  /// [allergy] found in [phrase] by the ingredient dictionary, or null (also when no dictionary is loaded). The same exclusion
  /// phrases as [matchOne] are removed first, so "nut free" or "coconut milk" never raise a warning here either.
  static AllergenHit? _fromDictionary(String phrase, String allergy) {
    final dict = AllergenDictionary.instance;
    if (dict == null || dict.isEmpty) return null;
    var hay = ' ${Fuzzy.tokens(phrase).map(Fuzzy.deOcr).join(' ')} ';
    for (final ex in _exclusions[_key(allergy)] ?? const <String>[]) {
      hay = hay.replaceAll(' ${Fuzzy.normalize(ex)} ', ' ');
    }
    final term = dict.detect(hay)[_key(allergy)];
    return term == null ? null : AllergenHit(allergy, term);
  }

  /// The strongest link between [phrase] and [allergy], or null. Exact beats fuzzy beats embedded.
  static AllergenHit? matchOne(String phrase, String allergy) {
    // Space-padded so whole-word checks are simple `contains` calls.
    var hay = ' ${Fuzzy.tokens(phrase).map(Fuzzy.deOcr).join(' ')} ';

    final exclusions = _exclusions[_key(allergy)] ?? const <String>[];
    for (final ex in exclusions) {
      hay = hay.replaceAll(' ${Fuzzy.normalize(ex)} ', ' ');
    }
    final fusedExclusions = {for (final ex in exclusions) Fuzzy.normalize(ex).replaceAll(' ', '')};

    final terms = synonymsFor(allergy).map(Fuzzy.normalize).toList();

    // 1. Exact whole-word / whole-phrase match (optional plural).
    for (final t in terms) {
      if (hay.contains(' $t ') || hay.contains(' ${t}s ') || hay.contains(' ${t}es ')) {
        return AllergenHit(allergy, t);
      }
    }

    final tokens = hay.trim().split(' ').where((t) => t.length >= 4).toList();
    AllergenHit? best;
    void consider(String term, MatchKind kind, double score) {
      final b = best;
      if (b == null || kind.index < b.kind.index || (kind == b.kind && score > b.score)) {
        best = AllergenHit(allergy, term, kind: kind, score: score);
      }
    }

    for (final t in terms) {
      if (!t.contains(' ')) {
        for (final token in tokens) {
          // 2. Spelling / OCR variation of a single word ("buttter", "peanul").
          for (final candidate in {token, Fuzzy.singular(token)}) {
            if (Fuzzy.wordsMatch(t, candidate)) {
              final score = Fuzzy.ratio(t, candidate);
              if (score >= minWordRatio) consider(t, MatchKind.fuzzy, score);
            }
          }
          // 3. Allergen word fused with a neighbour because OCR dropped a space ("wheatflour", "skimmilk").
          if (t.length >= 4 &&
              token.length >= t.length + 3 &&
              (token.startsWith(t) || token.endsWith(t)) &&
              !fusedExclusions.contains(token)) {
            consider(t, MatchKind.embedded, Fuzzy.partialRatio(t, token));
          }
        }
      } else if (t.length >= 10) {
        // 4. Long allergen phrase with OCR/spelling errors ("texturd vegetable protien").
        final score = Fuzzy.partialRatio(t, hay.trim());
        if (score >= minPhraseRatio) consider(t, MatchKind.fuzzy, score);
      }
    }
    return best;
  }
}
