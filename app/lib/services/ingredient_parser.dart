/// Allergy scanner (report Module 10, FR-3): turns the text read from a product label into individual ingredients,
/// the label's own allergen statement ("Contains: milk, soy") and its precautionary statements ("May contain
/// traces of nuts"). Pure Dart, no network: the same code checks OCR text and text the user typed.
class ParsedLabel {
  /// The text as received (OCR output or typed).
  final String rawText;

  /// True when an "Ingredients" heading was found; otherwise all readable text was treated as the ingredient list.
  final bool headingFound;

  /// Individual ingredients, in label order, without duplicates.
  final List<String> ingredients;

  /// Items of the label's allergen statement ("Contains: milk, soy" → ["milk", "soy"]).
  final List<String> declarations;

  /// Precautionary statements, verbatim ("May contain traces of peanuts.").
  final List<String> precautions;

  const ParsedLabel({
    required this.rawText,
    required this.headingFound,
    required this.ingredients,
    required this.declarations,
    required this.precautions,
  });

  bool get isEmpty => ingredients.isEmpty && declarations.isEmpty;
}

class IngredientParser {
  IngredientParser._();

  /// Precautionary ("may contain") wording. Each match starts a statement that runs to the end of its sentence.
  static final precautionMarker = RegExp(
    r'\b(may (also )?contain|might contain|can contain|could contain|traces? of|not suitable for|'
    r'(manufactured|produced|made|packed|packaged|processed|prepared)( in| on| at)? (a |the )?([a-z\-]+ ){0,2}(facility|factory|plant|line|equipment|premises|site|environment)|'
    r'(facility|factory|kitchen) (that|which) (also )?(handles|processes|uses))',
    caseSensitive: false,
  );

  /// The label's own allergen statement, e.g. "Contains: milk, soy" or "Allergy advice: contains wheat".
  /// "Contains 2% or less of …" is part of US ingredient lists, not an allergen statement, so it is excluded.
  static final _declarationMarker = RegExp(
    r'\b(allergy advice|allergen information|allergens?)\s*(:|[\-–]\s)\s*(contains\s*:?\s*)?|'
    r'\bcontains\s*:\s*|'
    r'(^|(?<=[.;]\s?))\s*contains\s+(?!\d|less|more|not\b|no\b|traces?\b|only\b|added\b)',
    caseSensitive: false,
  );

  static final _headingWithColon = RegExp(r'\bingredients?(\s+list)?\s*[:\-–]', caseSensitive: false);
  static final _headingUpper = RegExp(r'\bINGREDIENTS?\b');

  /// Text that usually follows the ingredient list on a label (nutrition panel, storage, dates, maker).
  static final _endMarker = RegExp(
    r'\b(nutrition(al)?\s+(facts|information|info|values?|declaration)|nutrition\b|typical values|'
    r'energy\s*\(?\s*(kcal|kj)|per\s+100\s*(g|ml)\b|storage|store (in|at|below|away)|keep (in|refrigerated|cool|away|dry)|'
    r'once opened|best before|use by|expiry|exp\.?\s*date|mfg\.?\s*date|mfd\b|manufactured by|marketed by|packed by|'
    r'distributed by|imported by|net\s+(wt|weight|content|contents|quantity)|batch\s*(no|number)|lot\s*(no|number)|'
    r'directions|serving suggestion|customer care|consumer care|www\.|https?:)',
    caseSensitive: false,
  );

  /// Lines of a nutrition panel ("Protein 3.2 g", "Calories 120").
  static final _nutritionLine = RegExp(
    r'(^\d)|\b\d+([.,]\d+)?\s*(g|mg|mcg|µg|kcal|kj|cal|ml|iu)\b|\b(calories|protein|carbohydrates?|total fat|saturated fat|sodium|sugars?)\s+\d',
    caseSensitive: false,
  );

  /// Start of a nutrition entry glued to the last ingredient when OCR joins lines ("salt Protein 3 g").
  static final _nutritionTail = RegExp(
    r'\s\b(energy|calories|protein|carbohydrates?|total fat|fat|saturated fat|trans fat|sodium|salt|sugars?|fibre|fiber|cholesterol)\s*\d',
    caseSensitive: false,
  );

  static final _lessThanClause = RegExp(
    r'(contains\s+)?(\d+([.,]\d+)?\s*%\s+or\s+less\s+of|less\s+than\s+\d+([.,]\d+)?\s*%\s+of)\s*(the\s+following\s*)?:?',
    caseSensitive: false,
  );

  static final _percent = RegExp(r'\d+([.,]\d+)?\s*%');

  static final _additive = RegExp(r'^(e|ins)\s?\d{3,4}[a-z]?$', caseSensitive: false);

  static ParsedLabel parse(String raw) {
    var text = _flatten(raw);

    // 1. Precautionary statements, from anywhere on the label.
    final precautions = <String>[];
    text = _extractSentences(text, precautionMarker, (s) {
      if (!precautions.any((p) => p.toLowerCase() == s.toLowerCase())) precautions.add(s);
    });

    // 2. The label's own allergen statement ("Contains: milk, soy").
    final declarations = <String>[];
    text = _extractSentences(text, _declarationMarker, (s) {
      final body = s.replaceFirst(_declarationMarker, '');
      // A statement lists allergens, so "wheat and egg" is two items (unlike an ingredient such as "salt and pepper").
      for (final item in _split(body).expand((i) => i.split(RegExp(r'\s+(?:and|&)\s+', caseSensitive: false)))) {
        final t = item.trim();
        if (t.isNotEmpty && !declarations.any((d) => d.toLowerCase() == t.toLowerCase())) declarations.add(t);
      }
    });

    // 3. The ingredient list itself: after the heading, up to whatever usually follows it.
    var body = text;
    var headingFound = false;
    final heading = _headingWithColon.firstMatch(body) ?? _headingUpper.firstMatch(body);
    if (heading != null) {
      headingFound = true;
      body = body.substring(heading.end);
      final end = _endMarker.firstMatch(body);
      if (end != null) body = body.substring(0, end.start);
    }

    final ingredients = <String>[];
    final seen = <String>{};
    for (final item in _split(body)) {
      if (seen.add(item.toLowerCase())) ingredients.add(item);
    }

    return ParsedLabel(
      rawText: raw,
      headingFound: headingFound,
      ingredients: ingredients,
      declarations: declarations,
      precautions: precautions,
    );
  }

  /// One line of text: re-joins words hyphenated across line breaks ("whe-\nat" → "wheat") and collapses whitespace.
  static String _flatten(String raw) {
    var t = raw.replaceAll('\r', '');
    t = t.replaceAllMapped(RegExp(r'([A-Za-z])[-‐]\s*\n\s*([a-z])'), (m) => '${m[1]}${m[2]}');
    return t.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Removes every sentence that starts at [marker] from [text], passing each one (trimmed) to [onSentence].
  /// A sentence ends at a full stop followed by a space (not a decimal point), at text that usually follows the
  /// ingredient list, at an "Ingredients:" heading, or after 240 characters.
  static String _extractSentences(String text, RegExp marker, void Function(String) onSentence) {
    var out = text;
    for (var guard = 0; guard < 20; guard++) {
      final m = marker.firstMatch(out);
      if (m == null) break;
      final start = m.start;
      var end = out.length;
      final stop = RegExp(r'\.(\s|$)').firstMatch(out.substring(m.end));
      if (stop != null) end = m.end + stop.start + 1;
      for (final stopAt in [_endMarker, _headingWithColon]) {
        final next = stopAt.firstMatch(out.substring(m.end));
        if (next != null && m.end + next.start < end) end = m.end + next.start;
      }
      if (end - start > 240) end = start + 240;
      final sentence = out.substring(start, end).trim();
      if (sentence.isNotEmpty) onSentence(sentence);
      out = '${out.substring(0, start)} ${out.substring(end)}'.trim();
    }
    return out;
  }

  /// Splits ingredient text into items. Brackets become separators (sub-ingredients are checked on their own),
  /// percentages and "2% or less of" clauses are dropped, and fragments without letters or that look like a
  /// nutrition panel are skipped.
  static List<String> _split(String text) {
    final cleaned = text
        .replaceAll(_lessThanClause, ',')
        .replaceAll(_percent, ' ')
        .replaceAll(RegExp(r'[()\[\]{}]'), ',');
    final items = <String>[];
    for (var part in cleaned.split(RegExp(r'[,;•·|]|\.(?=\s|$)|\s+-\s+'))) {
      part = part
          .replaceAll(RegExp(r'\s+'), ' ')
          .replaceAll(RegExp(r'^[\s*.:\-–†‡]+|[\s*.:\-–†‡]+$'), '')
          .replaceFirst(RegExp(r'^(and|&|with|plus)\s+', caseSensitive: false), '')
          .trim();
      if (part.isEmpty) continue;
      // Keep words and additive numbers (E322, INS 471); drop stray digits and symbols.
      if (!RegExp(r'[A-Za-z]{2,}').hasMatch(part) && !_additive.hasMatch(part)) continue;
      final tail = _nutritionTail.firstMatch(part);
      if (tail != null) part = part.substring(0, tail.start).trim();
      if (part.isEmpty || _nutritionLine.hasMatch(part)) continue;
      items.add(part);
    }
    return items;
  }
}
