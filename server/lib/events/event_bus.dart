import 'dart:async';
import 'dart:convert';

class CloudSyncEvent {
  const CloudSyncEvent({
    required this.seq,
    required this.sourceDevice,
    required this.sourceName,
    required this.changes,
    required this.timestampMs,
  });

  final int seq;
  final String sourceDevice;
  final String sourceName;
  final List<Map<String, dynamic>> changes;
  final int timestampMs;

  Map<String, dynamic> toJson() => {
        'seq': seq,
        'sourceDevice': sourceDevice,
        'sourceName': sourceName,
        'changes': changes,
        'timestampMs': timestampMs,
      };

  String toSseFrame() =>
      'id: $seq\nevent: sync\ndata: ${jsonEncode(toJson())}\n\n';
}

/// Fan-out broadcaster for real-time SSE notifications across connected
/// Web tabs and native Android/Windows clients.
class CloudEventBus {
  final Map<StreamController<String>, String?> _clients = {};
  Timer? _keepaliveTimer;

  int get activeSubscriberCount => _clients.length;

  void startKeepalive({Duration interval = const Duration(seconds: 25)}) {
    _keepaliveTimer?.cancel();
    _keepaliveTimer = Timer.periodic(interval, (_) {
      for (final c in _clients.keys.toList()) {
        if (!c.isClosed) {
          c.add(': keepalive ${DateTime.now().millisecondsSinceEpoch}\n\n');
        }
      }
    });
  }

  Stream<List<int>> subscribe({
    List<CloudSyncEvent> replayEvents = const [],
    required int currentSeq,
    int? resumeFrom,
    String? ignoreDevice,
  }) {
    late StreamController<String> controller;
    controller = StreamController<String>(
      onCancel: () {
        _clients.remove(controller);
        if (!controller.isClosed) {
          unawaited(controller.close());
        }
      },
    );
    _clients[controller] = ignoreDevice;

    // Give EventSource a resume cursor even if the network drops before
    // the first write. Do not acknowledge any queued replay in advance.
    final resume = replayEvents.isEmpty
        ? currentSeq
        : (resumeFrom ?? replayEvents.first.seq - 1);
    controller.add(
      'id: $resume\nretry: 1000\nevent: ready\ndata: ${jsonEncode({
            'latestSeq': currentSeq
          })}\n\n',
    );
    for (final ev in replayEvents) {
      if (ev.sourceDevice != ignoreDevice) controller.add(ev.toSseFrame());
    }
    return controller.stream.map(utf8.encode);
  }

  void publish(CloudSyncEvent event) {
    if (_clients.isEmpty) return;
    final frame = event.toSseFrame();
    for (final c in _clients.keys.toList()) {
      if (c.isClosed) {
        _clients.remove(c);
        continue;
      }
      if (event.sourceDevice != _clients[c]) c.add(frame);
    }
  }

  Future<void> close() async {
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    for (final c in _clients.keys.toList()) {
      if (!c.isClosed) await c.close();
    }
    _clients.clear();
  }
}
