import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_study_card.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/tool_tile_base.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class StudyCardsStepTile extends StatefulWidget {
  const StudyCardsStepTile({super.key, required this.step});

  final ParsedToolStep step;

  @override
  State<StudyCardsStepTile> createState() => _StudyCardsStepTileState();
}

class _StudyCardsStepTileState extends State<StudyCardsStepTile> {
  AiStudyDeck? _deck;
  String? _error;
  @override
  void initState() {
    super.initState();
    _parseDeck();
  }

  @override
  void didUpdateWidget(covariant StudyCardsStepTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.step.output != oldWidget.step.output) {
      _parseDeck();
    }
  }

  void _parseDeck() {
    final output = widget.step.output;
    if (output == null || output.trim().isEmpty) {
      setState(() {
        _deck = null;
        _error = null;
      });
      return;
    }

    try {
      final decoded = jsonDecode(output);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Study cards output is not JSON');
      }
      final data = decoded['data'] is Map
          ? Map<String, dynamic>.from(decoded['data'] as Map)
          : decoded;
      final deck = AiStudyDeck.fromJson(data);
      if (deck.cards.isEmpty) {
        throw const FormatException('No study cards found');
      }
      setState(() {
        _deck = deck;
        _error = null;
      });
    } catch (e) {
      setState(() {
        _deck = null;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final statusColor =
        ToolTileBase.statusColorFor(context, widget.step.status);

    return ToolTileBase(
      title: _deck?.title ?? l10n.aiToolStudyCardsName,
      leadingIcon: Icons.style_outlined,
      statusColor: statusColor,
      initiallyExpanded: true,
      contentBuilder: (context) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final theme = Theme.of(context);

    if (_error != null) {
      return Text(_error!, style: theme.textTheme.bodySmall);
    }
    final deck = _deck;
    if (deck == null || deck.cards.isEmpty) {
      return const LinearProgressIndicator();
    }

    return StudyCardDeck(key: ObjectKey(deck), deck: deck);
  }
}

/// Shared controls for saved tool output and inline question lists.
class StudyCardDeck extends StatefulWidget {
  const StudyCardDeck({
    super.key,
    required this.deck,
    this.sources,
    this.fontSize,
  });

  final AiStudyDeck deck;
  final Widget Function(String)? sources;
  final double? fontSize;

  @override
  State<StudyCardDeck> createState() => _StudyCardDeckState();
}

class _StudyCardDeckState extends State<StudyCardDeck> {
  int _currentIndex = 0;
  final Set<int> _revealed = <int>{};
  final Set<int> _showHint = <int>{};
  final Map<int, int> _selectedOptions = <int, int>{};
  final Set<int> _mastered = <int>{};

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final deck = widget.deck;
    final total = deck.cards.length;
    final card = deck.cards[_currentIndex];
    final isRevealed = _revealed.contains(_currentIndex);
    final isMastered = _mastered.contains(_currentIndex);
    final selectedOption = _selectedOptions[_currentIndex];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '${_currentIndex + 1} / $total',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: total == 0 ? 0 : _mastered.length / total,
                  minHeight: 6,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
                child: Text(
              '${_mastered.length}/$total ${l10n.aiStudyCardsMastered}',
              style: theme.textTheme.labelSmall,
            )),
          ],
        ),
        const SizedBox(height: 10),
        FilledContainer(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          radius: 12,
          color: theme.colorScheme.surfaceContainerHighest,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (card.tag != null && card.tag!.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Chip(
                    label: Text(
                      card.tag!,
                      style: theme.textTheme.labelSmall,
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              Text(
                card.question,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: widget.fontSize,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (widget.sources != null) widget.sources!(card.question),
              if (card.isMultipleChoice) ...[
                const SizedBox(height: 10),
                for (var i = 0; i < card.options.length; i++)
                  _buildOptionTile(
                    context,
                    index: i,
                    text: card.options[i],
                    selectedIndex: selectedOption,
                    correctIndex: card.correctOptionIndex!,
                  ),
              ],
              if (card.hint != null && card.hint!.isNotEmpty) ...[
                const SizedBox(height: 6),
                if (_showHint.contains(_currentIndex))
                  Text(
                    '${l10n.aiStudyCardsHint}: ${card.hint!}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.secondary,
                    ),
                  )
                else
                  TextButton.icon(
                    onPressed: () =>
                        setState(() => _showHint.add(_currentIndex)),
                    icon: const Icon(Icons.tips_and_updates_outlined, size: 15),
                    label: Text(l10n.aiStudyCardsHint),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                    ),
                  ),
              ],
              if (isRevealed) ...[
                const Divider(height: 20),
                Text(
                  card.answer,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(fontSize: widget.fontSize),
                ),
                if (widget.sources != null) widget.sources!(card.answer),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  OutlinedButton(
                    onPressed: () {
                      setState(() {
                        if (isRevealed) {
                          _revealed.remove(_currentIndex);
                        } else {
                          _revealed.add(_currentIndex);
                        }
                      });
                    },
                    child: Text(
                      isRevealed
                          ? l10n.aiStudyCardsHideAnswer
                          : l10n.aiStudyCardsShowAnswer,
                    ),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () {
                      setState(() {
                        if (isMastered) {
                          _mastered.remove(_currentIndex);
                        } else {
                          _mastered.add(_currentIndex);
                          if (_currentIndex < total - 1) {
                            _currentIndex++;
                          }
                        }
                      });
                    },
                    icon: Icon(
                      isMastered
                          ? Icons.replay_outlined
                          : Icons.check_circle_outline,
                      size: 16,
                    ),
                    label: Text(
                      isMastered
                          ? l10n.aiStudyCardsReviewLater
                          : l10n.aiStudyCardsMastered,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            IconButton(
              icon: const Icon(Icons.chevron_left),
              onPressed: _currentIndex > 0
                  ? () => setState(() => _currentIndex--)
                  : null,
            ),
            IconButton(
              icon: const Icon(Icons.chevron_right),
              onPressed: _currentIndex < total - 1
                  ? () => setState(() => _currentIndex++)
                  : null,
            ),
            TextButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: deck.toMarkdown()));
                AnxToast.show(l10n.notesPageCopied);
              },
              icon: const Icon(Icons.description_outlined, size: 16),
              label: Text(l10n.aiStudyCardsCopyMarkdown),
            ),
            TextButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: deck.toAnkiCsv()));
                AnxToast.show(l10n.notesPageCopied);
              },
              icon: const Icon(Icons.table_chart_outlined, size: 16),
              label: Text(l10n.aiStudyCardsExportAnki),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildOptionTile(
    BuildContext context, {
    required int index,
    required String text,
    required int? selectedIndex,
    required int correctIndex,
  }) {
    final theme = Theme.of(context);
    final letter = String.fromCharCode(65 + index);
    final hasAnswered = selectedIndex != null;
    final isSelected = selectedIndex == index;
    final isCorrect = index == correctIndex;

    Color? bgColor;
    Color? borderColor;
    if (hasAnswered) {
      if (isCorrect) {
        bgColor = Colors.green.withValues(alpha: 0.16);
        borderColor = Colors.green;
      } else if (isSelected) {
        bgColor = Colors.red.withValues(alpha: 0.14);
        borderColor = Colors.red;
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () {
          setState(() {
            _selectedOptions[_currentIndex] = index;
            _revealed.add(_currentIndex);
            if (isCorrect) {
              _mastered.add(_currentIndex);
            }
          });
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: bgColor ?? theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: borderColor ?? theme.colorScheme.outlineVariant,
            ),
          ),
          child: Row(
            children: [
              Text(
                '$letter.',
                style: theme.textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
              if (hasAnswered && isCorrect)
                const Icon(Icons.check_circle, size: 16, color: Colors.green)
              else if (hasAnswered && isSelected && !isCorrect)
                const Icon(Icons.cancel, size: 16, color: Colors.red),
            ],
          ),
        ),
      ),
    );
  }
}
