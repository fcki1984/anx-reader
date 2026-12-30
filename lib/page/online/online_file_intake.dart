import 'dart:async';
import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/book.dart' show allowBookExtensions;
import 'package:anx_reader/service/receive_file/receive_share.dart';
import 'package:anx_reader/service/receive_file/windows_file_events.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Keep this mounted across connectivity changes. File choices and in-flight
/// uploads are scoped to one uninterrupted online visit, even for the same URL.
class OnlineFileIntake extends ConsumerStatefulWidget {
  const OnlineFileIntake({
    super.key,
    required this.client,
    required this.online,
    required this.onImported,
    required this.child,
    this.launchArguments = const [],
    this.libraryLabel,
    this.connection,
    this.onPicking,
    this.onError,
    this.platform,
  });

  final CloudSyncClient client;
  final bool online;
  final Future<void> Function() onImported;
  final Widget child;
  final List<String> launchArguments;
  final String? libraryLabel;
  final OnlineConnection? connection;
  final ValueChanged<bool>? onPicking;
  final void Function(Object error)? onError;
  final AnxPlatformEnum? platform;

  static OnlineFileIntakeState of(BuildContext context) =>
      context.findAncestorStateOfType<OnlineFileIntakeState>()!;

  @override
  OnlineFileIntakeState createState() => OnlineFileIntakeState();
}

typedef _Selection = ({String? path, String name});

class OnlineFileIntakeState extends ConsumerState<OnlineFileIntake> {
  StreamSubscription<dynamic>? _shares;
  StreamSubscription<OnlineConnectionState>? _connection;
  DialogRoute<void>? _dialog;
  CancelToken? _cancel;
  Object _visit = Object();
  bool _picking = false;
  bool get picking => _picking;
  bool _dragging = false;
  String? _notice;

  AnxPlatformEnum get _platform => widget.platform ?? AnxPlatform.type;

  Object? _currentVisit() => mounted &&
          widget.online &&
          (widget.connection == null ||
              identical(widget.connection!.client, widget.client) &&
                  widget.connection!.online) &&
          !LibraryWorkspace.transferBlocked &&
          LibraryWorkspace.owns(widget.client.config) &&
          (widget.client.isCurrent?.call() ?? true)
      ? _visit
      : null;

  @override
  void initState() {
    super.initState();
    LibraryWorkspace.restartRequired.addListener(_endVisit);
    _watchConnection();
    if (_platform == AnxPlatformEnum.android) {
      _shares = receiveShareIntent(ref,
          currentVisit: _currentVisit,
          releaseFiles: _releaseShareCache,
          onFiles: (files) => _offer(_visit, _selection(files)));
    } else if (_platform == AnxPlatformEnum.windows) {
      _shares = WindowsFileEvents.files.listen((paths) async {
        final visit = _currentVisit();
        if (visit == null) return;
        final files = await launchBookFiles(paths, allowFb2Zip: true);
        if (!mounted || visit != _currentVisit() || files.isEmpty) return;
        await _offer(visit, _selection(files));
      });
    }
    final args = widget.launchArguments;
    if (args.isNotEmpty) {
      final visit = _currentVisit();
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        if (visit == null) {
          _unavailable();
          return;
        }
        if (visit != _currentVisit()) return;
        final files = await launchBookFiles(args, allowFb2Zip: true);
        await _offer(visit, _selection(files));
      });
    }
  }

  Iterable<_Selection> _selection(List<File> files) =>
      files.map((file) => (path: file.path, name: p.basename(file.path)));

  void _watchConnection() {
    _connection?.cancel();
    _connection = widget.connection?.changes.listen((state) {
      // The app may disconnect and resume before the next Flutter frame.
      if (state != OnlineConnectionState.online) _endVisit();
    }, onDone: _endVisit);
  }

  @override
  void didUpdateWidget(OnlineFileIntake oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed = !identical(oldWidget.connection, widget.connection);
    if (changed) _watchConnection();
    if (changed ||
        oldWidget.online != widget.online ||
        !identical(oldWidget.client, widget.client)) {
      _endVisit();
    }
  }

  void _endVisit() {
    _visit = Object();
    _dragging = false;
    _notice = null;
    _cancel?.cancel();
    _cancel = null;
    final dialog = _dialog;
    _dialog = null;
    if (dialog == null) return;
    // A rebuild can be replacing the entire cloud screen. Remove only our
    // own route after Navigator has unlocked, never a new sign-in prompt.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    LibraryWorkspace.restartRequired.removeListener(_endVisit);
    _shares?.cancel();
    _connection?.cancel();
    _endVisit();
    super.dispose();
  }

  void _unavailable() {
    if (!mounted || LibraryWorkspace.switching) return;
    setState(() => _notice = L10n.of(context).onlineImportUnavailable);
  }

  /// Call from a toolbar with OnlineFileIntake.of(context).pickFiles().
  Future<void> pickFiles() async {
    if (_picking || _dialog != null) return;
    final visit = _currentVisit();
    if (visit == null) return _unavailable();
    final android = _platform == AnxPlatformEnum.android;
    _picking = true;
    widget.onPicking?.call(true);
    FilePickerResult? selection;
    try {
      selection = await FilePicker.platform
          .pickFiles(allowMultiple: true, lockParentWindow: true);
    } catch (error) {
      if (_currentVisit() == visit) {
        setState(() => _notice = L10n.of(context).importReadFailed);
      }
    } finally {
      _picking = false;
      if (mounted) widget.onPicking?.call(false);
    }
    if (selection == null) return;
    try {
      await _offer(visit,
          selection.files.map((file) => (path: file.path, name: file.name)));
    } finally {
      if (android) await _releasePickerCache(selection);
    }
  }

  Future<void> _offer(Object visit, Iterable<_Selection> choices) async {
    if (_currentVisit() != visit || _dialog != null || _cancel != null) return;
    final token = CancelToken();
    _cancel = token;
    bool current() => _currentVisit() == visit && !token.isCancelled;
    final client = widget.client;
    final rows = <_BookFile>[];
    final seen = <String>{};
    bool notified = false;
    Future<void> refresh() async {
      if (notified ||
          _currentVisit() != visit ||
          !rows.any((row) => row.attempted)) {
        return;
      }
      notified = true;
      // A cancellation or a lost response may follow a server commit.
      // Refresh once, without resending the file or changing local state.
      try {
        await widget.onImported();
      } catch (error) {
        if (_currentVisit() != visit) return;
        setState(() => _notice = L10n.of(context).onlineImportUnconfirmed);
        widget.onError?.call(error);
      }
    }

    try {
      for (final choice in choices) {
        if (!current()) return;
        final path = choice.path;
        if (path != null) {
          final normalized = p.normalize(path);
          if (!seen.add(_platform == AnxPlatformEnum.windows
              ? normalized.toLowerCase()
              : normalized)) {
            continue;
          }
        }
        final item = _BookFile(choice);
        if (!item.supported) {
          item.status = _Status.unsupported;
        } else if (path == null || path.isEmpty) {
          item.status = _Status.missing;
        } else {
          final stat = await FileStat.stat(path);
          if (stat.type != FileSystemEntityType.file) {
            item.status = _Status.missing;
          } else if (stat.size <= 0 || stat.size > 2 << 30) {
            // Reject invalid input here, without reporting a network error.
            item.status = _Status.invalid;
          }
        }
        rows.add(item);
      }
      if (!mounted || !current() || rows.isEmpty) return;
      final name = widget.libraryLabel?.trim();
      final label = name == null || name.isEmpty ? client.libraryId : name;
      final destination = [
        if (label.isNotEmpty && label != client.baseUrl) label,
        client.baseUrl,
      ].join('\n');
      final navigator = Navigator.of(context, rootNavigator: true);
      final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _UploadDialog(
          destination: destination,
          rows: rows,
          client: client,
          current: current,
          token: token,
          refresh: refresh,
          onError: (error) {
            if (current()) widget.onError?.call(error);
          },
        ),
      );
      setState(() {
        _notice = null;
        _dialog = route;
      });
      await navigator.push(route);
      if (_currentVisit() != visit) return;
      if (rows.any((row) => row.status == _Status.uploading)) {
        token.cancel();
        if (rows
            .any((row) => row.attempted && row.status == _Status.uploading)) {
          setState(() => _notice = L10n.of(context).onlineImportUnconfirmed);
        }
      }
      await refresh();
    } finally {
      if (identical(_cancel, token)) {
        _cancel = null;
        _dialog = null;
        if (mounted) setState(() {});
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final content = Stack(fit: StackFit.passthrough, children: [
      widget.child,
      if (_dragging)
        Positioned.fill(
            child: IgnorePointer(
                child: Material(
                    color: Theme.of(context).colorScheme.surface.withAlpha(215),
                    child: Center(child: Text(t.bookshelfDragging))))),
      if (_notice != null)
        Positioned(
          left: 12,
          right: 12,
          bottom: 12,
          child: SafeArea(
            child: Card(
                child: Row(children: [
              const SizedBox(width: 16),
              Expanded(
                  child: Semantics(liveRegion: true, child: Text(_notice!))),
              CloseButton(onPressed: () => setState(() => _notice = null)),
            ])),
          ),
        ),
    ]);
    if (_platform != AnxPlatformEnum.windows) return content;
    return DropTarget(
      enable: _dialog == null && (ModalRoute.isCurrentOf(context) ?? true),
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (detail) async {
        setState(() => _dragging = false);
        final visit = _currentVisit();
        if (visit == null) return _unavailable();
        await _offer(visit,
            detail.files.map((file) => (path: file.path, name: file.name)));
      },
      child: content,
    );
  }
}

enum _Status {
  ready,
  unsupported,
  missing,
  invalid,
  uploading,
  added,
  duplicate,
  repaired,
  deleted,
  failed
}

class _BookFile {
  _BookFile(this.choice);
  final _Selection choice;
  _Status status = _Status.ready;
  bool attempted = false;
  double? progress;

  bool get supported {
    final name = choice.name.toLowerCase();
    final extension = p.extension(name);
    return name.endsWith('.fb2.zip') ||
        extension.isNotEmpty &&
            allowBookExtensions.contains(extension.substring(1));
  }
}

class _UploadDialog extends StatefulWidget {
  const _UploadDialog({
    required this.destination,
    required this.rows,
    required this.client,
    required this.current,
    required this.token,
    required this.refresh,
    required this.onError,
  });
  final String destination;
  final List<_BookFile> rows;
  final CloudSyncClient client;
  final bool Function() current;
  final CancelToken token;
  final Future<void> Function() refresh;
  final void Function(Object) onError;

  @override
  State<_UploadDialog> createState() => _UploadDialogState();
}

class _UploadDialogState extends State<_UploadDialog> {
  bool _uploading = false;
  bool _finished = false;

  void _cancel() {
    if (_uploading) widget.token.cancel();
    Navigator.of(context).pop();
  }

  Future<void> _upload() async {
    if (_uploading || _finished || !widget.current()) return;
    setState(() => _uploading = true);
    for (final row in widget.rows) {
      if (row.status != _Status.ready) continue;
      if (!mounted || !widget.current()) return;
      setState(() => row.status = _Status.uploading);
      File? staged;
      try {
        final file = File(row.choice.path!);
        // Upload directly from the selected file. Only a provider alias
        // requires a private copy with its original, supported basename.
        if (p.basename(file.path) != row.choice.name) {
          staged = await stageBookImport(
              sourcePath: file.path, fileName: row.choice.name);
        }
        if (!mounted || !widget.current()) return;
        row.attempted = true;
        final receipt = await widget.client.importBook(staged ?? file,
            cancelToken: widget.token, onProgress: (sent, total) {
          if (!mounted || !widget.current() || total <= 0) return;
          setState(() => row.progress = (sent / total).clamp(0, 1));
        });
        if (!mounted || !widget.current()) return;
        final key = receipt['bookKey'];
        if (key is! String || key.isEmpty) throw const FormatException();
        row.status = receipt['isDeleted'] == true
            ? _Status.deleted
            : receipt['repaired'] == true
                ? _Status.repaired
                : receipt['alreadyExists'] == true
                    ? _Status.duplicate
                    : _Status.added;
      } catch (error) {
        if (!mounted || !widget.current()) return;
        row.status = _Status.failed;
        if (error is! FileSystemException) widget.onError(error);
        break;
      } finally {
        if (staged != null) await releaseImportCopies([staged]);
      }
    }
    if (!mounted || !widget.current()) return;
    setState(() {
      _uploading = false;
      _finished = true;
    });
    unawaited(widget.refresh());
    if (widget.rows.every((row) => row.status == _Status.added)) {
      final route = ModalRoute.of(context)!;
      if (route.isCurrent) {
        Navigator.of(context).pop();
      } else {
        route.navigator?.removeRoute(route);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final count =
        widget.rows.where((row) => row.status == _Status.ready).length;
    final failed = widget.rows.any((row) => row.status == _Status.failed);
    String? label(_Status status) => switch (status) {
          _Status.ready => _finished ? t.commonCanceled : null,
          _Status.unsupported => t.importSupportTypes(
              '${allowBookExtensions.join(' / ')} / fb2.zip'),
          _Status.missing => t.cloudCopyMissing,
          _Status.invalid => t.importReadFailed,
          _Status.uploading => t.commonUploading,
          _Status.added => t.commonAddSuccess,
          _Status.duplicate => t.cloudCopyDuplicate,
          _Status.repaired => t.onlineImportRepaired,
          _Status.deleted => t.cloudCopyDeleted,
          _Status.failed => t.bookSyncStatusUploadFailed,
        };
    return PopScope(
      canPop: !_uploading,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && _uploading) _cancel();
      },
      child: AlertDialog(
        title: Text(_finished
            ? t.bookshelfAddBooks
            : _uploading
                ? t.commonUploading
                : t.onlineImportTarget),
        scrollable: true,
        content: SizedBox(
            width: 420,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.destination,
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 12),
                for (final row in widget.rows) ...[
                  Text(row.choice.name),
                  if (label(row.status) case final status?)
                    Text(status, style: Theme.of(context).textTheme.bodySmall),
                  if (row.status == _Status.uploading)
                    LinearProgressIndicator(value: row.progress),
                  const SizedBox(height: 8),
                ],
                if (failed) Text(t.onlineImportUnconfirmed),
              ],
            )),
        actions: [
          TextButton(
            onPressed: _cancel,
            child: Text(_finished || count == 0 && !_uploading
                ? t.commonOk
                : t.commonCancel),
          ),
          if (!_finished && !_uploading && count > 0)
            FilledButton(
                onPressed: _upload, child: Text(t.importImportNBooks(count))),
        ],
      ),
    );
  }
}

// share_handler returns either an original path or an Android-private copy
// immediately inside cacheDir. Never remove originals or nested app data.
Future<void> _releaseShareCache(Iterable<File> files) async {
  final root = (await getTemporaryDirectory()).path;
  if (await FileSystemEntity.type(root, followLinks: false) !=
      FileSystemEntityType.directory) {
    return;
  }
  for (final file in files) {
    final path = file.path;
    if (p.normalize(path) != path || !p.equals(root, p.dirname(path))) continue;
    try {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        await file.delete();
      }
    } on FileSystemException {
      // A stale intent or Android may already have released it.
    }
  }
}

// Android's picker creates a private cache copy for every selected URI.
// Never clear the plugin's whole cache: another operation may still use it.
Future<void> _releasePickerCache(FilePickerResult selection) async {
  for (final file in selection.files) {
    final path = file.path;
    if (path == null ||
        p.normalize(path) != path ||
        p.basename(p.dirname(p.dirname(path))) != 'file_picker') {
      continue;
    }
    try {
      final root = p.join((await getTemporaryDirectory()).path, 'file_picker');
      final dir = p.dirname(path);
      if (!p.equals(root, p.dirname(dir)) ||
          !RegExp(r'^\d+$').hasMatch(p.basename(dir)) ||
          await FileSystemEntity.type(root, followLinks: false) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(dir, followLinks: false) !=
              FileSystemEntityType.directory) {
        continue;
      }
      await File(path).delete();
      await Directory(dir).delete();
    } on FileSystemException {
      // The OS may have reclaimed it, or this directory contains other files.
    } on MissingPlatformDirectoryException {
      // A nonstandard picker may return no private cache directory.
    } on PlatformException {
      // Failure to locate a cache must not trigger broader file deletion.
    } on MissingPluginException {
      // Non-Android test and custom picker implementations may not have a cache.
    }
  }
}
