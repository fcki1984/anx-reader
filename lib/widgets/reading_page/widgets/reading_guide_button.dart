import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/reading_guide.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';

class ReadingGuideButton extends StatelessWidget {
  const ReadingGuideButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: TextButton.icon(
        onPressed: onPressed,
        icon: const Icon(Icons.explore_outlined, size: 20),
        label: Text(L10n.of(context).aiReadingGuide),
      ),
    );
  }
}

Future<void> showReadingGuide(
  BuildContext context,
  Book book,
  List<TocItem> toc, {
  ReadingGuideService? service,
}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      enableDrag: false,
      clipBehavior: Clip.antiAlias,
      builder: (_) => ReaderPanel(
        initial: .62,
        child: _ReadingGuide(
          book: book,
          toc: toc,
          service: service ?? ReadingGuideService.instance,
        ),
      ),
    );

class _ReadingGuide extends StatefulWidget {
  const _ReadingGuide(
      {required this.book, required this.toc, required this.service});

  final Book book;
  final List<TocItem> toc;
  final ReadingGuideService service;

  @override
  State<_ReadingGuide> createState() => _ReadingGuideState();
}

class _ReadingGuideState extends State<_ReadingGuide> {
  String? _guide;
  Object? _error;
  bool _busy = false;
  bool _askConsent = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool refresh = false}) async {
    if (refresh) {
      setState(() {
        _error = null;
        _busy = true;
        _askConsent = false;
      });
    }
    try {
      if (!refresh) {
        _guide = await widget.service.read(widget.book);
        if (!mounted ||
            (_guide != null && !widget.service.isGenerating(widget.book))) {
          return;
        }
      }
      if (EnvVar.isAppStore &&
          Prefs().shouldShowHint(HintKey.aiDataSharingConsent)) {
        _askConsent = true;
        return;
      }
      if (!refresh) setState(() => _busy = true);
      _guide = await widget.service.generate(widget.book, widget.toc,
          Localizations.localeOf(context).toLanguageTag());
    } catch (error) {
      _error = error;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    return Column(children: [
      ListTile(
        title: Text(l.aiReadingGuide, style: theme.textTheme.titleLarge),
        subtitle: Text(widget.book.title,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: const CloseButton(),
      ),
      if (_busy) const LinearProgressIndicator(),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 18),
          children: [
            if (_busy) Text(l.aiReadingGuideGenerating),
            if (_askConsent) ...[
              Text(l.aiDataSharingContent),
              FilledButton(
                onPressed: () {
                  Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
                  _load(refresh: true);
                },
                child: Text(l.aiDataSharingAgree),
              ),
            ],
            if (_error != null)
              Text(
                switch (_error) {
                  NoBookText() => l.aiReadingGuideNoText,
                  AiContextTooLong() => l.aiContextTooLong,
                  _ => l.aiReadingGuideFailed,
                },
                style: TextStyle(color: theme.colorScheme.error),
              ),
            if (_guide != null) ...[
              const SizedBox(height: 8),
              SelectableText(_guide!,
                  style: theme.textTheme.bodyLarge?.copyWith(height: 1.65)),
              const Divider(height: 24),
              Text(l.aiReadingGuideSaved, style: theme.textTheme.bodySmall),
            ],
            if (!_busy && !_askConsent && (_guide != null || _error != null))
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  onPressed: () => _load(refresh: true),
                  icon: const Icon(Icons.refresh),
                  label: Text(_error == null ? l.aiRegenerate : l.commonRetry),
                ),
              ),
          ],
        ),
      ),
    ]);
  }
}
