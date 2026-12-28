import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/translate.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/page/settings_page/translation_template.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/book_glossary.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

/// Both controls are visible even on small screens. No long press required.
class ReaderTranslationButton extends StatelessWidget {
  const ReaderTranslationButton(
      {super.key,
      this.quickRow = false,
      required this.book,
      required this.session,
      required this.onChanged});
  final bool quickRow;
  final Book book;
  final EpubTranslationSession session;
  final void Function({bool resetCache}) onChanged;

  String action(L10n l) => session.running
      ? l.readerTranslatePause
      : session.canContinue
          ? l.readerTranslateContinue
          : l.readerTranslateStart;

  static String label(L10n l, EpubTranslationSession session) =>
      modes(l)[session.preferred]!;

  static Map<TranslationModeEnum, String> modes(L10n l) => {
        TranslationModeEnum.bilingual: l.bilingual,
        TranslationModeEnum.sentence: l.sentenceBilingual,
        TranslationModeEnum.translationOnly: l.translationOnly,
        TranslationModeEnum.parallel: l.parallelBilingual,
      };

  bool checkTarget(BuildContext context) {
    if (!session.isAi) return true;
    if (aiScenarioIssue(
            L10n.of(context), loadAiProviders(), AiScenario.translate) ==
        null) {
      return true;
    }
    showAiScenarioIssue(context, AiScenario.translate);
    return false;
  }

  bool toggle(BuildContext context) {
    if (!session.running && !checkTarget(context)) return false;
    final resetCache = session.cachedOnly;
    session.toggle();
    onChanged(resetCache: resetCache);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final selected = session.active;
    final size = MediaQuery.sizeOf(context);
    final stacked = session.preferred == TranslationModeEnum.parallel &&
        session.stacked &&
        !(size.width >= 600 && (size.width > size.height || size.width >= 800));
    final label =
        stacked ? l.parallelStackedShort : modes(l)[session.preferred]!;
    if (quickRow) {
      return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(children: [
            Expanded(
                child: TextButton.icon(
                    key: const ValueKey('reader-translate'),
                    icon: Icon(
                        session.running
                            ? Icons.pause_circle_outline
                            : Icons.translate,
                        size: 20),
                    label: Text(action(l),
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    onPressed: () => toggle(context))),
            const SizedBox(height: 24, child: VerticalDivider()),
            Expanded(
                child: TextButton(
                    key: const ValueKey('reader-translate-options'),
                    onPressed: () => showOptions(context),
                    child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(
                              child: Text(label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis)),
                          const Icon(Icons.expand_more, size: 19),
                        ]))),
          ]));
    }
    return Row(mainAxisSize: MainAxisSize.min, children: [
      IconButton(
        key: const ValueKey('reader-translate'),
        tooltip: '${action(l)} · $label',
        color: selected ? colors.onPrimaryContainer : colors.onSurface,
        style: selected
            ? IconButton.styleFrom(backgroundColor: colors.primaryContainer)
            : null,
        onPressed: () => toggle(context),
        icon: Icon(
            session.cachedOnly ? Icons.offline_pin_outlined : Icons.translate),
      ),
      IconButton(
        key: const ValueKey('reader-translate-options'),
        tooltip: '${l.translationMode} · $label',
        icon: const Icon(Icons.expand_more),
        onPressed: () => showOptions(context),
      ),
    ]);
  }

  Future<void> showOptions(BuildContext context) async {
    final l = L10n.of(context);
    await showReaderSheet<void>(
      context: context,
      sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      useSafeArea: true,
      isScrollControlled: true,
      enableDrag: false,
      constraints: const BoxConstraints(maxWidth: 680),
      builder: (sheet) => PointerInterceptor(
          child: ReaderPanel(
              initial: .56,
              minimumHeight: 370,
              isTool: true,
              child: StatefulBuilder(
                builder: (context, redraw) {
                  void refresh({bool resetCache = false}) {
                    if (!context.mounted) return;
                    onChanged(resetCache: resetCache);
                    redraw(() {});
                  }

                  final prefs = Prefs();
                  final target = session.isAi
                      ? resolveAiProvider(
                          loadAiProviders(), AiScenario.translate)
                      : null;
                  final title = Theme.of(context).textTheme.titleMedium;
                  final service = session.isCloud
                      ? CloudTranslateProvider(prefs.fullTextTranslateService,
                              fullText: true)
                          .getLabel(context)
                      : prefs.fullTextTranslateService.getLabel(context);
                  final language = prefs.fullTextTranslateTo.getNative(context);
                  final description = target == null
                      ? '$service · $language'
                      : '${target.title} · ${target.model} · $language';
                  return Column(children: [
                    Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: Row(children: [
                          Expanded(
                              child: Text(l.readerTranslateBook,
                                  style:
                                      Theme.of(context).textTheme.titleLarge)),
                          CloseButton(onPressed: () => Navigator.pop(context)),
                        ])),
                    Expanded(
                        child: ListView(
                            padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
                            children: [
                          Text(description),
                          const SizedBox(height: 12),
                          Wrap(spacing: 8, children: [
                            for (final entry in modes(l).entries)
                              ChoiceChip(
                                  label: Text(entry.value),
                                  selected: session.preferred == entry.key,
                                  onSelected: (selected) {
                                    if (!selected) return;
                                    session.choose(entry.key);
                                    refresh();
                                  }),
                          ]),
                          if (session.preferred ==
                              TranslationModeEnum.parallel) ...[
                            if (!session.stacked)
                              Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(l.parallelBilingualHint,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall)),
                            SwitchListTile.adaptive(
                              key: const ValueKey('reader-stacked'),
                              contentPadding: EdgeInsets.zero,
                              title: Text(l.parallelStacked),
                              subtitle: Text(l.parallelStackedHint),
                              value: session.stacked,
                              onChanged: (enabled) async {
                                if (enabled && session.running) {
                                  final yes = await showDialog<bool>(
                                      context: context,
                                      builder: (ctx) => AlertDialog(
                                              scrollable: true,
                                              title: Text(l.parallelStacked),
                                              content:
                                                  Text(l.parallelStackedHint),
                                              actions: [
                                                TextButton(
                                                    onPressed: () =>
                                                        Navigator.pop(
                                                            ctx, false),
                                                    child:
                                                        Text(l.commonCancel)),
                                                FilledButton(
                                                    onPressed: () =>
                                                        Navigator.pop(
                                                            ctx, true),
                                                    child:
                                                        Text(l.commonConfirm))
                                              ]));
                                  if (!context.mounted || yes != true) return;
                                }
                                session.setStacked(enabled);
                                refresh();
                              },
                            ),
                          ],
                          const SizedBox(height: 8),
                          FilledButton.icon(
                              icon: Icon(session.running
                                  ? Icons.pause
                                  : Icons.translate),
                              label: Text(action(l)),
                              onPressed: () {
                                if (toggle(context)) Navigator.pop(context);
                              }),
                          if (session.cachedOnly)
                            TextButton(
                                onPressed: () {
                                  session.mode = TranslationModeEnum.off;
                                  refresh();
                                },
                                child: Text(l.readerTranslateHide)),
                          if (session.isAi) ...[
                            const Divider(height: 24),
                            Text(l.readerTranslateReopen, style: title),
                            for (final entry in {
                              TranslationResume.manual: l.readerTranslateManual,
                              TranslationResume.cached: l.readerTranslateCached,
                              TranslationResume.automatic:
                                  l.readerTranslateAuto,
                            }.entries)
                              ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  leading: Icon(entry.key == session.resume
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_off),
                                  selected: entry.key == session.resume,
                                  title: Text(entry.value),
                                  onTap: () async {
                                    if (entry.key == session.resume) return;
                                    if (entry.key ==
                                        TranslationResume.automatic) {
                                      if (!checkTarget(context)) return;
                                      final host =
                                          Uri.tryParse(target!.url)?.host ?? '';
                                      final confirmed = await showDialog<bool>(
                                          context: context,
                                          builder: (c) => AlertDialog(
                                                  title: Text(
                                                      l.readerTranslateAuto),
                                                  scrollable: true,
                                                  content: Text(
                                                      '${book.title}\n\n${l.readerTranslateConsent}\n\n$description\n$host'),
                                                  actions: [
                                                    TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                                c, false),
                                                        child: Text(
                                                            l.commonCancel)),
                                                    FilledButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                                c, true),
                                                        child: Text(
                                                            l.commonConfirm)),
                                                  ]));
                                      if (confirmed != true || !context.mounted)
                                        return;
                                    }
                                    session.setResume(entry.key);
                                    refresh();
                                  }),
                            Text(l.readerTranslateLocal,
                                style: Theme.of(context).textTheme.bodySmall),
                          ],
                          const Divider(height: 24),
                          if (EnvVar.enableAIFeature)
                            ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.menu_book_outlined),
                                title: Text(l.bookGlossary),
                                onTap: () async {
                                  await showBookGlossary(context, book);
                                  refresh();
                                }),
                          if (EnvVar.enableAIFeature && session.isAi)
                            ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.translate),
                                title: Text(l.translationTemplate),
                                onTap: () async {
                                  final saved =
                                      await showTranslationTemplate(context);
                                  if (!context.mounted || saved != true) return;
                                  refresh(
                                      resetCache: session.refreshSettings());
                                }),
                          ExpansionTile(
                              tilePadding: EdgeInsets.zero,
                              title: Text(l.readerTranslateService),
                              children: [
                                FullTextTranslationConfig(setState: () {
                                  session.refreshSettings();
                                  refresh();
                                })
                              ]),
                          ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.restore),
                              title: Text(l.readerTranslateReset),
                              onTap: () async {
                                await session.reset();
                                refresh();
                              }),
                          ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: const Icon(Icons.delete_outline),
                              title: Text(l.readerTranslateClear),
                              onTap: () async {
                                final confirmed = await showDialog<bool>(
                                    context: context,
                                    builder: (c) => AlertDialog(
                                            title: Text(l.readerTranslateClear),
                                            content: Text(book.title),
                                            actions: [
                                              TextButton(
                                                  onPressed: () =>
                                                      Navigator.pop(c, false),
                                                  child: Text(l.commonCancel)),
                                              FilledButton(
                                                  onPressed: () =>
                                                      Navigator.pop(c, true),
                                                  child: Text(l.commonConfirm)),
                                            ]));
                                if (confirmed != true || !context.mounted)
                                  return;
                                try {
                                  await session.clearCache();
                                } catch (_) {
                                  AnxToast.show(l.commonFailed);
                                }
                                refresh(resetCache: true);
                              }),
                        ])),
                  ]);
                },
              ))),
    );
  }
}
