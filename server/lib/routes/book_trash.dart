import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../services/shelf_cabinets.dart';
import 'api_helpers.dart';

/// All decisions refer to a particular observed deletion version. A fresh
/// list, even after an intervening restore + delete, cannot expand this set.
Future<Response> changeBookTrash(
    Request req, CloudDatabase db, CloudEventBus events) async {
  final principal = requirePrincipal(req);
  final Map<String, dynamic> body;
  try {
    body = await readJsonBody(req, maxBytes: 4 << 20);
  } on FormatException {
    return jsonError(400, 'invalid_selection', 'Invalid book selection.');
  }
  final action = body['action'], selected = body['books'];
  if (!const {'trash', 'restore', 'expire'}.contains(action) ||
      selected is! Map ||
      selected.isEmpty ||
      selected.values.any((v) => v is! String || v.isEmpty)) {
    return jsonError(
        400, 'invalid_selection', 'Select books and their versions.');
  }
  final versions = <String, String>{};
  final changes = <Map<String, dynamic>>[];
  final now = DateTime.now().millisecondsSinceEpoch;
  int? cabinetRevision;
  final seq = await db.writeTxn(() {
    for (final entry in selected.entries) {
      final key = entry.key as String;
      final book = db.getBook(key)?.record;
      if (book == null ||
          book.deleteHlc.encode() != entry.value ||
          book.isDeleted != (action != 'trash') ||
          (book.isDeleted && book.daysInTrashLeft(now) == 0)) continue;
      final deleted = action != 'restore';
      final next = book.copyWith(
        isDeleted: deleted,
        explicitDelete: deleted,
        deleteHlc: db.nextServerHlc(
            nodeId: principal.deviceId, observe: book.deleteHlc),
        // A positive, long-expired timestamp also expires on devices with a
        // slow clock. Keep all references until normal offline GC checks them.
        deletedAtMs: action == 'expire'
            ? SyncBookRecord.permanentDeletionMs
            : deleted
                ? now
                : null,
      );
      db.upsertMergedBookInTxn(next, sourceDevice: principal.deviceId);
      versions[key] = next.deleteHlc.encode();
      changes.add(
          {'type': deleted ? 'book.deleted' : 'book.restored', 'bookKey': key});
    }
    if (action == 'expire' && versions.isNotEmpty) {
      cabinetRevision = ShelfCabinets(db).removeExpired(versions.keys);
    }
    return db.latestSeq;
  });
  if (cabinetRevision != null) events.publishCabinets(cabinetRevision!);
  if (changes.isNotEmpty) {
    events.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: changes,
        timestampMs: now));
  }
  return jsonOk(
      {'versions': versions, 'skipped': selected.length - versions.length});
}
