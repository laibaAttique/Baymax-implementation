import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'api_client.dart';
import 'on_device_ocr.dart';

/// A label photo from the camera or gallery.
class LabelPhoto {
  final Uint8List bytes;

  /// File path from the image picker; on-device OCR reads the file (EXIF rotation included).
  final String? path;

  const LabelPhoto(this.bytes, {this.path});
}

/// Text read from a label photo.
class OcrResult {
  final String text;

  /// Mean word confidence 0..1 reported by the OCR engine, or null when it gave none (ML Kit on iOS).
  final double? confidence;

  const OcrResult(this.text, {this.confidence});

  bool get hasText => text.trim().isNotEmpty;
}

/// Text recognition failed for a reason that is not a server/network error.
class OcrException implements Exception {
  final String message;
  const OcrException(this.message);

  @override
  String toString() => message;
}

/// Reads the text on a label photo. Swappable in tests.
typedef OcrReader = Future<OcrResult> Function(LabelPhoto photo);

enum OcrEngine {
  /// Google ML Kit text recognition on the phone (default): free, offline, the photo never leaves the phone.
  onDevice,

  /// Google Cloud Vision through the backend (`POST /api/scan/ocr`); needs a Vision credential with billing.
  cloud,
}

/// Which OCR engine the allergy scanner uses. On-device unless built with `--dart-define=OCR_ENGINE=cloud`
/// (and always cloud on the web, where ML Kit does not run).
class OcrConfig {
  OcrConfig._();

  static const String _setting = String.fromEnvironment('OCR_ENGINE');

  static OcrEngine get engine => (kIsWeb || _setting == 'cloud') ? OcrEngine.cloud : OcrEngine.onDevice;

  static OcrReader get reader => engine == OcrEngine.cloud ? OcrService.instance.read : OnDeviceOcr.instance.read;
}

/// Allergy scanner (report Module 10, FR-2), cloud option: the image goes to our backend (signed-in users only),
/// which calls Google Cloud Vision, so no Google credential ever ships inside the app.
class OcrService {
  OcrService._();
  static final OcrService instance = OcrService._();

  Future<OcrResult> read(LabelPhoto photo) async {
    final body = await ApiClient.instance.send(
      'POST',
      '/api/scan/ocr',
      body: {'imageBase64': base64Encode(photo.bytes)},
      timeout: const Duration(seconds: 45),
    );
    final map = body is Map ? body : const {};
    return OcrResult((map['text'] as String?) ?? '', confidence: (map['confidence'] as num?)?.toDouble());
  }

  Future<String> extractText(Uint8List imageBytes) async => (await read(LabelPhoto(imageBytes))).text;
}
