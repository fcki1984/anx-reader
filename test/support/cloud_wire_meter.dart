import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Transparent loopback relay. Count bytes before HTTP parsing, including
/// request/response lines, authentication, cookies, headers and chunk framing.
/// Report the long-lived event stream separately. Never log headers or bodies.
class CloudWireMeter {
  CloudWireMeter._(this.server, this.upstream) {
    server.listen(_accept);
  }

  final ServerSocket server;
  final Uri upstream;
  final _sockets = <Socket>{};
  int sent = 0, received = 0, events = 0;
  bool offline = false;
  bool dropNextReply = false;
  bool abortNextRequest = false;
  final requests = <String>[];
  int streamConnections = 0;
  Future<void> Function(String path)? beforeRequest;

  String get url => 'http://127.0.0.1:${server.port}';
  static Future<CloudWireMeter> open(String upstream) async => CloudWireMeter._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      Uri.parse(upstream));

  void reset() {
    sent = received = events = 0;
    requests.clear();
  }

  void disconnect() {
    for (final socket in _sockets.toList()) {
      socket.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    offline = true;
    await server.close();
    disconnect();
  }

  Future<void> _accept(Socket downstream) async {
    if (offline) {
      downstream.destroy();
      return;
    }
    final peer = await Socket.connect(upstream.host, upstream.port);
    peer.setOption(SocketOption.tcpNoDelay, true);
    downstream.setOption(SocketOption.tcpNoDelay, true);
    var sse = false;
    _sockets.addAll([peer, downstream]);
    void end() {
      downstream.destroy();
      peer.destroy();
      _sockets.removeAll([downstream, peer]);
    }

    // A client cancelling an in-flight request can reset the socket while
    // the relay is writing the reply. Handle the sink as well as the stream.
    for (final socket in [downstream, peer]) {
      unawaited(socket.done.then<void>((_) {}, onError: (Object error) {
        if (error is! SocketException) throw error;
        end();
      }));
    }
    peer.listen((data) {
      if (sse) {
        events += data.length;
      } else {
        received += data.length;
        if (dropNextReply) {
          dropNextReply = false;
          end();
          return;
        }
      }
      downstream.add(data);
    }, onDone: end, onError: (Object _) => end());
    try {
      await for (final data in downstream) {
        final first = latin1.decode(data.sublist(0, min(160, data.length)));
        final match = RegExp(r'^(GET|HEAD|POST|PATCH|PUT|DELETE) (/[^ ?]+)')
            .firstMatch(first);
        if (match != null) {
          final path = match[2]!;
          sse = path == '/api/events';
          if (sse) {
            streamConnections++;
          } else {
            requests.add('${match[1]} $path');
            await beforeRequest?.call(path);
            if (abortNextRequest) {
              abortNextRequest = false;
              end();
              return;
            }
          }
        }
        if (sse) {
          events += data.length;
        } else {
          sent += data.length;
        }
        peer.add(data);
      }
    } on SocketException {
      // Deliberate disconnects exercise SSE replay and uncertain commits.
    } finally {
      end();
    }
  }
}
