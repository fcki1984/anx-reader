import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';

/// The comparison cursor is local and never assigned to the shelf's Book.
abstract final class ReferencePosition {
  static String _key(Book book) => 'localReferencePosition.${book.id}';

  static String? read(Book book) {
    final saved = Prefs().prefs.getStringList(_key(book));
    if (saved == null ||
        saved.length != 3 ||
        saved.first != book.filePath ||
        saved[1] != (book.md5 ?? '') ||
        saved.last.isEmpty) return null;
    return saved.last;
  }

  static Future<void> save(Book book, String cfi) async {
    if (cfi.isEmpty || cfi == read(book)) return;
    await Prefs()
        .prefs
        .setStringList(_key(book), [book.filePath, book.md5 ?? '', cfi]);
  }
}
