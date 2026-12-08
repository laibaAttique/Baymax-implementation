import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import '../../services/allergen_dictionary.dart';
import '../../services/allergen_matcher.dart';
import '../../services/api_client.dart';
import '../../services/ocr_service.dart';
import '../../services/user_allergies.dart';
import '../../theme/app_theme.dart';
import '../../widgets/glass.dart';
import 'allergen_result_screen.dart';
import 'scanner_disclaimer.dart';

/// Picks a photo; null when the user cancels.
typedef LabelImagePicker = Future<LabelPhoto?> Function(ImageSource source);

/// Allergy scanner (report Module 10): photograph or upload a product label (FR-1), read it with OCR (FR-2: Google
/// ML Kit on the phone by default, or Google Cloud Vision through the backend, see [OcrConfig]) and compare it with
/// the allergies already saved in the user's health profile (Module 2) (FR-3/FR-4). Allergies are never asked for
/// here and never changed.
class AllergyScanner extends StatefulWidget {
  /// Test seams; the app uses the real camera/gallery, the configured OCR engine and the profile.
  final LabelImagePicker? pickImage;
  final OcrReader? ocr;
  final UserAllergyService? allergyService;

  const AllergyScanner({Key? key, this.pickImage, this.ocr, this.allergyService}) : super(key: key);

  @override
  State<AllergyScanner> createState() => _AllergyScannerState();
}

class _Problem {
  final IconData icon;
  final String title;
  final String message;

  /// Offer "Try again" with the same photo (server/network trouble), as opposed to taking a new one.
  final bool retrySamePhoto;
  const _Problem(this.icon, this.title, this.message, {this.retrySamePhoto = false});
}

class _AllergyScannerState extends State<AllergyScanner> {
  final _textCtrl = TextEditingController();
  late final UserAllergyService _allergyService = widget.allergyService ?? UserAllergyService.instance;
  late final OcrReader _ocr = widget.ocr ?? OcrConfig.reader;

  late Future<UserAllergies> _allergies;
  LabelPhoto? _photo;
  Uint8List? get _image => _photo?.bytes;
  bool _scanning = false;
  _Problem? _problem;

  @override
  void initState() {
    super.initState();
    _allergies = _allergyService.load();
  }

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  Future<LabelPhoto?> _pick(ImageSource source) async {
    if (widget.pickImage != null) return widget.pickImage!(source);
    // ~2000 px keeps small ingredient print legible for OCR (and a cloud upload well under the 8 MB limit).
    final file = await ImagePicker().pickImage(source: source, maxWidth: 2000, maxHeight: 2000, imageQuality: 88);
    if (file == null) return null;
    return LabelPhoto(await file.readAsBytes(), path: file.path);
  }

  Future<void> _choose(ImageSource source) async {
    LabelPhoto? photo;
    try {
      photo = await _pick(source);
    } catch (_) {
      setState(() => _problem = const _Problem(Icons.no_photography_rounded, 'Could not open the camera or gallery',
          'Allow Baymax to use the camera and photos in your phone\'s settings, then try again.'));
      return;
    }
    if (photo == null || !mounted) return; // cancelled
    setState(() {
      _photo = photo;
      _problem = null;
    });
    await _scan();
  }

  Future<void> _scan() async {
    final photo = _photo;
    if (photo == null) return;
    setState(() {
      _scanning = true;
      _problem = null;
    });
    try {
      final allergies = await _allergies;
      if (allergies.status == AllergyLoadStatus.error) {
        _allergies = _allergyService.load(refresh: true); // "Try again" waits for this fresh attempt
        _fail(_Problem(Icons.cloud_off_rounded, 'Could not load your saved allergies',
            '${allergies.error ?? 'Please try again.'} The label is not checked until your allergies are loaded.',
            retrySamePhoto: true));
        return;
      }
      final ocr = await _ocr(photo);
      if (!mounted) return;
      if (!ocr.hasText) {
        _fail(const _Problem(Icons.text_fields_rounded, 'No text found in this photo',
            'Move closer to the ingredient list, keep it flat and in focus, avoid glare, and take the photo again.'));
        return;
      }
      await AllergenDictionary.ensureLoaded();
      if (!mounted) return;
      setState(() => _scanning = false);
      await _showResult(AllergenMatcher.analyze(ocr.text, allergies.saved, ocrConfidence: ocr.confidence), image: photo.bytes);
    } on ApiException catch (e) {
      _fail(_problemFor(e));
    } on OcrException catch (e) {
      _fail(_Problem(Icons.broken_image_outlined, 'This photo could not be read', e.message));
    } catch (_) {
      _fail(const _Problem(Icons.error_outline_rounded, 'Scanning failed', 'Something went wrong while reading the label. Please try again.',
          retrySamePhoto: true));
    }
  }

  _Problem _problemFor(ApiException e) {
    switch (e.statusCode) {
      case null:
        return const _Problem(Icons.wifi_off_rounded, 'Could not reach Baymax',
            'Check your internet connection and try again. You can also type the ingredients below.', retrySamePhoto: true);
      case 401:
        return const _Problem(Icons.lock_outline_rounded, 'Please sign in again', 'Your session has expired. Sign in again to scan labels.');
      case 503:
        return _Problem(Icons.build_circle_outlined, 'Label scanning is unavailable', '${e.message} You can type the ingredients below instead.',
            retrySamePhoto: true);
      case 413:
      case 415:
      case 422:
        return _Problem(Icons.broken_image_outlined, 'This photo could not be read', e.message);
      default:
        return _Problem(Icons.error_outline_rounded, 'Text recognition failed', e.message, retrySamePhoto: true);
    }
  }

  void _fail(_Problem p) {
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _problem = p;
    });
  }

  Future<void> _checkTyped() async {
    final text = _textCtrl.text;
    if (text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Type or paste an ingredient list first.')));
      return;
    }
    final allergies = await _allergies;
    if (!mounted) return;
    if (allergies.status == AllergyLoadStatus.error) {
      setState(() => _allergies = _allergyService.load(refresh: true));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(allergies.error ?? 'Could not load your saved allergies.')));
      return;
    }
    await AllergenDictionary.ensureLoaded(); // the ingredient dictionary (a small bundled file) is read once
    if (!mounted) return;
    await _showResult(AllergenMatcher.analyze(text, allergies.saved));
  }

  Future<void> _showResult(ScanResult result, {Uint8List? image}) async {
    final again = await Navigator.push<bool>(context, MaterialPageRoute(builder: (_) => AllergenResultScreen(result: result, image: image)));
    if (again == true && mounted) {
      setState(() {
        _photo = null;
        _problem = null;
        _textCtrl.clear();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Allergy scanner')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Reveal(child: _allergyCard()),
            const SectionHeader('Scan a product label', padding: EdgeInsets.fromLTRB(0, 26, 0, 4)),
            const Text('Photograph the ingredient list, keeping the text flat, sharp and well lit.',
                style: TextStyle(color: AppTheme.textSecondary, fontSize: 13.5, height: 1.4, fontWeight: FontWeight.w500)),
            const SizedBox(height: 14),
            _preview(),
            if (_problem != null) ...[const SizedBox(height: 14), _problemCard(_problem!)],
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: _scanning ? null : () => _choose(ImageSource.camera),
                    icon: const Icon(Icons.photo_camera_rounded),
                    label: Text(_image == null ? 'Camera' : 'Retake'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _scanning ? null : () => _choose(ImageSource.gallery),
                    icon: const Icon(Icons.photo_library_rounded),
                    label: const Text('Gallery'),
                  ),
                ),
              ],
            ),
            const SectionHeader('Or type / paste the ingredients', padding: EdgeInsets.fromLTRB(0, 30, 0, 12)),
            TextField(
              controller: _textCtrl,
              minLines: 4,
              maxLines: 8,
              decoration: const InputDecoration(hintText: 'Wheat flour, sugar, milk powder, soy oil, peanut butter, salt'),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: _scanning ? null : _checkTyped,
              icon: const Icon(Icons.fact_check_rounded),
              label: const Text('Check ingredients'),
            ),
            const SizedBox(height: 18),
            const ScannerDisclaimer(),
          ],
        ),
      ),
    );
  }

  Widget _allergyCard() {
    return SizedBox(
      width: double.infinity,
      child: GlassCard(
        child: FutureBuilder<UserAllergies>(
          future: _allergies,
          builder: (context, snap) {
            final a = snap.data;
            Widget body;
            if (a == null) {
              body = const Row(children: [
                SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                SizedBox(width: 10),
                Text('Loading your saved allergies…', style: TextStyle(color: AppTheme.textSecondary, fontSize: 13.5)),
              ]);
            } else if (a.status == AllergyLoadStatus.error) {
              body = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(a.error ?? 'Could not load your saved allergies.', style: const TextStyle(color: AppTheme.error, fontSize: 13.5, height: 1.4)),
                TextButton.icon(
                  onPressed: () => setState(() => _allergies = _allergyService.load(refresh: true)),
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('Retry'),
                ),
              ]);
            } else if (a.status == AllergyLoadStatus.noProfile) {
              body = const Text('You have not completed your health profile yet, so no allergies are saved and nothing will be flagged.',
                  style: TextStyle(color: AppTheme.textSecondary, fontSize: 13.5, height: 1.4));
            } else {
              body = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (a.named.isEmpty)
                  const Text('No food allergies are saved in your health profile, so nothing will be flagged.',
                      style: TextStyle(color: AppTheme.textSecondary, fontSize: 13.5, height: 1.4))
                else
                  Wrap(spacing: 8, runSpacing: 8, children: [for (final x in a.named) InfoChip(x, icon: Icons.warning_amber_rounded, color: AppTheme.error)]),
                if (a.hasUnnamed)
                  const Padding(
                    padding: EdgeInsets.only(top: 10),
                    child: Text('"Other" is ticked without a name, so Baymax cannot check that allergy. Read labels for it yourself.',
                        style: TextStyle(color: AppTheme.warning, fontSize: 12.5, height: 1.4, fontWeight: FontWeight.w600)),
                  ),
              ]);
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(children: [
                  IconWell(icon: Icons.shield_rounded, color: AppTheme.teal, size: 38),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text('Your saved allergies',
                        style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: AppTheme.textPrimary, letterSpacing: -0.2)),
                  ),
                ]),
                const SizedBox(height: 12),
                body,
                const SizedBox(height: 8),
                const Text('From your health profile. Change them by editing your profile.',
                    style: TextStyle(color: AppTheme.textSecondary, fontSize: 12, height: 1.4)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _preview() {
    final image = _image;
    if (image == null) {
      return Container(
        width: double.infinity,
        height: 150,
        decoration: BoxDecoration(
          color: AppTheme.tint(AppTheme.primary, 0.05),
          borderRadius: BorderRadius.circular(AppTheme.rLarge),
          border: Border.all(color: AppTheme.border, width: 1.4),
        ),
        child: const Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.document_scanner_rounded, size: 40, color: AppTheme.primary),
            SizedBox(height: 8),
            Text('No photo yet', style: TextStyle(fontWeight: FontWeight.w700, color: AppTheme.textPrimary)),
            SizedBox(height: 2),
            Text('Use the camera or pick a photo from your gallery', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          ],
        ),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppTheme.rLarge),
      child: SizedBox(
        width: double.infinity,
        height: 230,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Image.memory(image, fit: BoxFit.cover, gaplessPlayback: true, semanticLabel: 'Photo of the product label',
                errorBuilder: (_, _, _) => Container(
                      color: AppTheme.tint(AppTheme.error, 0.08),
                      alignment: Alignment.center,
                      child: const Icon(Icons.broken_image_outlined, color: AppTheme.textSecondary, size: 40),
                    )),
            if (_scanning) const _ScanningOverlay(),
          ],
        ),
      ),
    );
  }

  Widget _problemCard(_Problem p) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.tint(AppTheme.error, 0.08),
        borderRadius: BorderRadius.circular(AppTheme.rMedium),
        border: Border.all(color: AppTheme.error.withOpacity(0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(p.icon, color: AppTheme.error),
            const SizedBox(width: 10),
            Expanded(child: Text(p.title, style: const TextStyle(fontWeight: FontWeight.w800, color: AppTheme.error, fontSize: 15))),
          ]),
          const SizedBox(height: 6),
          Text(p.message, style: const TextStyle(color: AppTheme.textPrimary, height: 1.4, fontSize: 13.5)),
          if (p.retrySamePhoto && _image != null)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(onPressed: _scanning ? null : _scan, icon: const Icon(Icons.refresh_rounded), label: const Text('Try again')),
            ),
        ],
      ),
    );
  }
}

/// Dimmed photo with a moving scan line while the label is being read (static when animations are disabled).
class _ScanningOverlay extends StatefulWidget {
  const _ScanningOverlay();

  @override
  State<_ScanningOverlay> createState() => _ScanningOverlayState();
}

class _ScanningOverlayState extends State<_ScanningOverlay> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.of(context).disableAnimations) {
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      label: 'Reading the label',
      child: Container(
        color: Colors.black.withOpacity(0.45),
        child: Stack(
          children: [
            AnimatedBuilder(
              animation: _c,
              builder: (context, _) => Align(
                alignment: Alignment(0, -1 + 2 * _c.value),
                child: Container(height: 3, margin: const EdgeInsets.symmetric(horizontal: 18), decoration: BoxDecoration(
                  color: AppTheme.aqua,
                  boxShadow: [BoxShadow(color: AppTheme.aqua.withOpacity(0.7), blurRadius: 12)],
                )),
              ),
            ),
            const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2.6, color: Colors.white)),
                  SizedBox(height: 12),
                  Text('Reading the label…', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 15)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
