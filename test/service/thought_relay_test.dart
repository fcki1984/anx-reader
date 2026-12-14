import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const a = HlcTimestamp(wallTimeMs: 100, counter: 0, nodeId: 'a');
  const b = HlcTimestamp(wallTimeMs: 200, counter: 0, nodeId: 'b');
  const c = HlcTimestamp(wallTimeMs: 300, counter: 0, nodeId: 'c');
  final before = ThoughtVersions.initial(a, 'before');
  // 1.19.5 preserves the winning clock even when it combines two texts.
  final relay = SyncNoteRecord.fromJson({
    'type': 'thought:v1:user:1',
    'readerNoteHlc': b.encode(),
    'readerNote': 'after\n---\nbefore',
  }).history;

  test('Same revision uses the confirmed value even when it is a deletion', () {
    for (final value in ['after', null, 'a handwritten\n---\nseparator']) {
      final edited = before.write(b, value);
      for (final merged in [edited.merge(relay), relay.merge(edited)]) {
        expect(merged.toJson(), edited.toJson());
        expect(merged.deleted, value == null);
        expect(merged.pending, isFalse);
      }
    }
  });

  test('A third device may relay an old copy alongside an independent edit',
      () {
    final edited = before.write(b, 'after');
    final independent = before.write(c, 'my offline edit');
    final intermediate =
        ThoughtVersions.fromJson(relay.merge(independent).toJson());
    for (final merged in [
      intermediate.merge(edited),
      edited.merge(intermediate),
      edited.merge(independent).merge(relay),
      relay.merge(edited).merge(independent),
    ]) {
      expect(merged.pending, isTrue);
      expect(merged.heads, {b: 'after', c: 'my offline edit'});
      expect(merged.toJson(), edited.merge(independent).toJson());
    }
  });
}
