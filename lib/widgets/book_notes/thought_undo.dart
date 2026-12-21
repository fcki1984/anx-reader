import 'dart:async';
import 'dart:math' as math;

import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:flutter/material.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

/// Use the navigator's overlay so closing the bottom sheet cannot shorten
/// the undo period. Each committed action gets its own ten seconds.
final _hosts = Expando<_UndoHost>();

void offerThoughtUndo(
    OverlayState overlay, ThoughtChange change, String floor) {
  if (!overlay.mounted) return;
  (_hosts[overlay] ??= _UndoHost(overlay)).add(change, floor);
}

class _Notice {
  _Notice(this.change, this.floor);

  final ThoughtChange change;
  final String floor;
  final elapsed = Stopwatch()..start();
  late Timer timer;
  int get remaining => 10 - math.max(timer.tick, elapsed.elapsed.inSeconds);
  bool busy = false;
  String? failure;
}

class _UndoHost {
  _UndoHost(this.overlay) {
    entry = OverlayEntry(maintainState: true, builder: build);
    entry.addListener(() {
      if (!entry.mounted) {
        for (final notice in notices) {
          notice.timer.cancel();
        }
        notices.clear();
      }
    });
    overlay.insert(entry);
  }

  final OverlayState overlay;
  late final OverlayEntry entry;
  final notices = <_Notice>[];

  void add(ThoughtChange change, String floor) {
    final notice = _Notice(change, floor);
    notices.insert(0, notice);
    notice.timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (notice.remaining <= 0) {
        remove(notice);
      } else {
        entry.markNeedsBuild();
      }
    });
    entry.markNeedsBuild();
  }

  void remove(_Notice notice) {
    notice.timer.cancel();
    if (!notices.remove(notice)) return;
    if (notices.isEmpty) {
      _hosts[overlay] = null;
      entry.remove();
      entry.dispose();
    } else {
      entry.markNeedsBuild();
    }
  }

  Future<void> undo(_Notice notice, L10n l) async {
    if (notice.busy || !notices.contains(notice)) return;
    if (notice.remaining <= 0) return remove(notice);
    notice.busy = true;
    notice.timer.cancel();
    entry.markNeedsBuild();
    try {
      await bookNoteDao.undoThought(notice.change);
      remove(notice);
    } catch (error) {
      if (!notices.contains(notice)) return;
      notice.failure = error is PendingThoughtReview
          ? l.thoughtReviewFirst
          : error is StateError
              ? l.thoughtUndoChanged
              : l.inlineCompanionSaveFailed;
      notice.timer = Timer(const Duration(seconds: 4), () => remove(notice));
      entry.markNeedsBuild();
    }
  }

  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return SafeArea(
      minimum: const EdgeInsets.symmetric(horizontal: 8),
      child: Padding(
        // Leave the sheet's close button available when it is expanded.
        padding: const EdgeInsets.only(top: 56),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: 480,
                maxHeight: MediaQuery.sizeOf(context).height * .35),
            child: PointerInterceptor(
              child: Material(
                elevation: 4,
                borderRadius: BorderRadius.circular(12),
                color: colors.inverseSurface,
                child: SingleChildScrollView(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    for (final notice in notices)
                      Padding(
                        key: ObjectKey(notice),
                        padding:
                            const EdgeInsetsDirectional.fromSTEB(16, 6, 8, 6),
                        child: Row(children: [
                          Expanded(
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                notice.failure ??
                                    [
                                      notice.change.removed
                                          ? l.thoughtUndoDelete(notice.floor)
                                          : l.thoughtUndoEdit(notice.floor),
                                      if (notice.change.replyCount > 0)
                                        l.thoughtUndoReplies(
                                            notice.change.replyCount),
                                    ].join('\n'),
                                style:
                                    TextStyle(color: colors.onInverseSurface),
                              ),
                            ),
                          ),
                          if (notice.failure == null)
                            TextButton(
                              style: TextButton.styleFrom(
                                  foregroundColor: colors.inversePrimary),
                              onPressed:
                                  notice.busy ? null : () => undo(notice, l),
                              child: Text(l.thoughtUndoCountdown(
                                  notice.remaining.clamp(0, 10))),
                            ),
                        ]),
                      ),
                  ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
