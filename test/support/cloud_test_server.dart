import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

const cloudTestPassword = 'test-master-password-21';

Future<int> _pickFreePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<void> _waitForServerReady(String baseUrl, Process process) async {
  int? exit;
  unawaited(process.exitCode.then<void>((code) {
    exit = code;
  }));
  // A fresh Dart CLI compiles the service before it binds a port. Allow this
  // separately from the request deadlines exercised by the clients.
  final deadline = DateTime.now().add(const Duration(minutes: 2));
  while (DateTime.now().isBefore(deadline)) {
    if (exit != null) {
      throw StateError('Test server exited during startup (code $exit)');
    }
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/api/health'))
          .timeout(const Duration(seconds: 2));
      if (res.statusCode == 200) return;
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  throw StateError('Anx Cloud test server did not become ready in time');
}

Future<(Process, String)> startCloudTestServer(
    Directory serverTempDir, String directory) async {
  final dataDir = p.join(serverTempDir.path, directory);
  final serverDir = p.join(Directory.current.path, 'server');
  final port = await _pickFreePort();
  final url = 'http://127.0.0.1:$port';

  // Initialize master password hash using the real Dart server CLI.
  final initRes = await Process.run(
    'dart',
    [
      'run',
      'bin/server.dart',
      '--data-dir',
      dataDir,
      'init-auth',
      '--password',
      cloudTestPassword,
    ],
    workingDirectory: serverDir,
  );
  expect(
    initRes.exitCode,
    0,
    reason: 'init-auth failed: ${initRes.stdout}\n${initRes.stderr}',
  );

  // Start the real Anx Cloud Dart server on loopback.
  final process = await Process.start(
    'dart',
    [
      'run',
      'bin/server.dart',
      '--data-dir',
      dataDir,
      'serve',
      '--host',
      '127.0.0.1',
      '--port',
      '$port',
    ],
    workingDirectory: serverDir,
  );
  process.stdout.drain<void>();
  // Include Dart CLI diagnostics on early exit. Drain and discard output
  // once the service is ready so long-running tests do not accumulate logs.
  StringBuffer? startupErrors = StringBuffer();
  final drained = process.stderr.transform(utf8.decoder).forEach((chunk) {
    startupErrors?.write(chunk);
  });
  try {
    await _waitForServerReady(url, process);
    startupErrors = null;
    return (process, url);
  } catch (error, stack) {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await drained;
    Error.throwWithStackTrace(StateError('$error\n$startupErrors'), stack);
  }
}

Future<void> stopCloudTestServer(Process process) async {
  process.kill(ProcessSignal.sigterm);
  await process.exitCode.timeout(
    const Duration(seconds: 5),
    onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      return process.exitCode;
    },
  );
}
