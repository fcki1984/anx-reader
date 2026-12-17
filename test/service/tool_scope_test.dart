import 'package:anx_reader/service/ai/tools/books_tags_list_tool.dart';
import 'package:anx_reader/service/ai/tools/current_chapter_content_tool.dart';
import 'package:anx_reader/service/ai/tools/chapter_content_by_href_tool.dart';
import 'package:anx_reader/service/ai/tools/repository/chapter_content_repository.dart';
import 'package:anx_reader/service/ai/tools/repository/tag_repository.dart';
import 'package:anx_reader/service/ai/tools/tags_list_tool.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ref extends Fake implements WidgetRef {}

class _Chapters extends Fake implements ChapterContentRepository {
  @override
  Future<String> fetchByHref(WidgetRef ref,
          {required String href, int? maxCharacters}) async =>
      href == 'known' ? 'specified chapter' : '';
}

void main() {
  test('malformed tag filters cannot expand to every book', () async {
    const repo = TagRepository();
    final list = BooksTagsListTool(repo);
    for (final filter in [
      null,
      [],
      [0],
      [1, -3],
      [1.5],
      ['1']
    ]) {
      await expectLater(list.run({'bookIds': filter}), throwsFormatException);
    }
    await expectLater(list.run({'book_id': 1}), throwsFormatException);
    await expectLater(
        TagsListTool(repo).run({
          'bookIds': [1]
        }),
        throwsFormatException);
  });
  test('an invalid chapter request never returns the current chapter',
      () async {
    final ref = _Ref();
    final repo = _Chapters();
    final current = CurrentChapterContentTool(ref, repo);
    final byHref = ChapterContentByHrefTool(ref, repo);
    await expectLater(current.run({'href': 'unknown'}), throwsFormatException);
    await expectLater(
        byHref.run(byHref.parseInput({'href': 'unknown'})), throwsStateError);
    expect(await byHref.run(byHref.parseInput({'href': 'known'})),
        {'content': 'specified chapter'});
  });
}
