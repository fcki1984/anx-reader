import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/storege_info_model.dart';
import 'package:anx_reader/page/settings_page/reading_cache.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/storage_migration.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/widgets/settings/delete_font_button.dart';
import 'package:anx_reader/widgets/settings/settings_section.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/settings_title.dart';
import 'package:file_picker/file_picker.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
import 'package:anx_reader/utils/task_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

class StorageSettings extends ConsumerStatefulWidget {
  const StorageSettings({super.key});

  @override
  ConsumerState<StorageSettings> createState() => _StorageSettingsState();
}

class _StorageSettingsState extends ConsumerState<StorageSettings> {
  bool _clearing = false;
  String? _feedback;
  final _feedbackKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    final pending = ref.read(storageInfoProvider.notifier).clearing;
    if (pending != null) {
      _clearing = true;
      _showResult(pending);
    }
  }

  Future<void> _clear() async {
    if (_clearing) return;
    setState(() {
      _clearing = true;
      _feedback = null;
    });
    await _showResult(ref.read(storageInfoProvider.notifier).clearCache());
  }

  Future<void> _showResult(Future<int?> task) async {
    final freed = await task;
    if (!mounted) return;
    final t = L10n.of(context);
    setState(() {
      _clearing = false;
      _feedback = freed == null
          ? t.storageTemporaryFailed
          : t.storageTemporaryReleased(StorageInfoModel.formatSize(freed));
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final result = _feedbackKey.currentContext;
      if (result != null && ModalRoute.of(result)?.isCurrent == true) {
        Scrollable.ensureVisible(result,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final state = ref.watch(storageInfoProvider);
    final info = state.asData?.value;
    Widget size(String label, String value) =>
        ListTile(title: Text(label), trailing: Text(value));

    return settingsSections(sections: [
      SettingsSection(
        title: Text(t.storageInfo),
        tiles: [
          if (info == null)
            CustomSettingsTile(
                child: state.hasError
                    ? TextButton.icon(
                        onPressed: () => ref.invalidate(storageInfoProvider),
                        icon: const Icon(Icons.refresh),
                        label: Text('${t.commonError} · ${t.commonRetry}'))
                    : const RefreshProgress())
          else
            CustomSettingsTile(
                child: Column(children: [
              size(t.storageTotalSize, info.totalSizeStr),
              size(t.storageDatabaseFile, info.databaseSizeStr),
              size(t.storageLogFile, info.logSizeStr),
              ListTile(
                title: Text(t.storageTemporaryTitle),
                subtitle: Text(t.storageTemporaryHint),
              ),
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 8),
                child: Wrap(
                  spacing: 12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton(
                      onPressed: _clearing || info.clearableCacheSize == 0
                          ? null
                          : _clear,
                      child: Text(_clearing
                          ? t.storageTemporaryClearing
                          : t.storageTemporaryClear(
                              info.clearableCacheSizeStr)),
                    ),
                    if (_feedback != null)
                      Semantics(
                          key: _feedbackKey,
                          liveRegion: true,
                          child: Text(_feedback!)),
                  ],
                ),
              ),
              size(t.storageDataFile, info.dataFilesSizeStr),
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: Column(children: [
                  size(t.storageBookFile, info.booksSizeStr),
                  size(t.storageCoverFile, info.coverSizeStr),
                  size(t.storageFontFile, info.fontSizeStr),
                ]),
              ),
            ])),
          const ReadingCacheTile(),
        ],
      ),
      if (AnxPlatform.isWindows && !LibraryWorkspace.cloud)
        SettingsSection(
            title: Text(t.storageCustomLocation),
            tiles: const [CustomSettingsTile(child: _StorageLocation())]),
      if (info != null)
        SettingsSection(title: Text(t.storageDataFileDetails), tiles: [
          CustomSettingsTile(
              child: Column(children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(t.storageFilesHint),
            ),
            DefaultTabController(
              length: 3,
              child: Column(children: [
                TabBar(
                  isScrollable: true,
                  tabAlignment: TabAlignment.start,
                  tabs: [
                    Tab(text: t.storageBookFile),
                    Tab(text: t.storageCoverFile),
                    Tab(text: t.storageFontFile),
                  ],
                ),
                SizedBox(
                  height:
                      (MediaQuery.sizeOf(context).height * 0.6).clamp(168, 600),
                  child: TabBarView(children: [
                    _DataFiles(
                        key: const PageStorageKey('books'), files: info.books),
                    _DataFiles(
                        key: const PageStorageKey('covers'),
                        files: info.covers),
                    _DataFiles(
                        key: const PageStorageKey('fonts'),
                        files: info.fonts,
                        fonts: true),
                  ]),
                ),
              ]),
            ),
          ])),
        ]),
    ]);
  }
}

class _DataFiles extends ConsumerWidget {
  const _DataFiles({super.key, required this.files, this.fonts = false});
  final List<StorageFile> files;
  final bool fonts;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = L10n.of(context);
    return ListView.builder(
      primary: false,
      itemCount: files.length,
      itemBuilder: (context, index) {
        final item = files[index];
        final file = item.file;
        final name = p.basename(file.path);
        return ListTile(
          title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(StorageInfoModel.formatSize(item.bytes)),
          onTap: () async {
            final copy = await showDialog<bool>(
              context: context,
              animationStyle: MediaQuery.disableAnimationsOf(context)
                  ? AnimationStyle.noAnimation
                  : null,
              builder: (context) => AlertDialog(
                scrollable: true,
                title: Text(name),
                content: SelectableText(file.path),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(t.commonCancel),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(t.commonCopy),
                  ),
                ],
              ),
            );
            if (copy != true) return;
            String message;
            try {
              await Clipboard.setData(ClipboardData(text: file.path));
              message = t.notesPageCopied;
            } on PlatformException {
              message = t.commonFailed;
            }
            if (!context.mounted || !taskPageVisible(context)) return;
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(message)));
          },
          trailing: fonts && name != 'SourceHanSerifSC-Regular.otf'
              ? DeleteFontButton(
                  file: file,
                  delete: () =>
                      ref.read(storageInfoProvider.notifier).deleteFile(file))
              : const Icon(Icons.chevron_right),
        );
      },
    );
  }
}

class _StorageLocation extends StatefulWidget {
  const _StorageLocation();

  @override
  State<_StorageLocation> createState() => _StorageLocationState();
}

class _StorageLocationState extends State<_StorageLocation> {
  bool _busy = false;
  String? _message;

  Future<void> _choose({bool reset = false}) async {
    if (_busy) return;
    final t = L10n.of(context);
    final source = documentPath;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final defaultPath = await getDefaultStoragePath();
      if (!mounted || !taskPageVisible(context)) return;
      final destination =
          reset ? defaultPath : await FilePicker.platform.getDirectoryPath();
      if (destination == null || !mounted) return;
      if (!await storageTargetEmpty(source, destination, defaultPath)) {
        _message = t.storagePathNotEmpty;
        return;
      }
      final estimate = await estimateStorageMove(source, destination);
      if (!mounted || !taskPageVisible(context)) return;
      final free = estimate.free;
      final full = free != null && free < estimate.bytes;
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(t.storageNewPath),
          content: Text([
            destination,
            '${t.storageRequiredSpace} · ${StorageInfoModel.formatSize(estimate.bytes)}',
            free == null
                ? t.syncBatchUnknownSpace
                : '${t.storageTargetSpace} · ${StorageInfoModel.formatSize(free)}',
            full ? t.storageTargetFull : t.storageMoveHint,
          ].join('\n\n')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(t.commonCancel),
            ),
            if (!full)
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(t.commonConfirm),
              ),
          ],
        ),
      );
      if (mounted &&
          ok == true &&
          !await scheduleStorageMove(source, destination)) {
        _message = t.storageMoveFailed;
      }
    } on Exception {
      _message = t.storagePathNoPermission;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final pending = pendingStorageMove();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ListTile(title: Text(t.storageCurrentPath), subtitle: Text(documentPath)),
      if (pending != null)
        ListTile(
          title: Text(t.storageNewPath),
          subtitle: Text('${pending.newPath}\n${t.storageMovePending}'),
          trailing: IconButton(
            tooltip: t.commonCancel,
            onPressed: () async {
              final ok = await cancelStorageMove();
              if (mounted) setState(() => _message = ok ? null : t.commonError);
            },
            icon: const Icon(Icons.close),
          ),
        )
      else if (_busy)
        const RefreshProgress()
      else
        Padding(
          padding: const EdgeInsets.all(12),
          child: Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton(onPressed: _choose, child: Text(t.storageSelectPath)),
            if (Prefs().customStoragePath != null)
              OutlinedButton(
                onPressed: () => _choose(reset: true),
                child: Text(t.storageResetPath),
              ),
          ]),
        ),
      if (_message != null)
        Padding(padding: const EdgeInsets.all(12), child: Text(_message!)),
    ]);
  }
}
