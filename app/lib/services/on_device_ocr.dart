import 'dart:io';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'ocr_service.dart';

/// Allergy scanner (report Module 10, FR-2): reads a label photo on the phone with Google ML Kit text recognition
/// (Latin script, model bundled in the app). Free, no API key, works offline, and the photo is never uploaded.
class OnDeviceOcr {
  OnDeviceOcr._();
  static final OnDeviceOcr instance = OnDeviceOcr._();

  Future<OcrResult> read(LabelPhoto photo) async {
    File? temp;
    final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      var path = photo.path;
      if (path == null || !File(path).existsSync()) {
        // No file from the picker (should not happen on a phone): write the bytes to a temporary file.
        final dir = await Directory.systemTemp.createTemp('baymax_label');
        temp = File('${dir.path}/label.jpg')..writeAsBytesSync(photo.bytes);
        path = temp.path;
      }
      return fromRecognizedText(await recognizer.processImage(InputImage.fromFilePath(path)));
    } on MissingPluginException {
      throw const OcrException('Text recognition is not available on this device. Type the ingredients below instead.');
    } on PlatformException catch (e) {
      throw OcrException('The phone could not read this photo${e.message == null ? '' : ' (${e.message})'}. Try another photo.');
    } finally {
      recognizer.close().catchError((_) {});
      try {
        temp?.parent.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// Text in reading order plus the mean word (element) confidence. ML Kit reports confidence on Android only.
  static OcrResult fromRecognizedText(RecognizedText r) {
    final confidences = <double>[
      for (final block in r.blocks)
        for (final line in block.lines)
          for (final element in line.elements)
            if (element.confidence != null) element.confidence!,
    ];
    final text = r.text.isNotEmpty ? r.text : r.blocks.map((b) => b.text).join('\n');
    final mean = confidences.isEmpty ? null : confidences.reduce((a, b) => a + b) / confidences.length;
    return OcrResult(text, confidence: text.trim().isEmpty ? null : mean);
  }
}
