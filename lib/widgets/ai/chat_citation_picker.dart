import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:flutter/material.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

typedef ChatSelection = ({List<ChatCitation> items, Set<String> pinned});

Future<void> previewCitation(BuildContext context, ChatCitation item) =>
    showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
            title:
                Text(item.label, maxLines: 2, overflow: TextOverflow.ellipsis),
            content: SingleChildScrollView(child: SelectableText(item.text)),
            actions: [CloseButton(onPressed: () => Navigator.pop(ctx))]));

class CitationPicker extends StatefulWidget {
  const CitationPicker(
      {super.key,
      required this.history,
      required this.initial,
      required this.alreadyPinned});

  final List<AiChatHistoryEntry> history;
  final ChatSelection initial;
  final Set<String> alreadyPinned;

  @override
  State<CitationPicker> createState() => _CitationPickerState();
}

class _CitationPickerState extends State<CitationPicker> {
  late final _selected = {
    for (final item in widget.initial.items) item.id: item
  };
  late final _pins = {...widget.initial.pinned};
  late final _passages = stagedNoteReferences.toList();
  int _tab = 0;
  String _query = '';
  final _items = <int, List<ChatCitation>>{};
  bool _failed = false;
  bool _loading = false;
  @override
  void initState() {
    super.initState();
    _items[0] = [for (final p in _passages) ChatCitation(p.label, p.content)];
  }

  Future<void> _selectTab(int tab) async {
    setState(() {
      _tab = tab;
      _failed = false;
    });
    if (_items.containsKey(tab)) return;
    if (tab == 3) {
      final fallback = L10n.of(context).chatCiteChats;
      final results = <ChatCitation>[];
      // Build this list only on demand. No image hydration or tool transcripts.
      for (final entry in widget.history) {
        final title = [
          if (entry.bookTitle?.isNotEmpty == true) entry.bookTitle!,
          entry.displayTitle ?? fallback
        ].join(' · ');
        final messages = entry.messages;
        for (var i = messages.length - 1; i >= 1; i--) {
          final reply = messages[i];
          if (reply is! AIChatMessage ||
              messages[i - 1] is! HumanChatMessage ||
              entry.attachmentHashes.containsKey(i - 1) ||
              hasChatMessageImages(messages[i - 1])) continue;
          final answer = ChatCitation.answer(reply);
          if (answer.isEmpty) continue;
          final question = chatMessageDisplayContent(messages[i - 1]).trim();
          results.add(ChatCitation(title, '$question\n\n$answer'));
        }
      }
      _items[3] = results;
      return;
    }
    if (_loading) return;
    _loading = true;
    try {
      final books = {
        for (final b in await bookDao.selectNotDeleteBooks()) b.id: b.title
      };
      final notes =
          await bookNoteDao.searchBookNotesAdvanced(includeThoughts: true);
      final passages = <String, ChatCitation>{};
      final thoughts = <String, ChatCitation>{};
      for (final note in notes) {
        final title = books[note.bookId];
        if (title == null || note.type == 'bookmark') continue;
        final label =
            [title, if (note.chapter.isNotEmpty) note.chapter].join(' · ');
        final thought = note.readerNote?.trim() ?? '';
        if (thought.isNotEmpty && !note.isAiThought) {
          final item = ChatCitation(label, thought);
          thoughts[item.id] = item;
        }
        if (note.content.trim().isNotEmpty) {
          final item = ChatCitation(label, note.content);
          passages[item.id] = item;
        }
      }
      _items[1] = passages.values.toList();
      _items[2] = thoughts.values.toList();
    } catch (_) {
      _failed = true;
    } finally {
      _loading = false;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final titles = [
      l.chatCiteStage,
      l.chatCitePassage,
      l.chatCiteNotes,
      l.chatCiteChats
    ];
    final list = _items[_tab];
    final visible = list
        ?.where((e) =>
            _query.isEmpty ||
            '${e.label} ${e.text}'.toLowerCase().contains(_query))
        .toList();
    final count = _selected.length;
    return PointerInterceptor(
        child: SafeArea(
            child: Padding(
                padding: EdgeInsets.only(
                    bottom: MediaQuery.viewInsetsOf(context).bottom),
                child: FractionallySizedBox(
                    heightFactor: .91,
                    child: Column(children: [
                      Padding(
                          padding: const EdgeInsets.fromLTRB(16, 6, 6, 0),
                          child: Row(children: [
                            Expanded(
                                child: Text(l.chatCite,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleLarge)),
                            TextButton(
                                onPressed: () => Navigator.pop<ChatSelection>(
                                        context, (
                                      items: _selected.values.toList(),
                                      pinned: _pins
                                    )),
                                child: Text('${l.commonConfirm} · $count')),
                            const CloseButton(),
                          ])),
                      Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: TextField(
                              onChanged: (v) => setState(
                                  () => _query = v.trim().toLowerCase()),
                              decoration: InputDecoration(
                                  isDense: true,
                                  prefixIcon: const Icon(Icons.search),
                                  hintText: l.notesQuery))),
                      SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(children: [
                            for (final (index, title) in titles.indexed)
                              Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 4),
                                  child: ChoiceChip(
                                      selected: _tab == index,
                                      showCheckmark: false,
                                      label: Text(title),
                                      onSelected: (_) => _selectTab(index))),
                          ])),
                      Expanded(
                          child: visible == null
                              ? Center(
                                  child: _failed
                                      ? TextButton(
                                          onPressed: () => _selectTab(_tab),
                                          child: Text(l.commonRetry))
                                      : const CircularProgressIndicator())
                              : ListView.builder(
                                  keyboardDismissBehavior:
                                      ScrollViewKeyboardDismissBehavior.onDrag,
                                  itemCount: visible.length + 1,
                                  itemBuilder: (ctx, i) {
                                    if (i == 0)
                                      return Padding(
                                          padding: const EdgeInsets.all(14),
                                          child: Text(
                                              visible.isEmpty
                                                  ? l.chatCiteEmpty
                                                  : l.chatCiteTip,
                                              style: Theme.of(ctx)
                                                  .textTheme
                                                  .bodySmall));
                                    final item = visible[i - 1];
                                    final key = item.id;
                                    final locked =
                                        widget.alreadyPinned.contains(key);
                                    final selected = _selected.containsKey(key);
                                    void toggle() => setState(() {
                                          if (selected) {
                                            _selected.remove(key);
                                            _pins.remove(key);
                                          } else {
                                            _selected[key] = item;
                                          }
                                        });
                                    return ListTile(
                                        selected: selected,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                                horizontal: 8),
                                        leading: Checkbox(
                                            value: selected || locked,
                                            onChanged: locked
                                                ? null
                                                : (_) => toggle()),
                                        title: Text(item.text,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis),
                                        subtitle: Text(
                                            locked
                                                ? l.chatCiteSame
                                                : item.label,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis),
                                        onTap: locked ? null : toggle,
                                        trailing: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              IconButton(
                                                  tooltip: l.chatCitePreview,
                                                  icon: const Icon(Icons
                                                      .visibility_outlined),
                                                  onPressed: () =>
                                                      previewCitation(
                                                          context, item)),
                                              if (_tab == 0)
                                                IconButton(
                                                    tooltip: l.chatCiteRemove,
                                                    icon: const Icon(Icons
                                                        .remove_circle_outline),
                                                    onPressed: () =>
                                                        setState(() {
                                                          final index =
                                                              _items[0]!
                                                                  .indexOf(
                                                                      item);
                                                          removeStagedNoteReference(
                                                              _passages
                                                                  .removeAt(
                                                                      index));
                                                          _items[0]!
                                                              .removeAt(index);
                                                          _selected.remove(key);
                                                          _pins.remove(key);
                                                        })),
                                            ]));
                                  })),
                      if (count > 0 &&
                          MediaQuery.viewInsetsOf(context).bottom == 0)
                        SwitchListTile(
                            title: Text(l.chatCitePin),
                            subtitle: Text(l.chatCitePinHint),
                            value: _pins.length == count,
                            onChanged: (v) => setState(() {
                                  _pins.clear();
                                  if (v) _pins.addAll(_selected.keys);
                                })),
                    ])))));
  }
}
