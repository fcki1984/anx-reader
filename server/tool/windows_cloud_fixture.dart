// Run with the server package config. Only the CI driver holds the temporary
// password. Neither request bodies nor authorization headers enter the trace.
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf_io.dart' as shelf;

Future<void> main(List<String> args) async {
  final root = Directory(args.single);
  final data = Directory('${root.path}/hub');
  if (data.existsSync()) throw StateError('Expected a new disposable hub');
  final app = AnxCloudApp(dataDir: data.path);
  final events = File('${root.path}/events');
  final input = stdin.transform(utf8.decoder).transform(const LineSplitter());
  final handler = app.buildHandler();
  final server = await shelf.serve((request) async {
    final path = request.url.path;
    if (path.startsWith('api/ai/') ||
        path.startsWith('api/services/test-') ||
        path.startsWith('api/translate') ||
        path.startsWith('api/tts')) {
      events.writeAsStringSync('forbidden\n', mode: FileMode.append);
      throw StateError('No model access in upgrade tests');
    }
    final result = await handler(request);
    if (const {
      'api/sync/pull',
      'api/sync/push',
      'api/sync/progress',
      'api/sync/status',
      'api/auth/login',
      'api/events'
    }.contains(path)) {
      stdout.writeln('Fixture $path HTTP ${result.statusCode}');
      events.writeAsStringSync('$path ${result.statusCode}\n',
          mode: FileMode.append);
    }
    return result;
  }, InternetAddress.loopbackIPv4, 0);
  try {
    await for (final line in input) {
      if (!app.auth.isPasswordConfigured) {
        if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(line))
          throw StateError('Invalid fixture');
        await app.auth.setMasterPassword(line);
        File('${root.path}/ready.json').writeAsStringSync(jsonEncode({
          'url': 'http://127.0.0.1:${server.port}',
          'libraryId': app.db.libraryId,
          'generation': app.db.generation,
        }));
      } else if (line == 'seed' ||
          RegExp(r'^cloud-[a-f0-9]{8}\.cbz$').hasMatch(line)) {
        final file = line == 'seed' ? 'cloud.epub' : line;
        if (app.db.db.select('SELECT 1 FROM books').isNotEmpty) {
          throw StateError('Local library was uploaded');
        }
        await BookImporter(app.db, app.blobStore, app.comics).add(
          fileName: file,
          source: File('${root.path}/$file'),
          device: '_ci',
        );
        events.writeAsStringSync('seeded\n', mode: FileMode.append);
      } else if (line == 'stop') {
        break;
      } else {
        throw StateError('Unknown fixture command');
      }
    }
  } finally {
    await server.close(force: true);
    await app.close();
  }
}
