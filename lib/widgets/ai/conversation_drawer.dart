import 'package:anx_reader/widgets/ai/chat_loading.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/widgets/ai/topic_records.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:path/path.dart' as p;

/// Formats an [AiChatHistoryEntry] as a clean Markdown transcript suitable for
/// copying or archiving into external note-taking apps.
String formatHistoryEntryAsMarkdown(AiChatHistoryEntry entry) {
  final buf = StringBuffer();
  final title = ConversationTitle.display(entry);
  buf.writeln('# ${title.isEmpty ? "AI Conversation" : title}');
  if (entry.bookTitle != null && entry.bookTitle!.trim().isNotEmpty) {
    buf.writeln('> Book: ${entry.bookTitle!.trim()}');
  }
  if (entry.model.trim().isNotEmpty) {
    buf.writeln('> Model: ${entry.model.trim()}');
  }
  if (entry.tags.isNotEmpty) buf.writeln('> Tags: ${entry.tags.join(', ')}');
  buf.writeln();

  for (final msg in entry.messages) {
    final isUser = msg is HumanChatMessage;
    final raw = chatMessageDisplayContent(msg).trim();
    if (isUser) {
      final hasImg = hasChatMessageImages(msg);
      buf.writeln('## User');
      if (hasImg) {
        buf.writeln('*[Attached Image]*');
      }
      if (raw.isNotEmpty) {
        buf.writeln(raw);
      }
      buf.writeln();
    } else {
      final parsed = parseReasoningContent(raw);
      final answerParts = parsed.answerTimeline
          .where((e) =>
              e.type == ParsedReasoningEntryType.reply &&
              (e.text?.trim().isNotEmpty ?? false))
          .map((e) => e.text!.trim())
          .toList();
      final body = answerParts.isNotEmpty
          ? answerParts.join('\n\n')
          : reasoningContentToPlainText(raw).trim();
      if (body.isNotEmpty) {
        buf.writeln('## Assistant');
        buf.writeln(body);
        buf.writeln();
      }
    }
  }
  return buf.toString().trimRight();
}

/// The shelf view may be filtered. Resolve against the entire local catalog.
final conversationBooksProvider = FutureProvider.autoDispose<ConversationBooks>(
  (ref) async => ConversationBooks(await bookDao.selectNotDeleteBooks()),
);

class ConversationBooks {
  ConversationBooks(List<Book> books) {
    for (final book in books) {
      if (book.isDeleted) continue;
      _byId[book.id] = book;
      if (book.md5?.trim().isNotEmpty == true) {
        final key = SyncKeyBuilder.bookKey(
          fileMd5: book.md5,
          filePath: book.filePath,
        );
        _byKey[key] = book;
      }
    }
  }

  final _byKey = <String, Book>{};
  final _byId = <int, Book>{};

  Book? byId(int id) => _byId[id];

  String? resumeKey(int id) {
    final book = byId(id);
    return book == null
        ? null
        : 'localReadingCache.lastChat.${cacheBookHash(book)}';
  }

  AiChatHistoryEntry? resumeTopic(int id, List<AiChatHistoryEntry> history) {
    final key = resumeKey(id);
    if (key == null) return null;
    final preferred = Prefs().prefs.getString(key);
    if (preferred == '') return null;
    AiChatHistoryEntry? latest;
    for (final entry in history) {
      if (entry.archived || resolve(entry)?.id != id) continue;
      if (entry.id == preferred) return entry;
      if (latest == null || entry.updatedAt > latest.updatedAt) latest = entry;
    }
    return latest;
  }

  Book? resolve(AiChatHistoryEntry entry) {
    final key = entry.bookKey;
    // A foreign numeric ID may match an unrelated book on this device.
    if (key != null) return _byKey[key];
    final book = _byId[entry.bookId];
    final title = entry.bookTitle?.trim();
    if (title != null && title.isNotEmpty && book?.title.trim() != title) {
      return null;
    }
    return book;
  }
}

enum _View { recent, tags, byBook, pinned, archived }

enum _GlobalAction { topics, clear }

enum _Action {
  pin,
  archive,
  rename,
  tags,
  generate,
  details,
  copy,
  export,
  delete
}

class ConversationDrawer extends ConsumerStatefulWidget {
  const ConversationDrawer({
    super.key,
    required this.onOpen,
    required this.onNewTopic,
    this.onDeleted,
    this.replacePendingSelection = false,
    this.bookId,
    this.bookTitle,
  });

  final int? bookId;
  final String? bookTitle;
  final bool replacePendingSelection;
  final Future<void> Function(AiChatHistoryEntry) onOpen;
  final VoidCallback? onNewTopic;
  final void Function(Set<String> ids, bool currentRemoved)? onDeleted;

  @override
  ConsumerState<ConversationDrawer> createState() => _ConversationDrawerState();
}

class _ConversationDrawerState extends ConsumerState<ConversationDrawer> {
  final _search = TextEditingController();
  final _generating = <String>{};
  final _expanded = <String>{};
  _View _view = _View.recent;

  late Future<List<AiChatHistoryEntry>> _pending =
      AiHistoryStore.readPendingReviews();

  Future<void> _review(AiChatHistoryEntry item) async {
    final l = L10n.of(context);
    final keep = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l.readerReviewChats),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.readerReviewChatsHint),
            if (item.bookTitle case final title?) Text(title),
            for (final m in item.messages) ...[
              const Divider(),
              SelectableText(chatMessageDisplayContent(m)),
            ],
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(l.commonCancel)),
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(l.commonDelete)),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l.readerKeepChat)),
        ],
      ),
    );
    if (!mounted || keep == null) return;
    if (!keep && !await _confirm(l.commonDelete, l.readerReviewChatsHint))
      return;
    if (!mounted) return;
    try {
      await AiHistoryStore.resolvePendingReview(item.id, keep: keep);
      if (mounted) await ref.read(aiHistoryProvider.notifier).refresh();
    } catch (_) {
      if (mounted) AnxToast.show(l.commonFailed);
    } finally {
      if (mounted)
        setState(() => _pending = AiHistoryStore.readPendingReviews());
    }
  }

  late Future<bool> _hasTopics = _checkTopics();

  Future<bool> _checkTopics() =>
      TopicRecordStore.hasRecords().catchError((_) => false);

  bool _opening = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  String _title(AiChatHistoryEntry entry) {
    final value = ConversationTitle.display(entry);
    return value.isEmpty ? L10n.of(context).aiHistoryUntitled : value;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final scoped = widget.bookId != null;
    final books = ref.watch(conversationBooksProvider);
    final history = ref.watch(aiHistoryProvider);
    final views = {
      _View.recent: l10n.aiHistoryRecent,
      _View.tags: l10n.tagsSectionTitle,
      if (!scoped) _View.byBook: l10n.aiHistoryByBook,
      _View.pinned: l10n.aiHistoryPinned,
      if (!scoped) _View.archived: l10n.aiHistoryArchived,
    };

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    scoped
                        ? widget.bookTitle ?? l10n.aiHistoryFilterCurrentBook
                        : l10n.conversationHistory,
                    style: Theme.of(context).textTheme.titleMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton.icon(
                  onPressed: widget.onNewTopic,
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(l10n.aiHistoryNewTopic),
                ),
                if (!scoped)
                  FutureBuilder(
                    future: _hasTopics,
                    builder: (_, topics) => PopupMenuButton<_GlobalAction>(
                      itemBuilder: (_) => [
                        if (topics.data == true)
                          PopupMenuItem(
                            value: _GlobalAction.topics,
                            child: Text(l10n.topicRecords),
                          ),
                        PopupMenuItem(
                          value: _GlobalAction.clear,
                          enabled:
                              _ordinaryChats(history.valueOrNull).isNotEmpty,
                          child: Text(l10n.aiHistoryClearOrdinary),
                        ),
                      ],
                      onSelected: (action) async {
                        switch (action) {
                          case _GlobalAction.topics:
                            await showModalBottomSheet<void>(
                              context: context,
                              isScrollControlled: true,
                              useSafeArea: true,
                              builder: (_) => TopicRecordsSheet(
                                  history: history.valueOrNull ?? const []),
                            );
                            if (mounted) {
                              setState(() => _hasTopics = _checkTopics());
                            }
                          case _GlobalAction.clear:
                            await _delete(
                                _ordinaryChats(
                                    ref.read(aiHistoryProvider).valueOrNull),
                                title: l10n.aiHistoryClearOrdinary,
                                body: l10n.aiHistoryClearOrdinaryPrompt,
                                ordinary: true);
                        }
                      },
                    ),
                  ),
              ],
            ),
            FutureBuilder<List<AiChatHistoryEntry>>(
              future: _pending,
              builder: (_, snapshot) {
                final list = snapshot.data
                    ?.where((e) =>
                        !scoped ||
                        books.valueOrNull?.resolve(e)?.id == widget.bookId)
                    .toList();
                if (list == null || list.isEmpty)
                  return const SizedBox.shrink();
                return TextButton.icon(
                  icon: const Icon(Icons.restore),
                  label: Text('${l10n.readerReviewChats} · ${list.length}'),
                  onPressed: () => _review(list.first),
                );
              },
            ),
            TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => setState(_search.clear),
                      ),
                hintText:
                    scoped ? l10n.discussionsSearch : l10n.aiHistorySearchAll,
                border:
                    OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final view in views.entries)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: ChoiceChip(
                        label: Text(view.value),
                        labelPadding: const EdgeInsets.symmetric(horizontal: 3),
                        selected: _view == view.key,
                        showCheckmark: false,
                        onSelected: (_) => setState(() {
                          _view = view.key;
                        }),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: history.when(
                loading: () => const ChatLoading(),
                error: (_, __) =>
                    Center(child: Text(l10n.failedToLoadHistoryTip)),
                data: (items) {
                  if (books.isLoading && (scoped || _view == _View.byBook)) {
                    return const ChatLoading();
                  }
                  if (books.hasError && scoped) {
                    return Center(child: Text(l10n.failedToLoadHistoryTip));
                  }
                  return _list(items, books.valueOrNull);
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(List<AiChatHistoryEntry> items, ConversationBooks? books) {
    final l10n = L10n.of(context);
    final query = _search.text.trim().toLowerCase();
    final filtered = items.where((entry) {
      if (widget.bookId != null && books?.resolve(entry)?.id != widget.bookId) {
        return false;
      }
      if (_view == _View.pinned && !entry.pinned) return false;
      if (entry.archived != (_view == _View.archived)) return false;
      return query.isEmpty ||
          _title(entry).toLowerCase().contains(query) ||
          entry.tags.any((tag) => tag.toLowerCase().contains(query)) ||
          (entry.bookTitle ?? '').toLowerCase().contains(query) ||
          (books?.resolve(entry)?.title ?? '').toLowerCase().contains(query) ||
          _chapters(entry)
              .any((chapter) => chapter.toLowerCase().contains(query)) ||
          entry.messages.any((message) {
            final visible = switch (message) {
              HumanChatMessage() => chatMessageDisplayContent(message),
              AIChatMessage() => chatAnswerForContext(message.content),
              _ => '',
            };
            return visible.toLowerCase().contains(query);
          });
    }).toList();

    if (filtered.isEmpty) {
      return Center(
        child: Text(
            items.isEmpty ? l10n.noConversationTip : l10n.aiHistoryNoMatches),
      );
    }
    filtered.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    Widget tile(AiChatHistoryEntry entry) =>
        _tile(entry, books?.resolve(entry));

    final byTag = _view == _View.tags;
    if (_view != _View.byBook && !byTag) {
      return ListView.builder(
        key: ValueKey((_view, query)),
        itemCount: filtered.length,
        itemBuilder: (_, index) => tile(filtered[index]),
      );
    }

    final groups = <String, List<AiChatHistoryEntry>>{};
    final tagNames = <String, String>{};
    for (final entry in filtered) {
      if (byTag) {
        for (final tag in entry.tags.isEmpty ? const [''] : entry.tags) {
          final key = 'tag:${tag.toLowerCase()}';
          tagNames.putIfAbsent(
              key, () => tag.isEmpty ? l10n.aiHistoryUntagged : tag);
          (groups[key] ??= []).add(entry);
        }
        continue;
      }
      final book = books?.resolve(entry);
      final general = entry.bookId == null &&
          entry.bookKey == null &&
          entry.bookTitle == null;
      final key = book != null
          ? 'book:${book.id}'
          : general
              ? 'general'
              : 'unlinked';
      (groups[key] ??= []).add(entry);
    }
    final rows = <Widget Function()>[];
    final repeatedTitles = <String>{};
    final seenTitles = <String>{};
    if (!byTag) {
      for (final group in groups.values) {
        final book = books?.resolve(group.first);
        if (book != null && !seenTitles.add(book.title)) {
          repeatedTitles.add(book.title);
        }
      }
    }
    for (final group in groups.entries) {
      final label = tagNames[group.key] ??
          switch (group.key) {
            'general' => l10n.aiHistoryGeneral,
            'unlinked' => l10n.aiHistoryUnlinked,
            _ => books!.resolve(group.value.first)!.title,
          };
      final book = books?.resolve(group.value.first);
      final edition = !byTag && book != null && repeatedTitles.contains(label)
          ? [book.author, p.basename(book.filePath), '#${book.id}']
              .where((part) => part.isNotEmpty)
              .join(' · ')
          : null;
      final open = _expanded.contains(group.key);
      rows.add(() => ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(byTag
                ? Icons.label_outline
                : switch (group.key) {
                    'general' => Icons.forum_outlined,
                    'unlinked' => Icons.link_off,
                    _ => Icons.menu_book_outlined,
                  }),
            title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: edition == null
                ? null
                : Text(edition, maxLines: 2, overflow: TextOverflow.ellipsis),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              Text('${group.value.length}'),
              Icon(open ? Icons.expand_less : Icons.expand_more),
            ]),
            onTap: () => setState(() {
              if (open) {
                _expanded.remove(group.key);
              } else {
                _expanded.add(group.key);
              }
            }),
          ));
      if (open) {
        for (final entry in group.value) {
          rows.add(() => KeyedSubtree(
                key: ValueKey((group.key, entry.id)),
                child: tile(entry),
              ));
        }
      }
    }
    return ListView.builder(
      key: ValueKey((_view, query)),
      itemCount: rows.length,
      itemBuilder: (_, i) => rows[i](),
    );
  }

  Set<String> _chapters(AiChatHistoryEntry entry) => {
        for (final evidence in entry.evidence.values)
          for (final citation in evidence.citations)
            if (citation.chapter.trim().isNotEmpty) citation.chapter,
      };

  Widget _tile(AiChatHistoryEntry entry, Book? book) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final bookTitle = book?.title ?? entry.bookTitle;
    final chapters = _chapters(entry);
    final menu = {
      _Action.pin: entry.pinned ? l10n.aiHistoryUnpin : l10n.aiHistoryPin,
      if (widget.bookId == null)
        _Action.archive:
            entry.archived ? l10n.aiHistoryUnarchive : l10n.aiHistoryArchive,
      _Action.rename: l10n.aiHistoryRename,
      _Action.tags: l10n.aiHistoryEditTags,
      if ((entry.customTitle == null || entry.customTags == null) &&
          !_generating.contains(entry.id))
        _Action.generate: l10n.aiHistoryGenerate,
      _Action.details: l10n.aiHistoryDetails,
      _Action.copy: l10n.aiHistoryExportMarkdown,
      _Action.export: l10n.aiHistoryFile,
      _Action.delete: l10n.commonDelete,
    };

    return FilledContainer(
      key: ValueKey(entry.id),
      margin: const EdgeInsets.only(bottom: 6),
      padding: EdgeInsets.zero,
      radius: 15,
      child: InkWell(
        borderRadius: BorderRadius.circular(15),
        onTap: () async {
          if (_opening && !widget.replacePendingSelection) return;
          _opening = true;
          try {
            await widget.onOpen(entry);
          } catch (_) {
            if (mounted) AnxToast.show(l10n.failedToLoadHistoryTip);
          } finally {
            _opening = false;
          }
        },
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 0, 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (_generating.contains(entry.id))
                          const SizedBox.square(
                              dimension: 14,
                              child: CircularProgressIndicator(strokeWidth: 2))
                        else if (entry.pinned)
                          Icon(Icons.push_pin,
                              size: 15, color: theme.colorScheme.primary)
                        else
                          Icon(Icons.circle,
                              size: 8,
                              color: entry.completed
                                  ? Colors.green
                                  : theme.colorScheme.tertiary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _title(entry),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                      ],
                    ),
                    if (widget.bookId != null && chapters.isNotEmpty)
                      Text(chapters.join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium
                              ?.copyWith(color: theme.colorScheme.primary)),
                    if (widget.bookId == null)
                      Text(
                          bookTitle ??
                              (entry.bookKey == null && entry.bookId == null
                                  ? l10n.aiHistoryGeneral
                                  : l10n.aiHistoryUnlinked),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium
                              ?.copyWith(color: theme.colorScheme.primary)),
                    if (entry.tags.isNotEmpty) ...[
                      const SizedBox(height: 5),
                      Text(entry.tags.map((tag) => '#$tag').join('  '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant)),
                    ],
                  ],
                ),
              ),
              PopupMenuButton<_Action>(
                key: ValueKey('actions-${entry.id}'),
                onSelected: (action) => _act(action, entry),
                itemBuilder: (_) => [
                  for (final option in menu.entries)
                    PopupMenuItem(
                      value: option.key,
                      child: Text(
                        option.value,
                        style: option.key == _Action.delete
                            ? TextStyle(color: theme.colorScheme.error)
                            : null,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<AiChatHistoryEntry> _ordinaryChats(List<AiChatHistoryEntry>? history) {
    final chat = ref.read(aiChatProvider.notifier);
    return [
      for (final entry in history ?? const <AiChatHistoryEntry>[])
        if (!entry.pinned &&
            !entry.archived &&
            !chat.isSessionReplying(entry.id))
          entry,
    ];
  }

  Future<void> _delete(
    List<AiChatHistoryEntry> targets, {
    required String title,
    required String body,
    bool ordinary = false,
  }) async {
    if (targets.isEmpty) return;
    final l = L10n.of(context);
    final scope = Prefs().syncAccountScope;
    final chat = ref.read(aiChatProvider.notifier);
    if (!await _confirm(ordinary ? '$title (${targets.length})' : title,
        '$body\n\n${ordinary ? l.aiHistoryClearSync : l.aiHistoryDeleteSync}')) {
      return;
    }
    final ids = targets.map((item) => item.id).toSet();
    final currentRemoved = ids.contains(chat.currentSessionId);
    try {
      final deleted = await chat.deleteHistory(targets,
          accountScope: scope, ordinary: ordinary);
      if (!mounted) return;
      if (deleted) {
        widget.onDeleted?.call(ids, currentRemoved);
      } else {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.aiHistoryDeleteStale)));
      }
    } catch (_) {
      if (mounted) AnxToast.show(l.commonFailed);
    }
  }

  Future<bool> _confirm(String title, String body) async {
    final l10n = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(body)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l10n.commonCancel)),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(l10n.commonConfirm)),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  Future<void> _showDetails(AiChatHistoryEntry entry) {
    final service = ref
            .read(aiProvidersProvider)
            .where((provider) => provider.id == entry.serviceId)
            .firstOrNull
            ?.title ??
        entry.serviceId;
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    String time(int ms) => DateFormat('yyyy-MM-dd HH:mm')
        .format(DateTime.fromMillisecondsSinceEpoch(ms));
    final excluded = <String>[];
    for (final (index, message) in entry.messages.indexed) {
      if ((!entry.attachmentHashes.containsKey(index) ||
              hasChatMessageImages(message)) &&
          !chatImageParts(message).any(AiHistoryStore.excludesImageFromSync)) {
        continue;
      }
      final text =
          chatMessageDisplayContent(message, hideImagePlaceholder: true)
              .trim()
              .replaceAll(RegExp(r'\s+'), ' ');
      excluded.add('#${index + 1}  ${text.characters.take(48)}'.trim());
    }
    final pins = ChatPins(entry.id).resolve(entry.messages);
    final fields = {
      if (excluded.isNotEmpty) l10n.aiHistoryDeviceImages: excluded.join('\n'),
      if (pins.isNotEmpty)
        l10n.aiHistoryDevicePins: pins.map((item) => item.label).join('\n'),
      if (entry.tags.isNotEmpty) l10n.tagsSectionTitle: entry.tags.join(' · '),
      l10n.aiHistoryModel:
          [service, entry.model].where((s) => s.isNotEmpty).join(' · '),
      l10n.aiHistoryCreated: time(entry.createdAt),
      l10n.aiHistoryUpdated: time(entry.updatedAt),
    };
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.aiHistoryDetails),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_title(entry), style: theme.textTheme.titleMedium),
            for (final field in fields.entries) ...[
              const SizedBox(height: 12),
              Text(field.key,
                  style: theme.textTheme.labelLarge
                      ?.copyWith(color: theme.colorScheme.primary)),
              SelectableText(field.value),
            ],
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l10n.commonConfirm)),
        ],
      ),
    );
  }

  Future<void> _act(_Action action, AiChatHistoryEntry entry) async {
    final l10n = L10n.of(context);
    final history = ref.read(aiHistoryProvider.notifier);
    try {
      switch (action) {
        case _Action.pin:
          await history.setPinned(entry.id, !entry.pinned);
        case _Action.archive:
          await history.setArchived(entry.id, !entry.archived);
        case _Action.details:
          await _showDetails(entry);
        case _Action.tags:
          var tags = entry.tags.join(', ');
          final result = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(l10n.aiHistoryEditTags),
              scrollable: true,
              content: TextFormField(
                initialValue: tags,
                onChanged: (value) => tags = value,
                autofocus: true,
                maxLines: 3,
                minLines: 1,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  helperText: l10n.aiHistoryTagHint,
                  helperMaxLines: 5,
                ),
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(l10n.commonCancel)),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, tags),
                    child: Text(l10n.commonSave)),
              ],
            ),
          );
          if (mounted && result != null) {
            await history.setTags(entry.id, [result]);
          }
        case _Action.rename:
          var title = _title(entry);
          final result = await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(l10n.aiHistoryRename),
              content: TextFormField(
                initialValue: title,
                onChanged: (value) => title = value,
                autofocus: true,
                maxLength: 80,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  helperText: l10n.aiHistoryResetTitle,
                  helperMaxLines: 2,
                ),
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(l10n.commonCancel)),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, title.trim()),
                    child: Text(l10n.commonSave)),
              ],
            ),
          );
          if (mounted && result != null) await history.rename(entry.id, result);
        case _Action.generate:
          final chat = ref.read(aiChatProvider.notifier);
          final target = ConversationTitle.target(entry);
          if (target == null) {
            await showAiScenarioIssue(context, AiScenario.title,
                route: getAiRoute(AiScenario.title) ??
                    AiRoute(providerId: entry.serviceId, model: entry.model));
            return;
          }
          final destination =
              '${target.title} · ${target.model} · ${Uri.tryParse(target.url)?.host ?? ''}';
          if (!await _confirm(l10n.aiHistoryGenerate,
              '$destination\n\n${l10n.aiTitleExcerpt}')) {
            return;
          }
          setState(() => _generating.add(entry.id));
          try {
            final success =
                await chat.generateTitle(entry, expectedProvider: target);
            if (!success && mounted) AnxToast.show(l10n.commonFailed);
          } finally {
            if (mounted) setState(() => _generating.remove(entry.id));
          }
        case _Action.copy:
          await Clipboard.setData(
              ClipboardData(text: formatHistoryEntryAsMarkdown(entry)));
          if (mounted) AnxToast.show(l10n.notesPageCopied);
        case _Action.export:
          final bytes = utf8.encode(formatHistoryEntryAsMarkdown(entry));
          final mobile = Platform.isAndroid || Platform.isIOS;
          final path = await FilePicker.platform.saveFile(
            fileName: 'chat-${entry.createdAt}.md',
            bytes: mobile ? bytes : null,
          );
          if (path == null) return;
          if (!mobile) await File(path).writeAsBytes(bytes);
          if (mounted) AnxToast.show(l10n.commonSaved);
        case _Action.delete:
          await _delete([entry],
              title: l10n.aiHistoryDeleteOne, body: _title(entry));
      }
    } catch (_) {
      if (mounted) AnxToast.show(l10n.commonFailed);
    }
  }
}
