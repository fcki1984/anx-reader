#!/usr/bin/env bash
# Run after flutter pub get and code generation in a checkout with 2.0.8 history.
set -euo pipefail
cd "$(dirname "$0")/.."
base=87018698782831e774ee1494f68a8c961b6acf9e
work=$(mktemp -d .dart_tool/time-compat.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
git show "$base:lib/service/sync/v2/sync_v2_models.dart" >"$work/old_models.dart"
git show "$base:lib/service/sync/v2/sync_v2_merger.dart" |
  sed 's|package:anx_reader/service/sync/v2/sync_v2_models.dart|old_models.dart|' >"$work/old_merge.dart"
cat >"$work/compatibility_test.dart" <<'DART'
import 'package:flutter_test/flutter_test.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'old_models.dart' as old;
import 'old_merge.dart' as legacy;

void main() {
  test('2.0.8 decoder and merger can read new snapshot and contribute offline time', () {
    const cell = 'md5:example|2026-12-10';
    final a = DeviceStateSnapshot.fromJson({
      'deviceId':'a', 'ownReadingTime':{cell:100},
      'readingTimeCleared':{'a':{cell:100}},
    });
    final oldA = old.DeviceStateSnapshot.fromJson(a.toJson());
    final oldB = old.DeviceStateSnapshot.fromJson({
      'deviceId':'b', 'ownReadingTime':{cell:30},
    });
    expect(oldA.ownReadingTime[cell],100);
    final oldResult = legacy.SyncV2Merger.merge(localDeviceId:'b',localState:oldB,
        knownReadingCountersByDevice:{}, remoteStates:[oldA]);
    expect(oldResult.mergedReadingTotals[cell],130);
    final b = DeviceStateSnapshot.fromJson(oldB.toJson());
    expect(b.computeSemanticHash(),oldB.computeSemanticHash());
    final result=SyncV2Merger.merge(localDeviceId:'b',localState:b,
        knownReadingCountersByDevice:oldResult.readingTimeByDevice,remoteStates:[a]);
    expect(result.mergedReadingTotals[cell],30);
    expect(a.computeSemanticHash(),isNot(oldA.computeSemanticHash()));
  });
}
DART
flutter test --no-pub -r expanded "$work/compatibility_test.dart"
