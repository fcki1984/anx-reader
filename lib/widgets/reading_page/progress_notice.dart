import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:flutter/material.dart';

/// One per reading session. The route owns its ScaffoldMessenger, so closing
/// the book also discards its timer, undo action and any queued notices.
class ReaderProgressNotice {
  ProgressJumpNotice? _latest;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _active;

  void show(BuildContext context, ProgressJumpNotice notice,
      ValueChanged<String> onRevert) {
    if (ModalRoute.isCurrentOf(context) == false) return;
    final previous = _latest;
    if (previous != null) {
      final last = DateTime.tryParse(previous.recordedAtIso);
      final next = DateTime.tryParse(notice.recordedAtIso);
      if (last != null && next != null && next.isBefore(last)) return;
      if (notice.recordedAtIso == previous.recordedAtIso &&
          notice.syncedPosition == previous.syncedPosition &&
          notice.previousPosition == previous.previousPosition) {
        return;
      }
    }
    _latest = notice;
    final messenger = ScaffoldMessenger.of(context);
    if (_active != null) messenger.removeCurrentSnackBar();
    final l = L10n.of(context);
    String percent(double value) => '${(value * 100).toStringAsFixed(1)}%';
    final controller = messenger.showSnackBar(SnackBar(
      persist: false,
      duration: const Duration(seconds: 5),
      dismissDirection: DismissDirection.down,
      behavior: SnackBarBehavior.floating,
      // The default action row measures its label without text scaling. Let
      // the shortcut wrap below the explanation on narrow reader windows.
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l.syncProgressUpdatedBanner(
                notice.sourceDeviceName, percent(notice.syncedPercentage))),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: SnackBarAction(
                label: l.syncProgressRevertAction(
                    percent(notice.previousPercentage)),
                onPressed: () {
                  if (context.mounted &&
                      ModalRoute.isCurrentOf(context) != false) {
                    onRevert(notice.previousPosition);
                  }
                },
              ),
            ),
          ]),
    ));
    _active = controller;
    controller.closed.then((_) {
      if (_active == controller) _active = null;
    });
  }
}
