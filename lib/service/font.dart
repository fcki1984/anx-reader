import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;

const Set<String> supportedFontExtensions = {
  'ttf',
  'otf',
  'woff',
  'woff2',
  'ttc',
};

bool isSupportedFontFile(FileSystemEntity entity) {
  if (entity is! File) return false;
  final name = p.basename(entity.path);
  if (name.startsWith('.')) return false;
  final ext = p.extension(name).replaceFirst('.', '').toLowerCase();
  return supportedFontExtensions.contains(ext);
}

/// A synced selection can refer to a font installed only on another device.
/// Keep the preference so installing that font here restores the selection.
FontModel localReadingFont() {
  final saved = Prefs().font;
  if (saved.name == 'book' || saved.name == 'system') return saved;
  final file = File(p.join(getFontDir().path, saved.litePath));
  if (isSupportedFontFile(file) && file.existsSync()) return saved;
  return FontModel(
      label: L10n.of(navigatorKey.currentContext!).followBook,
      name: 'book',
      path: 'book');
}

List<File> listLocalFontFiles() {
  final fontDir = getFontDir();
  if (!fontDir.existsSync()) return const [];
  final files =
      fontDir.listSync().where(isSupportedFontFile).cast<File>().toList();
  files.sort(
    (a, b) => p.basename(a.path).toLowerCase().compareTo(
          p.basename(b.path).toLowerCase(),
        ),
  );
  return files;
}

Future<List<File>> importFont() async {
  final FilePickerResult? result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: supportedFontExtensions.toList(growable: false),
    allowMultiple: true,
    withData: false,
  );

  if (result == null) {
    return const [];
  }

  final fontDir = getFontDir();
  if (!await fontDir.exists()) {
    await fontDir.create(recursive: true);
  }

  final imported = <File>[];
  for (final picked in result.files) {
    try {
      final rawName = p.basename(picked.name).trim();
      if (rawName.isEmpty) continue;
      final destPath = p.join(fontDir.path, rawName);
      final destFile = File(destPath);

      if (picked.path != null && picked.path!.isNotEmpty) {
        final srcFile = File(picked.path!);
        if (await srcFile.exists()) {
          await srcFile.copy(destPath);
        } else if (picked.bytes != null && picked.bytes!.isNotEmpty) {
          await destFile.writeAsBytes(picked.bytes!, flush: true);
        } else {
          continue;
        }
      } else if (picked.bytes != null && picked.bytes!.isNotEmpty) {
        await destFile.writeAsBytes(picked.bytes!, flush: true);
      } else {
        continue;
      }

      if (await destFile.exists() && await destFile.length() > 0) {
        imported.add(destFile);
      }
    } catch (e, s) {
      AnxLog.severe('importFont: failed to import ${picked.name}: $e', s);
    }
  }

  final ctx = navigatorKey.currentContext;
  if (ctx != null && ctx.mounted) {
    if (imported.isNotEmpty) {
      AnxToast.show(L10n.of(ctx).commonSuccess);
    } else {
      AnxToast.show(L10n.of(ctx).commonFailed);
    }
  }

  return imported;
}
