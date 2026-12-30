import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

const _identity = <String, dynamic>{
  'deviceId': 'phone',
  'libraryId': 'books',
  'generation': 'first',
  'latestSeq': 24,
};

Future<CloudSyncClient> _server(
    void Function(HttpRequest request) reply) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((request) {
    request.response.headers.contentType = ContentType.json;
    reply(request);
    unawaited(request.response.close());
  });
  final client = CloudSyncClient(
    baseUrl: 'http://127.0.0.1:${server.port}',
    token: 'synthetic',
    deviceId: 'phone',
    libraryId: 'books',
    generation: 'first',
    useCertificateTrust: false,
  );
  addTearDown(client.close);
  return client;
}

// Deliberately ignore cancellation to exercise late completions after disposal
// or a second login, even if the underlying transport has already buffered them.
class _Probe extends CloudSyncClient {
  _Probe({super.isCurrent})
      : super(
          baseUrl: 'https://synthetic.invalid',
          token: 'synthetic',
          deviceId: 'phone',
          libraryId: 'books',
          generation: 'first',
          useCertificateTrust: false,
        ) {
    addTearDown(close);
  }

  final requests = <CancelToken>[];
  Future<Map<String, dynamic>> Function() reply = () async => _identity;

  @override
  Future<Map<String, dynamic>> me({CancelToken? cancelToken}) {
    requests.add(cancelToken!);
    return reply();
  }
}

void main() {
  test('each reconnect checks the identity then rereads the server before use',
      () async {
    final requests = <String>[];
    var page = 24;
    final client = await _server((req) {
      requests.add('${req.method} ${req.uri.path}');
      expect(req.headers.value('Authorization'), 'Bearer synthetic');
      expect(req.headers.value('X-Anx-Library'), 'books');
      expect(req.headers.value('X-Anx-Generation'), 'first');
      if (req.uri.path == '/api/auth/me') {
        expect(req.headers.value('Cache-Control'), 'no-cache');
        req.response.write(jsonEncode({..._identity, 'latestSeq': page}));
      } else {
        req.response.write(jsonEncode({
          'books': [
            {'bookKey': 'same-book', 'lastReadPosition': 'page-$page'}
          ],
        }));
      }
    });
    final views = <String>[];
    late final OnlineConnection gate;
    gate = OnlineConnection(client, refresh: (seq, current) async {
      expect(gate.online, isFalse);
      final shelf = await client.listBooks();
      expect(current(), isTrue);
      expect(seq, page);
      views.add(shelf.single.record.lastReadPosition);
    });
    addTearDown(gate.dispose);
    final states = <OnlineConnectionState>[];
    gate.changes.listen(states.add);
    expect(await gate.connect(), isTrue);
    final oldVisit = gate.epoch;
    expect(gate.isCurrent(oldVisit), isTrue);
    expect(gate.latestSeq, 24);

    // Lost reply: no replay after reconnect, even with an unchanged sequence.
    gate.fail(const SocketException('lost reply'), epoch: oldVisit);
    expect(gate.online, isFalse);
    expect(gate.latestSeq, isNull);
    expect(await gate.check(), isFalse);
    expect(gate.isCurrent(oldVisit), isFalse);
    expect(await gate.connect(), isTrue);
    gate.disconnect();
    page = 25;
    expect(await gate.connect(), isTrue);
    gate.fail(const CloudAuthRevokedException(), epoch: oldVisit);
    expect(gate.online, isTrue);
    expect(gate.latestSeq, 25);
    expect(views, ['page-24', 'page-24', 'page-25']);
    expect(requests, [
      for (var i = 0; i < 3; i++) ...['GET /api/auth/me', 'GET /api/books'],
    ]);
    expect(states, [
      OnlineConnectionState.checking,
      OnlineConnectionState.online,
      for (var i = 0; i < 2; i++) ...[
        OnlineConnectionState.offline,
        OnlineConnectionState.checking,
        OnlineConnectionState.online,
      ],
    ]);
  });

  test('an unreadable write receipt blocks further edits without replay',
      () async {
    final requests = <String>[];
    final client = await _server((req) {
      requests.add('${req.method} ${req.uri.path}');
      if (req.method == 'PATCH') {
        // The server accepted the request but its JSON reply was truncated.
        req.response.write('{"ok":');
      } else {
        req.response.write(jsonEncode(_identity));
      }
    });
    final gate = OnlineConnection(client);
    addTearDown(gate.dispose);
    Future<void> rename() => client.renameDevice('phone', 'new name');
    await expectLater(gate.run(rename), throwsStateError);
    expect(await gate.connect(), isTrue);
    await expectLater(gate.run(rename),
        throwsA(anyOf(isA<DioException>(), isA<FormatException>())));
    expect(gate.online, isFalse);
    await expectLater(gate.run(rename), throwsStateError);
    expect(await gate.connect(), isTrue);
    expect(requests, [
      'GET /api/auth/me',
      'PATCH /api/devices/phone',
      'GET /api/auth/me',
    ]);
  });

  test('late application replies belong only to the visit that sent them',
      () async {
    final gate = OnlineConnection(_Probe());
    addTearDown(gate.dispose);
    expect(await gate.connect(), isTrue);
    final sent = Completer<String>();
    final delayed = gate.run(() => sent.future);
    gate.disconnect();
    expect(await gate.connect(), isTrue);
    sent.complete('old view');
    await expectLater(delayed, throwsStateError);
    expect(gate.online, isTrue);
    expect(await gate.run(() async => 'new view'), 'new view');
  });

  test(
      'HTML, non-object JSON, bad sequence, oversized and 503 responses block access',
      () async {
    var status = 200;
    var type = ContentType.json;
    var body = '';
    final client = await _server((req) {
      req.response.statusCode = status;
      req.response.headers.contentType = type;
      req.response.write(body);
    });
    final gate = OnlineConnection(client);
    addTearDown(gate.dispose);
    for (final (code, mime, value) in [
      (200, ContentType.html, '<form>Sign in</form>'),
      (200, ContentType.html, jsonEncode(_identity)),
      (200, ContentType.json, '<html/>'),
      (200, ContentType.json, jsonEncode(jsonEncode(_identity))),
      (200, ContentType.json, jsonEncode({..._identity, 'latestSeq': -1})),
      (200, ContentType.json, jsonEncode({..._identity, 'latestSeq': 2.5})),
      (200, ContentType.json, jsonEncode({'latestSeq': 2})),
      (200, ContentType.json, jsonEncode({..._identity, 'extra': 'a' * 65536})),
      (503, ContentType.json, jsonEncode(_identity)),
      (302, ContentType.json, jsonEncode(_identity)),
    ]) {
      status = code;
      type = mime;
      body = value;
      expect(await gate.connect(), isFalse);
      expect(gate.state, OnlineConnectionState.offline);
    }
    status = 200;
    body = jsonEncode(_identity);
    expect(await gate.connect(), isTrue);
  });

  test(
      'revocation and a changed library, generation or device require a new login',
      () async {
    var status = 200;
    Map<String, dynamic> body = _identity;
    final client = await _server((req) {
      req.response.statusCode = status;
      req.response.write(jsonEncode(body));
    });
    for (final (code, change) in [
      (401, <String, String>{}),
      (403, <String, String>{}),
      (409, {'error': 'library_changed'}),
      (200, {'libraryId': 'different'}),
      (200, {'generation': 'restored'}),
      (200, {'deviceId': 'another'}),
    ]) {
      final gate = OnlineConnection(client);
      addTearDown(gate.dispose);
      status = 200;
      body = _identity;
      expect(await gate.connect(), isTrue);
      status = code;
      body = {..._identity, ...change};
      expect(await gate.check(), isFalse);
      expect(gate.state, OnlineConnectionState.revoked);
      final count = client.requestCount;
      gate.disconnect();
      expect(await gate.connect(), isFalse);
      expect(client.requestCount, count);
    }
  });

  test('a late heartbeat or error cannot close a new visit', () async {
    final client = _Probe();
    final gate = OnlineConnection(client);
    addTearDown(gate.dispose);
    expect(await gate.connect(), isTrue);
    final old = Completer<Map<String, dynamic>>();
    client.reply = () => old.future;
    final check = gate.check();
    expect(gate.check(), same(check));
    await Future<void>.delayed(Duration.zero);
    gate.disconnect();
    expect(client.requests.last.isCancelled, isTrue);
    client.reply = () async => {..._identity, 'latestSeq': 25};
    expect(await gate.connect(), isTrue);
    old.completeError(const CloudAuthRevokedException());
    expect(await check, isFalse);
    expect(gate.state, OnlineConnectionState.online);
    expect(gate.latestSeq, 25);
  });

  test('a switched client and a disposed probe never publish a late success',
      () async {
    for (final dispose in [false, true]) {
      var active = true;
      final client = _Probe(isCurrent: () => active);
      final answer = Completer<Map<String, dynamic>>();
      client.reply = () => answer.future;
      final gate = OnlineConnection(client);
      addTearDown(gate.dispose);
      final pending = gate.connect();
      expect(gate.connect(), same(pending));
      await Future<void>.delayed(Duration.zero);
      if (dispose) {
        gate.dispose();
      } else {
        active = false;
      }
      answer.complete(_identity);
      expect(await pending, isFalse);
      expect(gate.state, OnlineConnectionState.offline);
      expect(gate.latestSeq, isNull);
      expect(await gate.connect(), isFalse);
      expect(client.requests, hasLength(1));
    }
  });

  test('a dropped or failed refresh cannot publish the previous view',
      () async {
    final client = _Probe();
    final started = Completer<void>();
    final lateRead = Completer<void>();
    final published = <int>[];
    var attempts = 0;
    final gate = OnlineConnection(client, refresh: (seq, current) async {
      attempts++;
      if (attempts == 1) {
        started.complete();
        await lateRead.future;
      } else if (attempts == 2) {
        throw const SocketException('interrupted');
      }
      if (current()) published.add(seq);
    });
    addTearDown(gate.dispose);
    final first = gate.connect();
    await started.future;
    expect(gate.state, OnlineConnectionState.checking);
    gate.disconnect();
    expect(await first, isFalse);
    expect(await gate.connect(), isFalse);
    expect(gate.state, OnlineConnectionState.offline);
    client.reply = () async => {..._identity, 'latestSeq': 26};
    expect(await gate.connect(), isTrue);
    lateRead.complete();
    await Future<void>.delayed(Duration.zero);
    expect(published, [26]);
  });

  test('a stalled refresh times out and cannot lock out an explicit reconnect',
      () async {
    final first = Completer<void>();
    var attempt = 0;
    bool? lateCurrent;
    final gate = OnlineConnection(_Probe(),
        refreshTimeout: const Duration(milliseconds: 25),
        refresh: (_, current) async {
      if (++attempt == 1) {
        await first.future;
        lateCurrent = current();
      }
    });
    addTearDown(gate.dispose);
    expect(await gate.connect(), isFalse);
    expect(gate.state, OnlineConnectionState.offline);
    expect(await gate.connect(), isTrue);
    first.complete();
    await Future<void>.delayed(Duration.zero);
    expect(lateCurrent, isFalse);
    expect(gate.online, isTrue);
  });

  test('a listener can suspend while opening without starting any request',
      () async {
    final client = _Probe();
    final gate = OnlineConnection(client);
    addTearDown(gate.dispose);
    final states = <OnlineConnectionState>[];
    gate.changes.listen((state) {
      states.add(state);
      if (state == OnlineConnectionState.checking) gate.suspend();
    });
    expect(await gate.connect(), isFalse);
    expect(states,
        [OnlineConnectionState.checking, OnlineConnectionState.offline]);
    expect(client.requests, isEmpty);
  });

  test('link loss stops access synchronously and background blocks re-entry',
      () async {
    final client = _Probe();
    final network = StreamController<bool>.broadcast(sync: true);
    addTearDown(network.close);
    final gate = OnlineConnection(client, connectivity: network.stream);
    addTearDown(gate.dispose);
    expect(await gate.connect(), isTrue);
    network.add(false);
    expect(gate.online, isFalse);
    final next =
        gate.changes.firstWhere((s) => s == OnlineConnectionState.online);
    network.add(true);
    await next;
    expect(client.requests, hasLength(2));
    gate.suspend();
    network.add(false);
    network.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(gate.online, isFalse);
    expect(client.requests, hasLength(2));
    expect(await gate.connect(), isTrue);
    gate.dispose();
    network.add(true);
    expect(await gate.connect(), isFalse);
    expect(client.requests, hasLength(3));
  });

  test('heartbeat times out a stalled service and stops polling offline',
      () async {
    final client = _Probe();
    final gate = OnlineConnection(client,
        interval: const Duration(milliseconds: 10),
        timeout: const Duration(milliseconds: 30));
    addTearDown(gate.dispose);
    expect(await gate.connect(), isTrue);
    final stalled = Completer<Map<String, dynamic>>();
    client.reply = () => stalled.future;
    await gate.changes.firstWhere((s) => s == OnlineConnectionState.offline);
    expect(client.requests.last.isCancelled, isTrue);
    stalled.complete(_identity);
    await Future<void>.delayed(const Duration(milliseconds: 35));
    expect(gate.online, isFalse);
    expect(client.requests, hasLength(2));
  });

  test('edit conflicts and explicit cancellations do not simulate an outage',
      () async {
    final gate = OnlineConnection(_Probe());
    addTearDown(gate.dispose);
    expect(await gate.connect(), isTrue);
    final request = RequestOptions(path: '/api/notes/synthetic');
    gate.fail(DioException.requestCancelled(
        requestOptions: request, reason: 'cancelled'));
    gate.fail(DioException.badResponse(
        statusCode: 409,
        requestOptions: request,
        response: Response(
            requestOptions: request,
            statusCode: 409,
            data: {'error': 'note_changed'})));
    expect(gate.online, isTrue);
    gate.fail(DioException.badResponse(
        statusCode: 409,
        requestOptions: request,
        response: Response(
            requestOptions: request,
            statusCode: 409,
            data: {'error': 'library_changed'})));
    expect(gate.state, OnlineConnectionState.revoked);
  });
}
