import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/main.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_handler/share_handler.dart';

/// The Windows runner already removed the executable and decoded argv.
/// Only inspect local paths. Never open a URL, a device or a network share
/// while deciding whether to show the import confirmation.
Future<List<File>> launchBookFiles(List<String> arguments,
    {bool allowFb2Zip = false}) async {
  final files = <File>[];
  final seen = <String>{};
  for (final argument in arguments) {
    if (argument.isEmpty ||
        argument.startsWith('-') ||
        argument.startsWith('//') ||
        argument.startsWith(r'\\') ||
        argument.contains('\x00') ||
        (Platform.isWindows && argument.startsWith('/')) ||
        (argument.contains(':') &&
            !(Platform.isWindows &&
                RegExp(r'^[A-Za-z]:[\\/][^:]*$').hasMatch(argument)))) {
      continue;
    }
    final extension = p.extension(argument).toLowerCase();
    if (extension.isEmpty ||
        (!allowBookExtensions.contains(extension.substring(1)) &&
            !(allowFb2Zip && argument.toLowerCase().endsWith('.fb2.zip')))) {
      continue;
    }
    final file = File(argument).absolute;
    final path = p.normalize(file.path);
    final key = Platform.isWindows ? path.toLowerCase() : path;
    if (seen.contains(key)) continue;
    try {
      if (await FileSystemEntity.type(file.path) != FileSystemEntityType.file) {
        continue;
      }
      seen.add(key);
      files.add(file);
    } on FileSystemException {
      // One unavailable argument must not discard the rest of the selection.
    }
  }
  return files;
}

bool get _localImportAllowed =>
    !LibraryWorkspace.cloud && !LibraryWorkspace.transferBlocked;

/// File picker, desktop drop and launch arguments share the same confirmation
/// and temporary-copy lifetime. A switch may begin during a large file copy.
Future<void> importLocalBookSelection(
  WidgetRef ref,
  Iterable<({String? path, String name})> items, {
  required bool stage,
}) async {
  if (!ref.context.mounted || !_localImportAllowed) return;
  final batch = await prepareBookImports(items, stage: stage);
  if (!ref.context.mounted || !_localImportAllowed) {
    return releaseImportCopies(batch.files);
  }
  await importBookList(batch.files, ref.context, ref,
      unavailable: batch.unavailable);
}

StreamSubscription<SharedMedia> receiveShareIntent(
  WidgetRef ref, {
  Future<void> Function(List<File>)? onFiles,
  // A null visit means offline. A new one must never inherit earlier shares.
  Object? Function()? currentVisit,
  // Release only app-owned copies. A second queued batch can share a path.
  Future<void> Function(Iterable<File> files)? releaseFiles,
}) {
  final handler = ShareHandlerPlatform.instance;
  final scope = LibraryWorkspace.scope;
  final events = StreamController<SharedMedia>(sync: true);
  final initialVisit = currentVisit?.call();
  bool active() =>
      events.hasListener &&
      ref.context.mounted &&
      LibraryWorkspace.scope == scope &&
      !LibraryWorkspace.transferBlocked &&
      (onFiles != null || scope == null);
  final pending = <(Object?, String), Set<String>>{};
  Future<void> release(Set<String> paths) async {
    if (releaseFiles == null) return;
    try {
      await releaseFiles(paths
          .where((path) => !pending.values.any((batch) => batch.contains(path)))
          .map(File.new));
    } catch (error) {
      AnxLog.warning('Could not clear share cache (${error.runtimeType})');
    }
  }

  // Android may deliver the launch intent through both channels. The initial
  // lookup can finish even after the first dialog was dismissed.
  Set<String>? receivedBeforeInitial = {};
  var imports = Future<void>.value();

  void handle(SharedMedia media, {bool initial = false}) {
    final paths = {
      for (final item in media.attachments ?? const <SharedAttachment?>[])
        if (item != null && item.path.isNotEmpty) item.path,
    };
    if (paths.isEmpty) return;
    final key = jsonEncode(paths.toList()..sort());
    if (initial) {
      if (receivedBeforeInitial?.contains(key) == true) return;
    } else {
      // Remember even a blocked delivery. Its duplicate launch lookup may
      // finish after the library picker has already been dismissed.
      receivedBeforeInitial?.add(key);
    }
    final visit = initial ? initialVisit : currentVisit?.call();
    bool canDeliver() =>
        active() &&
        (currentVisit == null || visit != null && currentVisit() == visit);
    // A disconnected visit can still be releasing an earlier batch. Do
    // not suppress a new intentional share after the user has reconnected.
    final delivery = (visit, key);
    if (pending.containsKey(delivery)) return;
    if (!canDeliver()) {
      unawaited(release(paths));
      return;
    }
    pending[delivery] = paths;
    // Keep distinct batches in order. A later intentional share of these
    // files is allowed as soon as the import dialog closes.
    imports = imports.then((_) async {
      try {
        if (!canDeliver()) return;
        final files = paths.map(File.new).toList();
        if (onFiles != null) {
          await onFiles(files);
          return;
        }
        final context = navigatorKey.currentContext;
        if (context == null || !context.mounted) return;
        await importBookList(files, context, ref);
      } catch (error) {
        AnxLog.severe('Could not import shared files (${error.runtimeType})');
      } finally {
        pending.remove(delivery);
        await release(paths);
      }
    });
  }

  Future<void> readInitial() async {
    try {
      final media = await handler.getInitialSharedMedia();
      if (media == null || !events.hasListener || !ref.context.mounted) return;
      handle(media, initial: true);
      await handler.resetInitialSharedMedia();
    } catch (error) {
      AnxLog.warning('Could not read initial share (${error.runtimeType})');
    } finally {
      receivedBeforeInitial = null;
    }
  }

  // Cancellation must also invalidate the pending initial lookup and batches
  // waiting for an earlier dialog, even if the owning page is still mounted.
  final subscription = events.stream.listen(handle, onError: (Object error) {
    AnxLog.warning('Could not receive shared files (${error.runtimeType})');
  });
  final source = handler.sharedMediaStream
      .listen(events.add, onError: events.addError, onDone: events.close);
  events
    ..onPause = source.pause
    ..onResume = source.resume
    ..onCancel = source.cancel;
  unawaited(readInitial());
  return subscription;
}
