import 'package:flutter/material.dart';
import '../../theme/app_theme.dart';

/// The accuracy disclaimer shown on the scanner and on every result.
class ScannerDisclaimer extends StatelessWidget {
  const ScannerDisclaimer({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.tint(AppTheme.warning, 0.08),
        borderRadius: BorderRadius.circular(AppTheme.rMedium),
        border: Border.all(color: AppTheme.warning.withOpacity(0.3)),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline_rounded, size: 18, color: AppTheme.warning),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              'Text recognition and ingredient matching can miss or misread allergens, and recipes change. '
              'No match does not mean a product is safe. Always read the printed label yourself, especially if you have a serious allergy.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.textPrimary, height: 1.45),
            ),
          ),
        ],
      ),
    );
  }
}
