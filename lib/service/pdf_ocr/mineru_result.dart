import 'dart:typed_data';
import 'package:anx_sync_core/pdf_mineru.dart' as shared;
import 'line_geometry.dart';
import 'ocr_types.dart';

export 'package:anx_sync_core/pdf_mineru.dart' show isMineruZip;

List<OcrLine> decodeMineruResult(Uint8List bytes) =>
    fromSharedLines(shared.decodeMineruResult(bytes));
