import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/allergen_matcher.dart';
import '../../services/inbox_service.dart';
import '../../theme/app_theme.dart';
import '../../widgets/glass.dart';
import 'scanner_disclaimer.dart';

/// Allergy scanner results (report Module 10, FR-5/FR-6): every ingredient marked green (no match) or red (possible
/// allergen), a high-priority warning naming each ingredient and the saved allergy it may match, and "may contain"
/// statements shown separately as precautionary warnings. It never calls a product safe and gives no medical advice.
/// Pops with `true` when the user wants to scan another product.
class AllergenResultScreen extends StatefulWidget {
  final ScanResult result;

  /// The label photo, when the text came from OCR.
  final Uint8List? image;

  const AllergenResultScreen({Key? key, required this.result, this.image}) : super(key: key);

  @override
  State<AllergenResultScreen> createState() => _AllergenResultScreenState();
}

class _AllergenResultScreenState extends State<AllergenResultScreen> {
  @override
  void initState() {
    super.initState();
    final r = widget.result;
    if (r.hasDirectHit) _notify(r.allergensFound.toList());
    if (r.hasDirectHit || r.hasTraceHit) {
      HapticFeedback.heavyImpact();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (r.hasDirectHit && mounted) _showAlert();
      });
    }
  }

  /// Module 16 FR-6: a possible allergen also goes to the Notifications list and the phone's notification shade.
  Future<void> _notify(List<String> allergens) async {
    try {
      await InboxService.instance.add(InboxService.allergen(allergens, DateTime.now()), alsoOnPhone: true);
    } catch (_) {
      // Not signed in or offline: the alert dialog and banner on this screen still warn the user.
    }
  }

  void _showAlert() {
    final r = widget.result;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded, size: 52, color: AppTheme.error),
        title: const Text('POSSIBLE ALLERGEN MATCH', textAlign: TextAlign.center, style: TextStyle(color: AppTheme.error, fontWeight: FontWeight.w800)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final m in r.directMatches)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text('• ${_matchSentence(m)}', style: const TextStyle(fontWeight: FontWeight.w600, height: 1.35)),
                ),
              const SizedBox(height: 12),
              const Text('Check the printed label carefully before eating this product.'),
            ],
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK, Got It'))],
      ),
    );
  }

  static String _matchSentence(DirectMatch m) => '"${m.ingredient}" may match your ${m.hit.allergen} allergy';

  static String _how(AllergenHit h) {
    switch (h.kind) {
      case MatchKind.exact:
        return 'contains "${h.matchedTerm}"';
      case MatchKind.fuzzy:
        return 'possible match: looks like "${h.matchedTerm}" (${h.score.round()}% similar)';
      case MatchKind.embedded:
        return 'possible match: "${h.matchedTerm}" joined to another word';
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.result;
    return Scaffold(
      appBar: AppBar(title: const Text('Scan results')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Reveal(child: _hero(r)),
            const SizedBox(height: 16),
            if (r.hasDirectHit) _warningBanner(r),
            if (r.lowOcrConfidence)
              _note(Icons.blur_on_rounded, AppTheme.warning,
                  'This photo was hard to read (text-recognition confidence ${(r.ocrConfidence! * 100).round()}%). Some words may be wrong or missing. Compare with the printed label or retake the photo.'),
            if (!r.headingFound && r.hasIngredients)
              _note(Icons.search_rounded, AppTheme.textSecondary,
                  'No "Ingredients" heading was found, so all the text that was read was checked as ingredients.'),
            if (r.hasUnnamedAllergy)
              _note(Icons.help_outline_rounded, AppTheme.warning,
                  'Your profile lists "Other" without a name, so that allergy was not checked. Read the label for it yourself.'),
            if (r.precautions.isNotEmpty) ...[
              const SectionHeader('Precautionary statements', padding: EdgeInsets.fromLTRB(0, 10, 0, 10)),
              for (final p in r.precautions) _precautionTile(p),
            ],
            if (r.declarations.isNotEmpty) ...[
              const SectionHeader('Allergen statement on the label', padding: EdgeInsets.fromLTRB(0, 10, 0, 10)),
              for (final d in r.declarations) _ingredientTile(d),
            ],
            const SectionHeader('Ingredients', padding: EdgeInsets.fromLTRB(0, 10, 0, 6)),
            if (r.ingredients.isNotEmpty)
              const Padding(
                padding: EdgeInsets.only(bottom: 10),
                child: Wrap(spacing: 14, runSpacing: 6, children: [
                  _Legend(color: AppTheme.success, icon: Icons.check_circle_rounded, label: 'No match with your allergies'),
                  _Legend(color: AppTheme.error, icon: Icons.error_rounded, label: 'Possible allergen'),
                ]),
              ),
            if (r.ingredients.isEmpty)
              const Text('No individual ingredients could be picked out of the text.', style: TextStyle(color: AppTheme.textSecondary)),
            for (final i in r.ingredients) _ingredientTile(i),
            const SizedBox(height: 12),
            if (widget.image != null) _photo(widget.image!),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              shape: const Border(),
              collapsedShape: const Border(),
              title: const Text('Text that was read', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              children: [Align(alignment: Alignment.centerLeft, child: SelectableText(r.rawText, style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, height: 1.45)))],
            ),
            const SizedBox(height: 8),
            const ScannerDisclaimer(),
            const SizedBox(height: 22),
            GlowButton(icon: Icons.document_scanner_rounded, label: 'Scan another product', onPressed: () => Navigator.pop(context, true)),
          ],
        ),
      ),
    );
  }

  Widget _hero(ScanResult r) {
    final Color color;
    final IconData icon;
    final String title;
    final String subtitle;
    switch (r.verdict) {
      case ScanVerdict.allergenMatch:
        final n = r.allergensFound.length;
        color = AppTheme.error;
        icon = Icons.dangerous_rounded;
        title = '$n possible allergen match${n > 1 ? 'es' : ''}';
        subtitle = r.allergensFound.join(', ');
      case ScanVerdict.precautionMatch:
        color = AppTheme.warning;
        icon = Icons.warning_amber_rounded;
        title = 'Precautionary warning';
        subtitle = 'The label says it may contain: ${r.traceAllergens.join(', ')}';
      case ScanVerdict.noAllergiesSaved:
        color = AppTheme.primary;
        icon = Icons.person_search_rounded;
        title = 'No saved allergies to check';
        subtitle = 'Your health profile has no named food allergies, so nothing was flagged. If that is wrong, update your health profile.';
      case ScanVerdict.noIngredients:
        color = AppTheme.warning;
        icon = Icons.text_snippet_outlined;
        title = 'No ingredient list found';
        subtitle = 'Text was read, but no ingredients could be picked out. Photograph just the ingredient panel, flat and well lit.';
      case ScanVerdict.noMatch:
        color = AppTheme.success;
        icon = Icons.check_circle_outline_rounded;
        title = 'No match found';
        subtitle = 'None of your saved allergies (${r.userAllergies.join(', ')}) were matched in the text that was read. '
            'This does not guarantee the product is free of them.';
    }
    return Semantics(
      liveRegion: true,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: AppTheme.tint(color, 0.14),
          borderRadius: BorderRadius.circular(AppTheme.rHero),
          border: Border.all(color: color.withOpacity(0.55), width: 1.4),
          boxShadow: [BoxShadow(color: color.withOpacity(0.18), blurRadius: 28, offset: const Offset(0, 12))],
        ),
        child: Column(
          children: [
            Container(
              width: 68,
              height: 68,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle, boxShadow: [BoxShadow(color: color.withOpacity(0.4), blurRadius: 18, offset: const Offset(0, 6))]),
              child: Icon(icon, size: 36, color: Colors.white),
            ),
            const SizedBox(height: 14),
            Text(title, textAlign: TextAlign.center, style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: color, letterSpacing: -0.4)),
            const SizedBox(height: 4),
            Text(subtitle, textAlign: TextAlign.center, style: const TextStyle(color: AppTheme.textPrimary, fontWeight: FontWeight.w600, height: 1.4)),
          ],
        ),
      ),
    );
  }

  /// High-priority warning: each flagged ingredient with the saved allergy it may match.
  Widget _warningBanner(ScanResult r) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.error,
        borderRadius: BorderRadius.circular(AppTheme.rLarge),
        boxShadow: [BoxShadow(color: AppTheme.error.withOpacity(0.3), blurRadius: 18, offset: const Offset(0, 8))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(children: [
            Icon(Icons.warning_rounded, color: Colors.white),
            SizedBox(width: 10),
            Expanded(child: Text('Warning: possible allergen', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 16))),
          ]),
          const SizedBox(height: 8),
          for (final m in r.directMatches)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('• ${_matchSentence(m)} (${_how(m.hit)})',
                  style: const TextStyle(color: Colors.white, height: 1.4, fontWeight: FontWeight.w600)),
            ),
          const SizedBox(height: 8),
          const Text('Check the printed label carefully before eating this product.',
              style: TextStyle(color: Colors.white, height: 1.4, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }

  Widget _note(IconData icon, Color color, String text) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: AppTheme.tint(color, 0.10), borderRadius: BorderRadius.circular(AppTheme.rMedium)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: 20, color: color),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: const TextStyle(color: AppTheme.textPrimary, height: 1.45, fontSize: 13.5))),
      ]),
    );
  }

  Widget _precautionTile(PrecautionCheck p) {
    const color = AppTheme.warning;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.tint(color, p.flagged ? 0.18 : 0.08),
        borderRadius: BorderRadius.circular(AppTheme.rMedium),
        border: Border.all(color: color.withOpacity(p.flagged ? 0.6 : 0.25), width: p.flagged ? 1.4 : 1),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.report_gmailerrorred_rounded, color: color, size: 22),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(p.statement, style: const TextStyle(color: AppTheme.textPrimary, fontWeight: FontWeight.w600, height: 1.4)),
            const SizedBox(height: 4),
            Text(
              p.flagged
                  ? 'Precaution: mentions your ${p.hits.map((h) => h.allergen).join(' and ')} allergy. Cross-contact is possible.'
                  : 'Precaution on the label. It does not mention your saved allergies.',
              style: TextStyle(fontSize: 12.5, color: color, fontWeight: FontWeight.w700, height: 1.35),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _ingredientTile(IngredientCheck i) {
    final color = i.flagged ? AppTheme.error : AppTheme.success;
    return Semantics(
      label: '${i.text}: ${i.flagged ? 'possible allergen' : 'no match'}',
      excludeSemantics: false,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: AppTheme.tint(color, i.flagged ? 0.12 : 0.07),
          borderRadius: BorderRadius.circular(AppTheme.rMedium),
          border: Border.all(color: color.withOpacity(i.flagged ? 0.55 : 0.28), width: i.flagged ? 1.4 : 1),
        ),
        child: Row(
          children: [
            Icon(i.flagged ? Icons.error_rounded : Icons.check_circle_rounded, size: 22, color: color),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(i.text, style: TextStyle(fontWeight: i.flagged ? FontWeight.w800 : FontWeight.w600, color: AppTheme.textPrimary)),
                  if (i.flagged)
                    for (final h in i.hits)
                      Text('Your ${h.allergen} allergy: ${_how(h)}',
                          style: const TextStyle(fontSize: 12.5, color: AppTheme.error, fontWeight: FontWeight.w700, height: 1.35)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _photo(Uint8List image) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppTheme.rMedium),
        child: Image.memory(image, height: 140, width: double.infinity, fit: BoxFit.cover, semanticLabel: 'Scanned label photo',
            errorBuilder: (_, _, _) => const SizedBox.shrink()),
      ),
    );
  }
}

class _Legend extends StatelessWidget {
  final Color color;
  final IconData icon;
  final String label;
  const _Legend({required this.color, required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, size: 16, color: color),
      const SizedBox(width: 5),
      Flexible(child: Text(label, style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w700))),
    ]);
  }
}
