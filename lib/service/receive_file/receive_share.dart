import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/main.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_handler/share_handler.dart';

StreamSubscription<SharedMedia> receiveShareIntent(WidgetRef ref) {
  final handler = ShareHandlerPlatform.instance;
  final pending = <String>{};
  // Android may deliver the launch intent through both channels. The initial
  // lookup can finish even after the first dialog was dismissed.
  Set<String>? receivedBeforeInitial = {};
  var imports = Future<void>.value();

  void handle(SharedMedia media, {bool initial = false}) {
    final paths = {
      for (final item in media.attachments ?? const <SharedAttachment?>[])
        if (item != null && item.path.isNotEmpty) item.path,
    };
    if (paths.isEmpty || !ref.context.mounted) return;
    final key = jsonEncode(paths.toList()..sort());
    if (initial) {
      if (receivedBeforeInitial?.contains(key) == true) return;
    } else {
      receivedBeforeInitial?.add(key);
    }
    if (!pending.add(key)) return;
    // Keep distinct batches in order. A later intentional share of these
    // files is allowed as soon as the import dialog closes.
    imports = imports.then((_) async {
      try {
        final context = navigatorKey.currentContext;
        if (!ref.context.mounted || context == null || !context.mounted) return;
        await importBookList(paths.map(File.new).toList(), context, ref);
      } catch (error) {
        AnxLog.severe('Could not import shared files (${error.runtimeType})');
      } finally {
        pending.remove(key);
      }
    });
  }

  Future<void> readInitial() async {
    try {
      final media = await handler.getInitialSharedMedia();
      if (media == null || !ref.context.mounted) return;
      handle(media, initial: true);
      await handler.resetInitialSharedMedia();
    } catch (error) {
      AnxLog.warning('Could not read initial share (${error.runtimeType})');
    } finally {
      receivedBeforeInitial = null;
    }
  }

  final subscription =
      handler.sharedMediaStream.listen(handle, onError: (Object error) {
    AnxLog.warning('Could not receive shared files (${error.runtimeType})');
  });
  unawaited(readInitial());
  return subscription;
}
