import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final _questions = FutureProvider.autoDispose
    .family<List<BookNote>, int>((_, bookId) => ReadingQuestion.list(bookId));

class ReadingQuestionsButton extends ConsumerWidget {
  const ReadingQuestionsButton({super.key, required this.book});

  final Book book;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notes = ref.watch(_questions(book.id)).valueOrNull;
    final count = notes?.where((n) => !ReadingQuestion.isResolved(n)).length;
    final title = L10n.of(context).readingQuestions;
    return TextButton(
      onPressed: () => showReadingQuestions(context, book,
          onOpenSource: () => Navigator.pop(context)),
      child: Text(count == null ? title : '$title · $count'),
    );
  }
}

typedef _Selection = ({BookNote note, bool compare});

Future<void> showReadingQuestions(
  BuildContext context,
  Book book, {
  AiReadingQuoteContext? current,
  VoidCallback? onOpenSource,
  BookNote? reflectOn,
}) async {
  final selection = await showModalBottomSheet<_Selection>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 720),
    builder: (context) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: FractionallySizedBox(
        heightFactor: .85,
        child: _ReadingQuestions(
            book: book, current: current, reflectOn: reflectOn),
      ),
    ),
  );
  if (selection == null || !context.mounted) return;
  final reader = readingPageKey.currentState;
  if (reader == null || reader.widget.book.id != book.id) return;
  if (selection.compare && current != null) {
    await reader
        .askThisBook(comparison: (note: selection.note, current: current));
  } else {
    onOpenSource?.call();
    reader.openReadingQuestion(selection.note);
  }
}

class _ReadingQuestions extends ConsumerStatefulWidget {
  const _ReadingQuestions(
      {required this.book, required this.current, this.reflectOn});
  final BookNote? reflectOn;
  final Book book;
  final AiReadingQuoteContext? current;

  @override
  ConsumerState<_ReadingQuestions> createState() => _ReadingQuestionsState();
}

class _ReadingQuestionsState extends ConsumerState<_ReadingQuestions> {
  final _draft = TextEditingController();
  late int? _editing = widget.reflectOn?.id;
  int? _failed;
  bool? _resolved;
  String _query = '';
  bool _saving = false;

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  Future<void> _save(BookNote note, {bool? resolved}) async {
    if (_saving) return;
    final text = _draft.text.trim();
    if (resolved == null && text.isEmpty) return;
    setState(() {
      _saving = true;
      _failed = null;
    });
    try {
      if (resolved == null) {
        await ReadingQuestion.reflect(note, text);
      } else {
        await ReadingQuestion.resolve(note, resolved);
      }
      if (!mounted) return;
      ref.invalidate(bookNotesControllerProvider(widget.book));
      ref.invalidate(_questions(widget.book.id));
      _editing = null;
      _draft.clear();
    } catch (_) {
      _failed = note.id;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final provider = _questions(widget.book.id);
    final focus = widget.reflectOn;
    final all = ref.watch(provider);
    final notes = all.whenData((items) => items.where((n) {
          if (focus != null) return n.id == focus.id && n.cfi == focus.cfi;
          if (_resolved != null && ReadingQuestion.isResolved(n) != _resolved) {
            return false;
          }
          return _query.isEmpty ||
              [n.chapter, n.content, ReadingQuestion.text(n)]
                  .any((v) => v.toLowerCase().contains(_query));
        }).toList());
    return SafeArea(
      top: false,
      child: Column(children: [
        ListTile(
          title: Text(l.readingQuestions,
              style: Theme.of(context).textTheme.titleLarge),
          trailing: const CloseButton(),
        ),
        if (focus == null &&
            _editing == null &&
            (all.valueOrNull?.isNotEmpty ?? false))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Column(children: [
              TextFormField(
                initialValue: _query,
                decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: l.questionSearch,
                    isDense: true),
                onChanged: (v) =>
                    setState(() => _query = v.trim().toLowerCase()),
              ),
              Wrap(spacing: 4, children: [
                for (final (state, label) in <(bool?, String)>[
                  (null, l.questionAll),
                  (false, l.questionPending),
                  (true, l.questionDone)
                ])
                  ChoiceChip(
                      label: Text(label),
                      selected: state == _resolved,
                      showCheckmark: false,
                      onSelected: (_) => setState(() => _resolved = state)),
              ]),
            ]),
          ),
        Expanded(
            child: notes.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => Center(
              child: TextButton(
            onPressed: () => ref.invalidate(provider),
            child: Text(l.commonRetry),
          )),
          data: (notes) => notes.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(focus != null
                      ? l.bookEvidenceMissing
                      : _query.isNotEmpty || _resolved != null
                          ? l.questionNoMatches
                          : l.readingQuestionsEmpty))
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: notes.length,
                  separatorBuilder: (_, __) => const Divider(),
                  itemBuilder: (_, index) => _question(notes[index]),
                ),
        )),
      ]),
    );
  }

  Widget _question(BookNote note) {
    final l = L10n.of(context);
    final current = widget.current;
    final resolved = ReadingQuestion.isResolved(note);
    final text = ReadingQuestion.text(note);
    final editing = _editing == note.id;
    final enabled = !_saving && _editing == null;
    return Column(
      key: ValueKey(note.id),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (note.chapter.isNotEmpty)
          Text(note.chapter, style: Theme.of(context).textTheme.labelMedium),
        Text(note.content),
        if (text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(text, style: Theme.of(context).textTheme.bodyLarge),
          ),
        if (_failed == note.id)
          Text(l.inlineCompanionSaveFailed,
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        if (editing) ...[
          TextField(
            controller: _draft,
            enabled: !_saving,
            autofocus: true,
            minLines: 1,
            maxLines: 5,
            decoration: InputDecoration(labelText: l.readingQuestionReflection),
          ),
          Wrap(alignment: WrapAlignment.end, children: [
            TextButton(
              onPressed: _saving
                  ? null
                  : () => setState(() {
                        _editing = null;
                        _draft.clear();
                      }),
              child: Text(l.commonCancel),
            ),
            FilledButton(
                onPressed: _saving ? null : () => _save(note),
                child: Text(l.commonSave)),
          ]),
        ] else
          Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: [
            if (current != null &&
                current.hasText &&
                current.bookId == note.bookId &&
                current.cfi != note.cfi &&
                current.existingNoteId != note.id)
              FilledButton.tonal(
                onPressed: enabled
                    ? () => Navigator.pop(context, (note: note, compare: true))
                    : null,
                child: Text(l.readingQuestionCompare),
              ),
            TextButton(
              onPressed: enabled && note.cfi.isNotEmpty
                  ? () => Navigator.pop(context, (note: note, compare: false))
                  : null,
              child: Text(l.bookEvidenceOpen),
            ),
            TextButton(
              onPressed:
                  enabled ? () => setState(() => _editing = note.id) : null,
              child: Text(l.readingQuestionReflection),
            ),
            TextButton.icon(
              icon: Icon(
                  resolved ? Icons.check_circle : Icons.radio_button_unchecked),
              onPressed:
                  enabled ? () => _save(note, resolved: !resolved) : null,
              label: Text(resolved
                  ? l.readingQuestionReopen
                  : l.readingQuestionResolve),
            ),
          ]),
      ],
    );
  }
}
