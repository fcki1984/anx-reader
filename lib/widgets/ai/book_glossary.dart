import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show ReadingRecord;
import 'package:flutter/material.dart';

Future<void> showBookGlossary(BuildContext context, Book book,
        {String? term}) =>
    showDialog<void>(
      context: context,
      builder: (_) => _BookGlossary(book, term?.trim() ?? ''),
    );

class _BookGlossary extends StatefulWidget {
  const _BookGlossary(this.book, this.term);
  final Book book;
  final String term;

  @override
  State<_BookGlossary> createState() => _BookGlossaryState();
}

class _BookGlossaryState extends State<_BookGlossary> {
  late final _bookKey = glossaryBookKey(widget.book);
  final _to = Prefs().fullTextTranslateTo;
  late String? _saved = Prefs().bookGlossary(_bookKey, _to);
  late var _entries = decodeBookGlossary(_saved);
  bool _stale = false;
  final _source = TextEditingController();
  final _target = TextEditingController();
  String? _editing;
  bool _directEdit = false;
  bool _saving = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _directEdit = widget.term.isNotEmpty || _entries.isEmpty;
    if (_directEdit) _edit(widget.term);
  }

  void _edit(String term) {
    _editing = term;
    _source.text = term;
    _target.text = _entries[term] ?? '';
  }

  @override
  void dispose() {
    _source.dispose();
    _target.dispose();
    super.dispose();
  }

  Future<void> _save(Map<String, String> updated) async {
    if (Prefs().bookGlossary(_bookKey, _to) != _saved) {
      setState(() => _stale = true);
      return;
    }
    setState(() => _saving = true);
    var success = false;
    try {
      success = await Prefs().saveBookGlossary(_bookKey, _to, updated);
    } catch (_) {
      // Keep the draft available so the user can retry a failed write.
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _failed = !success;
      if (success) {
        _directEdit = false;
        _saved = Prefs().bookGlossary(_bookKey, _to);
        _entries = updated;
        _editing = null;
      }
    });
  }

  Future<void> _delete(String term) async {
    final l10n = L10n.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.commonDelete),
        content: Text('$term → ${_entries[term]}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) await _save({..._entries}..remove(term));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final source = _source.text.trim();
    final target = _target.text.trim();
    final duplicate = _entries.containsKey(source) && source != _editing;
    return AlertDialog(
      scrollable: true,
      title: Text('${l10n.bookGlossary} · ${_to.getNative(context)}'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.book.title,
                maxLines: 2, overflow: TextOverflow.ellipsis),
            Text(
                ReadingData.enabled.contains(ReadingData.glossaries) &&
                        ReadingRecord.isGlossaryBook(_bookKey) &&
                        ReadingRecord.glossaryLanguages.contains(_to.code)
                    ? l10n.bookGlossarySharedTip
                    : l10n.bookGlossaryTip,
                style: Theme.of(context).textTheme.bodySmall),
            if (_failed || _stale)
              Text(_stale ? l10n.bookGlossaryStale : l10n.commonFailed,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
            if (_editing != null) ...[
              TextField(
                controller: _source,
                enabled: !_saving,
                textInputAction: TextInputAction.next,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: l10n.bookGlossarySource,
                  errorText: duplicate ? l10n.bookGlossaryDuplicate : null,
                  errorMaxLines: 3,
                ),
              ),
              TextField(
                controller: _target,
                enabled: !_saving,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(labelText: l10n.bookGlossaryTarget),
              ),
            ] else
              for (final entry in _entries.entries)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(entry.key),
                  subtitle: Text(entry.value),
                  onTap:
                      _saving ? null : () => setState(() => _edit(entry.key)),
                  trailing: IconButton(
                    tooltip: l10n.commonDelete,
                    onPressed: _saving ? null : () => _delete(entry.key),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ),
          ],
        ),
      ),
      actions: [
        if (_editing != null) ...[
          TextButton(
            onPressed: _saving
                ? null
                : () {
                    if (_directEdit) {
                      Navigator.pop(context);
                    } else {
                      setState(() => _editing = null);
                    }
                  },
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: _saving || duplicate || source.isEmpty || target.isEmpty
                ? null
                : () => _save({
                      for (final e in _entries.entries)
                        if (e.key != _editing) e.key: e.value,
                      source: target,
                    }),
            child: Text(l10n.commonSave),
          ),
        ] else ...[
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: Text(l10n.commonOk),
          ),
          FilledButton(
            onPressed: _saving ? null : () => setState(() => _edit('')),
            child: Text(l10n.bookGlossaryAdd),
          ),
        ],
      ],
    );
  }
}
