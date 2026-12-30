import 'dart:async';

import 'package:dio/dio.dart';

import 'cloud_sync_client.dart';

enum OnlineConnectionState { offline, checking, online, revoked }

/// One selected library and login. The caller owns [client] and must replace
/// this connection on login or library change. No edits are retained here.
class OnlineConnection {
  OnlineConnection(
    this.client, {
    this.refresh,
    this.onChanged,
    this.interval = const Duration(seconds: 15),
    this.timeout = const Duration(seconds: 5),
    this.refreshTimeout = const Duration(minutes: 1),
    Stream<bool>? connectivity,
  }) {
    _network = connectivity?.listen((available) {
      if (!available) {
        disconnect();
      } else if (!_suspended && _state == OnlineConnectionState.offline) {
        unawaited(connect());
      }
    }, onError: (Object _) => disconnect());
  }

  final CloudSyncClient client;
  final Duration interval;
  final Duration timeout;
  final Duration refreshTimeout;

  /// Load the current view from the server on each open, even when the
  /// sequence has not advanced. Check current() before publishing any result.
  final Future<void> Function(int latestSeq, bool Function() current)? refresh;

  final void Function(int latestSeq)? onChanged;

  final _changes =
      StreamController<OnlineConnectionState>.broadcast(sync: true);
  StreamSubscription<bool>? _network;
  Timer? _timer;
  CancelToken? _request;
  Future<bool>? _pending;
  var _state = OnlineConnectionState.offline;
  bool _suspended = false;
  bool _disposed = false;
  bool _notifying = false;
  int _epoch = 0;
  int? _latestSeq;

  OnlineConnectionState get state => _state;
  Stream<OnlineConnectionState> get changes => _changes.stream;
  int? get latestSeq => _latestSeq;
  int get epoch => _epoch;
  bool get online => _state == OnlineConnectionState.online && _ownsClient;
  bool get _ownsClient => !_disposed && (client.isCurrent?.call() ?? true);

  /// Capture [epoch] before starting an operation. Neither its result nor its
  /// error belongs to a later visit, including a reconnect to the same library.
  bool isCurrent(int epoch) => epoch == _epoch && online;

  /// Dispatch one online request. A lost acknowledgement is never a reason
  /// to repeat it. The next visit loads the authoritative result instead.
  Future<T> run<T>(Future<T> Function() request) async {
    final visit = _epoch;
    if (!isCurrent(visit)) throw StateError('Cloud library is unavailable');
    final T result;
    try {
      result = await request();
    } catch (error) {
      fail(error, epoch: visit);
      rethrow;
    }
    if (!isCurrent(visit)) throw StateError('Cloud library visit changed');
    return result;
  }

  /// The only way to enable the library. Resume always reads the server first.
  Future<bool> connect() {
    if (_disposed || _state == OnlineConnectionState.revoked) {
      return Future.value(false);
    }
    _suspended = false;
    if (_state == OnlineConnectionState.checking) return _pending!;
    _invalidate();
    return _begin(opening: true);
  }

  /// A heartbeat never starts a new visit or unlocks a disconnected library.
  Future<bool> check() {
    if (_disposed || _state != OnlineConnectionState.online) {
      return Future.value(false);
    }
    return _pending ?? _begin(opening: false);
  }

  Future<bool> _begin({required bool opening}) {
    final visit = _epoch;
    final token = _request = CancelToken();
    final pending = _pending =
        Future.microtask(() => _probe(visit, token, opening: opening));
    if (opening) _set(OnlineConnectionState.checking);
    return pending;
  }

  Future<bool> _probe(int visit, CancelToken token,
      {required bool opening}) async {
    bool current() => visit == _epoch && _ownsClient;
    try {
      if (!current()) return false;
      if (!CloudSyncClient.isOnlineServerUrl(client.baseUrl) ||
          [client.deviceId, client.libraryId, client.generation, client.token]
              .any((value) => value.trim().isEmpty)) {
        throw const CloudAuthRevokedException();
      }
      final me = await client.me(cancelToken: token).timeout(timeout);
      if (!current()) return false;
      final seq = me['latestSeq'];
      if (seq is! int ||
          seq < 0 ||
          me['libraryId'] is! String ||
          me['generation'] is! String ||
          me['deviceId'] is! String) {
        throw const FormatException('Incomplete cloud identity');
      }
      if (me['libraryId'] != client.libraryId ||
          me['generation'] != client.generation ||
          me['deviceId'] != client.deviceId) {
        throw const CloudAuthRevokedException();
      }
      if (opening && refresh != null) {
        await Future.any<void>([
          refresh!(seq, current),
          token.whenCancel.then<void>((_) {}),
        ]).timeout(refreshTimeout);
        if (!current()) return false;
      }
      final previous = _latestSeq;
      _latestSeq = seq;
      if (!opening && previous != seq) onChanged?.call(seq);
      if (opening) {
        if (interval > Duration.zero) {
          _timer = Timer.periodic(interval, (_) => unawaited(check()));
        }
        _set(OnlineConnectionState.online);
      }
      return isCurrent(visit);
    } catch (error) {
      if (visit == _epoch) _block(_isRevoked(error));
      return false;
    } finally {
      if (identical(_request, token)) {
        _pending = null;
        _request = null;
        if (!_ownsClient) disconnect();
      }
    }
  }

  /// Report a failure of a request issued in [epoch]. A stale reply,
  /// cancellation or an ordinary edit conflict must not evict a valid login.
  void fail(Object error, {int? epoch}) {
    if (_disposed || epoch != null && epoch != _epoch) return;
    if (_isRevoked(error)) {
      _block(true);
      return;
    }
    if (error is DioException) {
      final code = error.response?.statusCode;
      if (CancelToken.isCancel(error) ||
          code != null && code >= 400 && code < 500 && code != 408) {
        return;
      }
    }
    disconnect();
  }

  static bool _isRevoked(Object error) {
    if (error is CloudAuthRevokedException) return true;
    if (error is! DioException) return false;
    final status = error.response?.statusCode;
    final data = error.response?.data;
    return status == 401 ||
        status == 403 ||
        status == 409 && data is Map && data['error'] == 'library_changed';
  }

  void disconnect() => _block(false);

  /// Network events while backgrounded must not start a new visit.
  void suspend() {
    _suspended = true;
    disconnect();
  }

  void _block(bool revoked) {
    if (_disposed || _state == OnlineConnectionState.revoked) return;
    _invalidate();
    _set(revoked
        ? OnlineConnectionState.revoked
        : OnlineConnectionState.offline);
  }

  void _invalidate() {
    _epoch++;
    _timer?.cancel();
    _timer = null;
    _request?.cancel();
    _request = null;
    _pending = null;
    _latestSeq = null;
  }

  void _set(OnlineConnectionState next) {
    if (_state == next) return;
    _state = next;
    // A listener can synchronously suspend or dispose while a change is sent.
    if (_notifying) return;
    _notifying = true;
    try {
      OnlineConnectionState sent;
      do {
        sent = _state;
        _changes.add(sent);
      } while (!_disposed && sent != _state);
    } finally {
      _notifying = false;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _invalidate();
    _state = OnlineConnectionState.offline;
    unawaited(_network?.cancel());
    scheduleMicrotask(_changes.close);
  }
}
