import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/utils/log/common.dart';

/// A local label for an exact saved position. Sync may change the locator or
/// replace the book independently, in which case the old label is irrelevant.
class LocalBookChapter {
  static String _key(Book book) => 'localBookChapter.${book.id}';

  static String? read(Book book) {
    final entry = Prefs().prefs.getStringList(_key(book));
    if (entry == null ||
        entry.length != 3 ||
        entry[0] != book.filePath ||
        entry[1] != book.lastReadPosition) {
      return null;
    }
    return entry.last;
  }

  static Future<void> save(Book book, String chapter) async {
    if (chapter.trim().isEmpty || book.lastReadPosition.isEmpty) return;
    try {
      await Prefs().prefs.setStringList(
        _key(book),
        [book.filePath, book.lastReadPosition, chapter.trim()],
      );
    } catch (error) {
      AnxLog.warning('Could not cache chapter label: $error');
    }
  }
}
