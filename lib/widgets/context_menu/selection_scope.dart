import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';

typedef RangeResolver = Future<Map?> Function(String cfi, String operation);

/// Keep the manual selection as the origin of word/sentence/paragraph.
class ReadingSelection {
  ReadingSelection(this.quote, this.resolve,
      {this.contextText,
      this.bounds,
      this.scope,
      this.previous,
      this.anchors = const {}});

  final AiReadingQuoteContext quote;
  final RangeResolver resolve;
  final String? contextText;
  final String? scope;
  final Rect? bounds;
  final ReadingSelection? previous;
  final Set<String> anchors;
  late final String origin = previous?.origin ?? quote.cfi!;

  Future<ReadingSelection?> change(String action) async {
    final undo = action == 'restore';
    final base = undo
        ? previous?.quote.cfi
        : action == 'previous'
            ? quote.cfi
            : origin;
    if (base == null) return null;
    final value = await resolve(base, action);
    if (value == null) return null;
    final pos = value['pos'];
    final cfi = value['cfi'] as String;
    final text = value['text'] as String;
    if (text.isEmpty || cfi.isEmpty) return null;
    return ReadingSelection(
      quote.copyWith(
          cfi: cfi, selectedText: undo ? previous!.quote.selectedText : text),
      resolve,
      bounds: pos is Map
          ? Rect.fromLTRB(
              (pos['left'] as num).toDouble(),
              (pos['top'] as num).toDouble(),
              (pos['right'] as num).toDouble(),
              (pos['bottom'] as num).toDouble())
          : null,
      contextText:
          undo ? previous!.contextText : value['contextText'] as String?,
      scope: undo ? previous!.scope : action,
      previous: undo ? previous!.previous : this,
      anchors: {cfi, ...?(value['anchors'] as List?)?.whereType<String>()},
    );
  }
}

class SelectionScopeBar extends StatefulWidget {
  const SelectionScopeBar(
      {super.key,
      required this.value,
      required this.onChanged,
      this.axis = Axis.horizontal,
      this.onBusy});
  final ReadingSelection value;
  final ValueChanged<ReadingSelection> onChanged;
  final ValueChanged<bool>? onBusy;
  final Axis axis;

  @override
  State<SelectionScopeBar> createState() => _SelectionScopeBarState();
}

class _SelectionScopeBarState extends State<SelectionScopeBar> {
  bool busy = false;

  Future<void> change(String action) async {
    if (busy) return;
    busy = true;
    widget.onBusy?.call(true);
    try {
      final result = await widget.value.change(action);
      if (!mounted) return;
      if (result != null) {
        widget.onChanged(result);
      } else {
        AnxToast.show(L10n.of(context).selectionUnavailable);
      }
    } catch (_) {
      if (mounted) AnxToast.show(L10n.of(context).selectionUnavailable);
    } finally {
      busy = false;
      if (mounted) widget.onBusy?.call(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return Material(
        color: Colors.transparent,
        child: SingleChildScrollView(
            scrollDirection: widget.axis,
            child: Flex(
                direction: widget.axis,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final entry in {
                    'word': l.selectionWord,
                    'sentence': l.selectionSentence,
                    'paragraph': l.selectionParagraph,
                    'previous': l.selectionAddPrevious,
                  }.entries)
                    Semantics(
                        selected: widget.value.scope == entry.key,
                        child: TextButton(
                            style: TextButton.styleFrom(
                                backgroundColor: widget.value.scope == entry.key
                                    ? colors.primary
                                    : null,
                                foregroundColor: widget.value.scope == entry.key
                                    ? colors.onPrimary
                                    : colors.onSurface,
                                minimumSize: const Size(46, 40),
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                tapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap),
                            onPressed: () => change(entry.key),
                            child: Text(entry.value))),
                  IconButton(
                      tooltip: l.selectionUndo,
                      icon: const Icon(Icons.undo_rounded),
                      onPressed: widget.value.previous == null
                          ? null
                          : () => change('restore')),
                ])));
  }
}
