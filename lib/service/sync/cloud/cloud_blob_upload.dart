part of 'cloud_sync_client.dart';

/// Share the request budget between concurrent copies and original repairs.
class _BlobUploadSlots {
  static const limit = 3;
  int _available = limit;
  final _waiting = <Completer<void>>[];

  Future<T> run<T>(Future<T> Function() work) async {
    if (_available > 0) {
      _available--;
    } else {
      final ready = Completer<void>();
      _waiting.add(ready);
      await ready.future;
    }
    try {
      return await work();
    } finally {
      if (_waiting.isEmpty) {
        _available++;
      } else {
        _waiting.removeAt(0).complete();
      }
    }
  }
}

typedef _BlobUploadStatus = ({
  String state,
  Map<int, String> received,
  Map<String, dynamic> body,
});

class _BlobUpload {
  _BlobUpload(
      this.client, this.file, this.length, this.digest, this.kind, this.name,
      {this.purpose = 'blob', this.bookKey, this.onProgress, this.cancelToken});

  static const threshold = 32 * 1024 * 1024;
  static const _chunk = 8 * 1024 * 1024;
  static final _sha = RegExp(r'^[0-9a-f]{64}$');
  final CloudSyncClient client;
  final File file;
  final int length;
  final String digest, kind, name;
  final String purpose;
  final String? bookKey;
  final ProgressCallback? onProgress;
  final CancelToken? cancelToken;

  int get _count => (length + _chunk - 1) ~/ _chunk;
  int _end(int index) => ((index + 1) * _chunk).clamp(0, length);
  late final _metadata = {
    'purpose': purpose,
    'fileName': name,
    'sizeBytes': length,
    if (digest.isNotEmpty) 'sha256': digest,
    if (purpose == 'blob') 'kind': kind,
    if (purpose == 'blob' && bookKey != null && bookKey!.isNotEmpty)
      'bookKey': bookKey,
  };

  // A fresh client can find the same staged parts without a local sidecar.
  // Never reuse them across a restore, login or a change of destination.
  late final _id = sha256
      .convert(utf8.encode(jsonEncode([
        client.libraryId,
        client.generation,
        client.deviceId,
        client.token,
        _metadata,
      ])))
      .toString();
  String get _path => '/api/uploads/$_id';

  final _requests = CancelToken();
  void _check() {
    client._checkCurrent();
    if (cancelToken?.cancelError case final error?) throw error;
    if (_requests.cancelError case final error?) throw error;
  }

  Future<Map<String, dynamic>> run() async {
    _check();
    if (length > 2 << 30 ||
        name.toLowerCase().endsWith('.txt') && length > 32 << 20 ||
        !_sha.hasMatch(digest)) {
      throw const FormatException('Invalid cloud blob size or SHA-256');
    }
    final subscription = cancelToken?.whenCancel.asStream().listen((error) {
      if (!_requests.isCancelled) _requests.cancel(error);
    });
    try {
      var status = await _request('PUT');
      var priorImportReceipt =
          purpose == 'import' && status.state == 'completed';
      if (status.state == 'completed') {
        // A retained receipt can outlive a garbage-collected or damaged blob.
        final key = bookKey;
        final importResult = status.body['result'];
        final importKey = importResult is Map ? importResult['bookKey'] : null;
        final importedBook = purpose == 'import' && importKey is String
            ? await client.lookupBook(importKey)
            : null;
        final present = purpose == 'import'
            ? importedBook != null &&
                !importedBook.record.isDeleted &&
                importedBook.blob.fileSha256 == digest
            : purpose == 'blob' &&
                    kind == 'book' &&
                    key != null &&
                    key.isNotEmpty
                ? await client.verifyBookCopy(key, digest)
                : (await client.checkBlobs(sha256s: [digest]))
                    .presentSha256s
                    .contains(digest);
        _check();
        if (!present) {
          await _discard();
          status = await _request('PUT');
          priorImportReceipt = false;
        }
      }
      // Only a new upload call can restart failed finalization. Polling a
      // full database must not repeatedly assemble the same original.
      if (status.state == 'uploading' ||
          status.state == 'failed' && status.body['retryable'] == true) {
        await _transfer(status);
        status = await _request('POST', suffix: '/commit');
      }
      final timer = Stopwatch()..start();
      var waitMs = 250;
      while (status.state == 'processing') {
        if (timer.elapsed > const Duration(minutes: 10)) {
          throw DioException.receiveTimeout(
            requestOptions: RequestOptions(path: _path),
            timeout: timer.elapsed,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: waitMs));
        waitMs = (waitMs * 2).clamp(250, 2000);
        status = await _request('GET');
      }
      if (status.state == 'failed') {
        // Return the same queue error as the direct endpoint. A later sync
        // may start again after a disk or edition problem has been resolved.
        if (status.body['retryable'] != true) await _tryDiscard();
        final code = status.body['status'];
        client._expectJsonMap(Response<dynamic>(
          requestOptions: RequestOptions(path: _path),
          statusCode: code is int && code >= 400 && code <= 599 ? code : 500,
          data: status.body,
        ));
      }
      final result = status.body['result'];
      if (status.state != 'completed' ||
          result is! Map<String, dynamic> ||
          purpose == 'blob' &&
              (result['sha256'] != digest || result['sizeBytes'] != length)) {
        throw const FormatException('Invalid cloud blob receipt');
      }
      _check();
      if (_confirmed != length) onProgress?.call(length, length);
      return priorImportReceipt && result['alreadyExists'] != true
          ? {...result, 'alreadyExists': true}
          : result;
    } catch (_) {
      if (cancelToken?.isCancelled == true) await _tryDiscard();
      rethrow;
    } finally {
      await subscription?.cancel();
    }
  }

  Future<void> _discard() => client._uploadSlots.run(() async {
        client._checkCurrent();
        final response = await client._dio.delete<dynamic>(_path);
        client._checkCurrent();
        if (response.statusCode != 404 &&
            client._expectJsonMap(response)['cancelled'] != true) {
          throw const FormatException('Invalid upload cancellation');
        }
      });

  Future<void> _tryDiscard() async {
    try {
      await _discard();
    } catch (_) {
      // Preserve the original failure. Unreachable jobs expire server-side.
    }
  }

  // Read only the given range. Hashing and upload each use a file stream,
  // so even three concurrent parts never need three 8 MiB buffers.
  Stream<List<int>> _range(int index) =>
      file.openRead(index * _chunk, _end(index)).map((bytes) {
        _check();
        return bytes;
      });

  Future<String> _hash(int index) async =>
      (await sha256.bind(_range(index)).first).toString();

  int _confirmed = 0;
  void _acknowledge(int index) {
    _check();
    _confirmed += _end(index) - index * _chunk;
    onProgress?.call(_confirmed, length);
  }

  Future<void> _transfer(_BlobUploadStatus status) async {
    final received = status.received;
    if (status.state == 'failed' && received.length != _count) {
      throw const FormatException('Incomplete cloud upload awaiting commit');
    }
    // Check *all* previously received parts before sending any missing ones.
    for (final entry in received.entries) {
      if (await _hash(entry.key) != entry.value) {
        if (status.state == 'uploading') await _tryDiscard();
        throw const FormatException('Staged cloud part does not match file');
      }
      _acknowledge(entry.key);
    }
    if (received.length == _count) return;
    var next = 0;
    Future<void> worker() async {
      try {
        while (next < _count) {
          _check();
          final index = next++;
          if (received.containsKey(index)) continue;
          final hash = await _hash(index);
          final status = await _request('PUT',
              suffix: '/parts/$index', index: index, hash: hash);
          if (status.received[index] != hash) {
            throw const FormatException('Invalid cloud part receipt');
          }
          _acknowledge(index);
        }
      } catch (error) {
        if (!_requests.isCancelled) _requests.cancel(error);
        rethrow;
      }
    }

    await Future.wait(List.generate(_BlobUploadSlots.limit, (_) => worker()));
  }

  static bool _transient(DioException error) {
    final status = error.response?.statusCode;
    if (status == 429 || status == 400) {
      final body = error.response?.data;
      return body is Map &&
          body['error'] ==
              (status == 429 ? 'upload_busy' : 'upload_interrupted');
    }
    if (status != null) {
      return const {408, 500, 502, 503, 504, 520, 521, 522, 523, 524}
          .contains(status);
    }
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.connectionError =>
        true,
      DioExceptionType.unknown =>
        error.error is SocketException || error.error is HttpException,
      _ => false,
    };
  }

  Future<_BlobUploadStatus> _request(String method,
      {String suffix = '', int? index, String? hash}) async {
    for (var attempt = 0;; attempt++) {
      _check();
      try {
        return await client._uploadSlots.run(() async {
          _check();
          var sent = 0;
          final response = await client._dio.request<dynamic>(
            '$_path$suffix',
            data: index != null
                ? _range(index)
                : method == 'PUT'
                    ? _metadata
                    : null,
            options: Options(
              method: method,
              headers: index == null
                  ? null
                  : {
                      HttpHeaders.contentLengthHeader:
                          _end(index) - index * _chunk,
                      HttpHeaders.contentTypeHeader: 'application/octet-stream',
                      'X-Anx-Chunk-Sha256': hash,
                    },
              sendTimeout: const Duration(minutes: 10),
              receiveTimeout: const Duration(minutes: 2),
            ),
            cancelToken: _requests,
            onSendProgress: index == null
                ? null
                : (bytes, _) {
                    client._bytesSent += bytes - sent;
                    sent = bytes;
                  },
          );
          _check();
          return _decode(client._expectJsonMap(response));
        });
      } on DioException catch (error) {
        _check();
        if (method == 'PUT' &&
            index == null &&
            const {404, 405, 501}.contains(error.response?.statusCode)) {
          // A legacy gateway might reject a whole-book retry after consuming
          // its full body. Keep the local original and report unsupported.
          throw UnsupportedError('Anx Cloud does not support chunked uploads');
        }
        if (!_transient(error)) rethrow;
        final reconcile = index != null || method == 'POST';
        if (!reconcile && attempt >= 2) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 200 << attempt));
        if (reconcile) {
          // The server might already have accepted the part or commit.
          final current = await _request('GET');
          if (purpose == 'import' && method == 'POST') {
            // A lost import commit acknowledgement is reconciled by reading
            // the durable receipt. Never issue the online mutation twice in
            // this call; a later user retry starts by reading the same task.
            if (current.state == 'uploading') rethrow;
            return current;
          }
          if (current.state != 'uploading' ||
              index != null && current.received.containsKey(index)) {
            return current;
          }
          if (attempt >= 2) rethrow;
        }
      }
    }
  }

  _BlobUploadStatus _decode(Map<String, dynamic> body) {
    final state = body['state'];
    final parts = body['received'];
    if (body['id'] != _id ||
        body['purpose'] != purpose ||
        body['fileName'] != name ||
        body['sizeBytes'] != length ||
        body['chunkSize'] != _chunk ||
        parts is! List ||
        parts.length > _count ||
        (state == 'processing' || state == 'completed') &&
            parts.length != _count ||
        state is! String ||
        !const {'uploading', 'processing', 'completed', 'failed'}
            .contains(state)) {
      throw const FormatException('Invalid cloud upload status');
    }
    final received = <int, String>{};
    for (final part in parts) {
      if (part is! Map) throw const FormatException('Invalid cloud part');
      final index = part['index'];
      final hash = part['sha256'];
      if (index is! int ||
          index < 0 ||
          index >= _count ||
          received.containsKey(index) ||
          hash is! String ||
          !_sha.hasMatch(hash)) {
        throw const FormatException('Invalid cloud part');
      }
      received[index] = hash;
    }
    return (state: state, received: received, body: body);
  }
}
