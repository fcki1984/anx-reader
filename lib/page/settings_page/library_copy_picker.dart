import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/library_copy.dart';
import 'package:flutter/material.dart';

String _size(int bytes) => bytes < 1024 * 1024
    ? '${(bytes / 1024).ceil()} KB'
    : '${(bytes / 1048576).toStringAsFixed(1)} MB';

class LibraryCopyPicker extends StatefulWidget {
  const LibraryCopyPicker(
      {super.key, required this.items, required this.destination});
  final List<BookCopyItem> items;
  final String destination;
  @override
  State<LibraryCopyPicker> createState() => _LibraryCopyPickerState();
}

class _LibraryCopyPickerState extends State<LibraryCopyPicker> {
  final selection = <String>{};
  var search = '';
  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final selected =
        widget.items.where((e) => selection.contains(e.book.bookKey)).toList();
    final bytes = selected.fold<int>(0, (n, item) => n + item.bytes);
    final visible = widget.items
        .where((item) => '${item.book.title} ${item.book.author}'
            .toLowerCase()
            .contains(search))
        .toList();
    Future<void> confirm() async {
      final agreed = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
                title: Text(t.cloudCopyReview),
                scrollable: true,
                content: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.destination,
                          style: theme.textTheme.titleSmall),
                      const SizedBox(height: 8),
                      Text(
                          '${t.cloudBooks} · ${selected.length}   ${_size(bytes)}'),
                      const Divider(),
                      for (final item in selected)
                        Text(
                            '${item.book.title} · ${syncFileName(item.book.filePath)}'),
                      const Divider(),
                      Text(t.cloudCopyScope),
                    ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: Text(t.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: Text(t.cloudCopyConfirm,
                          textAlign: TextAlign.center)),
                ],
              ));
      if (agreed == true && context.mounted) {
        Navigator.pop(context, Set<String>.of(selection));
      }
    }

    return Scaffold(
      appBar: AppBar(title: Text(t.cloudChoose), leading: const CloseButton()),
      body: SafeArea(
          child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(children: [
                  Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
                      child: TextField(
                        onChanged: (s) =>
                            setState(() => search = s.trim().toLowerCase()),
                        decoration: InputDecoration(
                            prefixIcon: const Icon(Icons.search),
                            hintText: t.cloudCopyFind,
                            border: const OutlineInputBorder(),
                            isDense: true),
                      )),
                  Expanded(
                      child: visible.isEmpty
                          ? Center(child: Text(t.cloudCopyEmpty))
                          : ListView.separated(
                              key: ValueKey(search),
                              itemCount: visible.length,
                              separatorBuilder: (_, __) => const Divider(
                                  height: 1, indent: 16, endIndent: 16),
                              itemBuilder: (context, index) {
                                final item = visible[index], book = item.book;
                                final label = switch (item.status) {
                                  CopyStatus.available => '',
                                  CopyStatus.sameTitle => t.cloudCopySameTitle,
                                  CopyStatus.duplicate => t.cloudCopyDuplicate,
                                  CopyStatus.deleted => t.cloudCopyDeleted,
                                  CopyStatus.unavailable => t.cloudCopyMissing,
                                };
                                final checked =
                                    selection.contains(book.bookKey);
                                return CheckboxListTile(
                                    value: checked,
                                    selected: checked,
                                    selectedTileColor: theme
                                        .colorScheme.primaryContainer
                                        .withValues(alpha: .34),
                                    title: Text(book.title,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis),
                                    subtitle: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (book.author.isNotEmpty)
                                            Text(book.author,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis),
                                          if (item.available)
                                            Text(
                                                '${syncFileName(book.filePath)} · ${_size(item.bytes)}',
                                                maxLines: 2,
                                                overflow:
                                                    TextOverflow.ellipsis),
                                          if (item.notes > 0)
                                            Text(
                                                '${t.cloudCopyNotes} · ${item.notes}'),
                                          if (label.isNotEmpty)
                                            Text(label,
                                                style: TextStyle(
                                                    color: theme.colorScheme
                                                        .onSurfaceVariant,
                                                    fontWeight:
                                                        FontWeight.w600)),
                                        ]),
                                    onChanged: !item.available
                                        ? null
                                        : (v) => setState(() {
                                              if (v == true) {
                                                selection.add(book.bookKey);
                                              } else {
                                                selection.remove(book.bookKey);
                                              }
                                            }));
                              })),
                  if (MediaQuery.viewInsetsOf(context).bottom == 0)
                    Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(widget.destination,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelLarge,
                                  textAlign: TextAlign.center),
                              const SizedBox(height: 6),
                              FilledButton(
                                  onPressed: selected.isEmpty ? null : confirm,
                                  child: Text(
                                      '${t.cloudCopyReview} · ${selection.length} · ${_size(bytes)}',
                                      textAlign: TextAlign.center)),
                            ])),
                ]),
              ))),
    );
  }
}
