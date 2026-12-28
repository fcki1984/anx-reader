part of 'preference_sync.dart';

/// Both tabs render the same issues. Waiting for an on-demand download is
/// informational and must not turn a successful sync into a conflict.
class PreferenceSummary extends StatelessWidget {
  const PreferenceSummary({
    super.key,
    required this.issues,
    this.busy = false,
    this.expanded = false,
  });

  final List<PreferenceIssue> issues;
  final bool busy;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final waiting = issues.where((i) => i.waiting).length;
    final choices = issues.where((i) => i.conflict).length;
    final failed = issues.where((i) => i.failed).length;
    final blocked = issues.length - waiting - choices - failed;
    return ExpansionTile(
      key:
          PageStorageKey(('preference-summary', ReadingData.account, expanded)),
      initiallyExpanded: expanded,
      tilePadding: EdgeInsets.zero,
      leading: Icon(choices > 0
          ? Icons.difference_outlined
          : failed > 0
              ? Icons.error_outline
              : Icons.info_outline),
      title: Text(t.syncV2ReportSettings),
      subtitle: Text([
        if (waiting > 0) t.syncPrefWaiting(waiting),
        if (choices > 0) t.syncPrefChoices(choices),
        if (blocked > 0) t.syncPrefBlocked(blocked),
        if (failed > 0) t.syncPrefFailed(failed),
      ].join(' · ')),
      children: [
        for (final issue in issues) PreferenceReview(issue: issue, busy: busy),
      ],
    );
  }
}

String _title(PreferenceIssue issue, L10n t) {
  final matches = issue.book?.matches;
  if (matches == null || matches.isEmpty) {
    return preferenceFieldLabel(issue.field, t);
  }
  return matches.map((b) => b.title).toSet().join(' · ');
}

String _fieldValue(String field, Object value, L10n t) {
  final label = switch (field) {
    'reset' => t.cssRestoreDefault,
    'comic.width' => t.comicWidth,
    'comic.trim' => t.comicTrim,
    'comic.mode' || 'pdf.readingDirection' => t.pdfReadingDirection,
    'comic.layout' => t.uiLayout,
    'epub.mode' => t.translationMode,
    'epub.stacked' => t.parallelStackedShort,
    'pdf.viewMode' => t.pageTurningStyle,
    'pdf.colorMode' => t.readingPageTheme,
    'pdf.coverPageSeparate' => t.pdfShowCoverAlone,
    'pdf.marginCropMode' => t.pdfMarginCrop,
    'pdf.manualCropPercent' => t.readingPageLeftMargin,
    'pdf.rightCropPercent' => t.readingPageRightMargin,
    'pdf.columnOrder' => t.pdfColumnOrder,
    'pdf.reflowFontSize' || 'style.fontSize' => t.readingPageFontSize,
    'pdf.rotationQuarterTurns' => t.pdfRotatePage,
    'pdf.horizontalScrollLock' => t.pdfHorizontalScrollLock,
    'pdf.useOddEvenCrop' => t.pdfOddEvenCrop,
    'style.lineHeight' => t.readingPageLineSpacing,
    'style.paragraphSpacing' => t.readingPageParagraphSpacing,
    'style.fontWeight' => t.readingPageFontWeight,
    'style.letterSpacing' => t.readingPageLetterSpacing,
    'style.wordSpacing' => t.syncPrefWordSpacing,
    'style.sideMargin' => t.readingPageSideMargin,
    'style.topMargin' => t.readingPageTopMargin,
    'style.bottomMargin' => t.readingPageBottomMargin,
    'style.indent' => t.readingPageIndent,
    'style.maxColumnCount' => t.readingPageColumnCount,
    'style.columnThreshold' => t.readingPageColumnThreshold,
    'style.headingFontSize' => t.headingFontSize,
    'model' => t.settingsAiProviderModel,
    _ => '',
  };
  if (field == 'reset' || label.isEmpty) return label;
  final display = switch (value) {
    true => t.syncPrefOn,
    false => t.syncPrefOff,
    'ltr' => t.comicReadLtr,
    'rtl' => t.comicReadRtl,
    'strip' => t.comicReadStrip,
    'single' => t.comicSinglePage,
    'pair' => t.comicPairedPages,
    'split' => t.comicSplitSpreads,
    'parallel' => t.parallelBilingual,
    'sentence' => t.sentenceBilingual,
    'translation-only' => t.translationOnly,
    'bilingual' => t.bilingual,
    'verticalScroll' => t.scroll,
    'horizontalScroll' => t.slide,
    'facingPages' => t.readingPageDouble,
    'off' => t.pdfMarginCropOff,
    'auto' =>
      field == 'pdf.columnOrder' ? t.pdfColumnAuto : t.pdfMarginCropAuto,
    'manual' => t.pdfMarginCropManual,
    'original' =>
      field == 'pdf.columnOrder' ? t.pdfColumnOriginal : t.readingPageOriginal,
    'leftFirst' => t.pdfColumnLeft,
    'rightFirst' => t.pdfColumnRight,
    'sepia' => t.pdfColorSepia,
    'darkInvert' => t.settingsDarkMode,
    'followTheme' => t.settingsAppearanceTheme,
    num n when field.endsWith('CropPercent') => '${(n * 100).round()}%',
    num n when field == 'pdf.rotationQuarterTurns' => '${n * 90}°',
    num n when field == 'comic.width' => '$n%',
    _ => value.toString(),
  };
  return '$label $display';
}

String _details(PreferenceIssue issue, int index, L10n t) {
  if (issue.details.length <= index) return '';
  final details = issue.details[index];
  // Show just the changed fields when comparing large PDF/style objects.
  return [
    for (final e in details.entries)
      if (issue.details.length == 1 ||
          issue.details.any((other) => other[e.key] != e.value))
        _fieldValue(e.key, e.value, t),
  ].where((s) => s.isNotEmpty).join(' · ');
}

String _option(PreferenceIssue issue, int index, L10n t) {
  final label = issue.options[index];
  if (issue.details.length <= index) return label;
  final source =
      issue.localOptions.contains(index) ? t.syncReadingHere : 'Anx Cloud';
  final value = _details(issue, index, t);
  return ['$source · $label', if (value.isNotEmpty) value].join('\n');
}

class PreferenceReview extends ConsumerWidget {
  const PreferenceReview({super.key, required this.issue, required this.busy});
  final PreferenceIssue issue;
  final bool busy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = L10n.of(context);
    final book = issue.book;
    final title = preferenceGroupLabel(issue.group, t);
    final disabled = busy || ref.watch(cloudAuthRevokedProvider);
    final blockedComic = issue.waiting &&
        book!.matches.single.isComic &&
        !Prefs().syncComicFiles;
    final reason = switch (book?.reason) {
      BookReviewReason.waiting =>
        blockedComic ? t.syncComicFilesDisabled : t.syncPrefApplyAfterDownload,
      BookReviewReason.unavailable => t.bookCardAbsent,
      BookReviewReason.unknown => t.syncDirectoryUnknown,
      BookReviewReason.duplicate => t.syncPrefDuplicate,
      BookReviewReason.unverified => t.syncPrefUnverified,
      BookReviewReason.deleted => t.syncPrefDeleted,
      BookReviewReason.unmatched => t.syncPrefUnmatched,
      null when issue.failed => '${t.syncV2Failed} · ${t.syncV2NeedsRetry}',
      null when issue.conflict => t.syncPreferenceConflict,
      null => switch (issue.field) {
          'font' || 'excerptShareFont' => t.syncPrefMissingFont,
          'bgimg' => t.syncPrefMissingImage,
          'localReadingSkill.selectedRole' => t.syncPrefMissingRole,
          _ => t.syncPrefMissingModel,
        },
    };
    void open(Widget page) =>
        Navigator.of(context).push(settingsRoute(page, context: context));
    void settings(String label, Widget body) => open(Scaffold(
        appBar: AppBar(title: Text(label)), body: SafeArea(child: body)));
    void retry() => requestManualSync(ref);
    void detail(Book row) => open(BookDetail(book: row.copyWith()));
    void choose() => open(_PreferenceChoice(issue: issue));
    Widget action(String label, VoidCallback run) =>
        TextButton(onPressed: disabled ? null : run, child: Text(label));
    final summary = issue.conflict ? '' : _details(issue, 0, t);
    final actions = <Widget>[
      if (!issue.conflict) ...[
        if (book != null) ...[
          if (book.reason == BookReviewReason.deleted)
            action(
                t.shelfRecentlyDeleted, () => open(const RecentlyDeletedPage()))
          else
            for (final row in book.matches)
              action(
                  book.matches.length > 1
                      ? '${t.syncPrefViewEdition} · ${row.title} #${row.id}'
                      : issue.waiting
                          ? t.readingPageBookDetails
                          : t.syncPrefViewEdition,
                  () => detail(row)),
          if (blockedComic)
            action(t.syncComicFilesTitle,
                () => settings(t.settingsSync, const SyncSetting()))
          else if (issue.waiting)
            action(
                t.bookshelfDownload,
                () => ref
                    .read(syncProvider.notifier)
                    .downloadBook(book.matches.single)),
        ] else if (!issue.failed) ...[
          if (issue.field == 'font' || issue.field == 'excerptShareFont') ...[
            action(t.addNewFont, () async {
              final account = ReadingData.account;
              final imported = await importFont();
              if (context.mounted &&
                  imported.isNotEmpty &&
                  account != null &&
                  account == ReadingData.account) {
                ref.invalidate(fontListProvider);
              }
            }),
            action(t.downloadFonts, () => open(const FontsSettingPage())),
          ] else if (issue.field == 'bgimg')
            action(t.paperImages,
                () => settings(t.paperImages, const BgimgSelector(themes: [])))
          else if (issue.field == 'localReadingSkill.selectedRole')
            action(t.aiPersonaLabel,
                () => open(const CompanionCatalogPage(skills: false)))
          else if (issue.group == PreferenceGroup.translation)
            action(
                t.translationServiceConfiguration,
                () => settings(t.translationServiceConfiguration,
                    const TranslateSetting()))
          else
            action(
                t.settingsAi, () => settings(t.settingsAi, const AISettings())),
        ],
        if (!issue.waiting) action(t.syncV2Retry, retry),
      ]
    ];
    return Card(
      child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              leading: Icon(issue.conflict
                  ? Icons.difference_outlined
                  : Icons.info_outline),
              title: Text(book != null ? _title(issue, t) : title),
              subtitle: Text([
                if (book == null && issue.field.isNotEmpty) _title(issue, t),
                if (book != null) title,
                if (summary.isNotEmpty) summary,
                reason,
              ].join('\n')),
              trailing: issue.conflict ? const Icon(Icons.chevron_right) : null,
              onTap: disabled
                  ? null
                  : issue.conflict
                      ? choose
                      : book?.matches.length == 1 &&
                              book!.reason != BookReviewReason.deleted
                          ? () => detail(book.matches.single)
                          : null,
            ),
            if (actions.isNotEmpty)
              Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Wrap(alignment: WrapAlignment.end, children: actions)),
          ]),
    );
  }
}
