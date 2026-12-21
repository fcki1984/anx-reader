import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';

enum KindleImportError implements Exception {
  damaged,
  encrypted,
  unsupported;

  String message(L10n l) => switch (this) {
        damaged => l.importKindleDamaged,
        encrypted => l.importKindleEncrypted,
        unsupported => l.importKindleUnsupported,
      };
}

/// Match the Palm database and PalmDOC fields read by Foliate's mobi.js.
/// Metadata alone can be readable even when the text records are encrypted.
Future<void> checkKindleFile(File file) async {
  final input = await file.open();
  try {
    final header = await input.read(82);
    if (header.length < 82) throw KindleImportError.damaged;
    if (String.fromCharCodes(header, 60, 68) != 'BOOKMOBI') {
      throw KindleImportError.unsupported;
    }
    final pdb = ByteData.sublistView(header);
    final records = pdb.getUint16(76);
    final first = pdb.getUint32(78);
    if (records == 0 || first < 78 + records * 8) {
      throw KindleImportError.damaged;
    }
    await input.setPosition(first);
    final record = await input.read(20);
    if (record.length < 20 || String.fromCharCodes(record, 16) != 'MOBI') {
      throw KindleImportError.damaged;
    }
    final palm = ByteData.sublistView(record);
    if (palm.getUint16(12) != 0) throw KindleImportError.encrypted;
    if (!const {1, 2, 17480}.contains(palm.getUint16(0))) {
      throw KindleImportError.unsupported;
    }
  } finally {
    await input.close();
  }
}
