import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/cloud/cloud_book_files.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter/material.dart';

class SavedLibrariesPage extends StatefulWidget {
  const SavedLibrariesPage(
      {super.key,
      required this.load,
      required this.current,
      required this.clean});
  final Future<List<SavedCloudLibrary>> Function() load;
  final String? current;
  final Future<ReleaseResult> Function(bool Function() cancelled)? clean;
  @override
  State<SavedLibrariesPage> createState() => _SavedLibrariesPageState();
}

class _SavedLibrariesPageState extends State<SavedLibrariesPage> {
  late final data = widget.load();
  bool busy = false;
  bool cancelled = false;
  String? report;
  Future<void> _release(SavedCloudLibrary copy) async {
    final t = L10n.of(context);
    final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
                scrollable: true,
                title: Text(t.cloudReleaseCopies),
                content: Text(
                    '${copy.host ?? t.cloudSavedCopy} · ${copy.shortId}\n\n${t.cloudReleaseInfo}'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(t.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(t.commonConfirm))
                ]));
    if (!mounted || yes != true || busy) return;
    setState(() {
      busy = true;
      cancelled = false;
      report = null;
    });
    try {
      final r = await widget.clean!(() => cancelled || !mounted);
      report = [
        '${t.cloudReleaseDone} · ${r.count}  (${(r.bytes / 1048576).toStringAsFixed(2)} MB)',
        '${t.cloudReleaseKept} · ${r.kept}',
        if (r.interrupted) t.cloudReleaseUnavailable,
        if (r.cancelled) t.commonCanceled,
      ].join('\n');
    } catch (_) {
      report = t.cloudReleaseUnavailable;
    } finally {
      if (mounted)
        setState(() {
          busy = false;
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return PopScope(
        canPop: !busy,
        child: Scaffold(
            appBar: AppBar(
                title: Text(t.cloudCopies), automaticallyImplyLeading: !busy),
            body: SafeArea(
                child: FutureBuilder<List<SavedCloudLibrary>>(
                    future: data,
                    builder: (ctx, snap) {
                      if (snap.hasError)
                        return Center(child: Text(t.commonFailed));
                      if (!snap.hasData)
                        return const Center(child: CircularProgressIndicator());
                      final copies = snap.requireData;
                      if (copies.isEmpty)
                        return Center(child: Text(t.cloudNoCopies));
                      return ListView(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                          children: [
                            Text(t.cloudCopiesHelp,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                    color: colors.onSurfaceVariant,
                                    height: 1.55)),
                            const SizedBox(height: 14),
                            for (final copy in copies)
                              Card(
                                  margin: const EdgeInsets.only(bottom: 12),
                                  elevation: 0,
                                  color: copy.scope == widget.current
                                      ? colors.primaryContainer
                                      : colors.surfaceContainer,
                                  child: Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                          16, 16, 16, 10),
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            if (copy.scope == widget.current)
                                              Padding(
                                                  padding:
                                                      const EdgeInsets.only(
                                                          bottom: 8),
                                                  child: Text(t.cloudActiveCopy,
                                                      style: theme
                                                          .textTheme.labelLarge
                                                          ?.copyWith(
                                                              color: colors
                                                                  .onPrimaryContainer))),
                                            Text(copy.host ?? t.cloudSavedCopy,
                                                style: theme
                                                    .textTheme.titleMedium
                                                    ?.copyWith(
                                                        fontWeight:
                                                            FontWeight.w600)),
                                            const SizedBox(height: 4),
                                            Text(
                                                '${MaterialLocalizations.of(context).formatMediumDate(copy.modified.toLocal())}  ·  ${copy.shortId}',
                                                style:
                                                    theme.textTheme.bodySmall),
                                            if (copy.scope != widget.current)
                                              TextButton.icon(
                                                  icon: const Icon(
                                                      Icons.cloud_off_outlined,
                                                      size: 19),
                                                  label: Text(t.cloudOffline),
                                                  onPressed: busy
                                                      ? null
                                                      : () => Navigator.pop(
                                                          context, copy.scope))
                                            else if (widget.clean != null) ...[
                                              const SizedBox(height: 10),
                                              Text(t.cloudReleaseInfo,
                                                  style: theme
                                                      .textTheme.bodyMedium
                                                      ?.copyWith(height: 1.5)),
                                              if (busy) ...[
                                                const SizedBox(height: 12),
                                                const LinearProgressIndicator(),
                                                Text(t.cloudReleaseBusy),
                                                TextButton(
                                                    onPressed: cancelled
                                                        ? null
                                                        : () => setState(() =>
                                                            cancelled = true),
                                                    child:
                                                        Text(t.commonCancel)),
                                              ] else
                                                TextButton.icon(
                                                    icon: const Icon(
                                                        Icons.storage_outlined,
                                                        size: 19),
                                                    label: Text(
                                                        t.cloudReleaseCopies),
                                                    onPressed: () =>
                                                        _release(copy)),
                                              if (report != null)
                                                Text(report!,
                                                    style: theme
                                                        .textTheme.bodyMedium
                                                        ?.copyWith(
                                                            fontWeight:
                                                                FontWeight
                                                                    .w600)),
                                            ],
                                          ]))),
                            Text(t.cloudReleaseNeeded,
                                style: theme.textTheme.bodySmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                    height: 1.5)),
                          ]);
                    }))));
  }
}
