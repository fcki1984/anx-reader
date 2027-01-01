import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/auth/password_hasher.dart';
import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_cloud_server/storage/comic_archive.dart';
import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/storage/hot_backups.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'package:anx_cloud_server/storage/library_gc.dart';
import 'package:anx_cloud_server/services/service_vault.dart';
import 'package:anx_cloud_server/version.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as shelf_io;

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('data-dir',
        defaultsTo: Platform.environment['ANX_DATA_DIR'] ?? './data',
        help:
            'Persistent data directory for SQLite DB, blobs, auth, and backups.')
    ..addFlag('help', abbr: 'h', negatable: false);

  final serveCmd = ArgParser()
    ..addOption('host',
        defaultsTo: Platform.environment['ANX_HOST'] ?? '127.0.0.1')
    ..addOption('port', defaultsTo: Platform.environment['ANX_PORT'] ?? '8080')
    ..addOption('web-dir', defaultsTo: Platform.environment['ANX_WEB_DIR'])
    ..addOption('foliate-dir',
        defaultsTo: Platform.environment['ANX_FOLIATE_DIR'])
    ..addFlag('secure-cookie',
        defaultsTo: Platform.environment['ANX_SECURE_COOKIE'] == 'true');

  final initAuthCmd = ArgParser()
    ..addOption('password',
        help: 'Master password (auto-generated if omitted).');

  final importFileCmd = ArgParser()
    ..addOption('file',
        help:
            'Local ebook file (.epub/.pdf/.cbz/.txt/.md/.markdown/.mobi/.azw3/.fb2/.fb2.zip) to import directly on VPS.')
    ..addFlag('hardlink', negatable: false);

  final gcCmd = ArgParser()
    ..addMultiOption('keep-backup',
        splitCommas: false,
        help: 'Additional retained SQLite snapshot outside backups/.')
    ..addOption('confirm', help: 'Apply the exact reviewed offline preview.');
  final backupCmd = ArgParser()
    ..addOption('to',
        help:
            'New full recovery directory. Omit for a database-only snapshot.');
  final restoreCmd = ArgParser()
    ..addOption('from',
        help: 'Full recovery directory. --data-dir must not exist.');

  parser
    ..addCommand('serve', serveCmd)
    ..addCommand('init-auth', initAuthCmd)
    ..addCommand('import-file', importFileCmd)
    ..addCommand('gc', gcCmd)
    ..addCommand('backup', backupCmd)
    ..addCommand('restore', restoreCmd);

  final ArgResults results;
  try {
    results = parser.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('Error: ${e.message}');
    _printUsage(parser);
    exitCode = 64;
    return;
  }

  if (results['help'] == true || results.command == null) {
    if (results['help'] != true && results.rest.isNotEmpty) exitCode = 64;
    _printUsage(parser);
    return;
  }

  final dataDir = p.normalize(results['data-dir'] as String);
  final cmd = results.command!;

  switch (cmd.name) {
    case 'init-auth':
      final app = AnxCloudApp(dataDir: dataDir);
      try {
        final supplied = cmd['password'] as String?;
        final password = (supplied != null && supplied.isNotEmpty)
            ? supplied
            : PasswordHasher.randomToken(bytes: 24);
        await app.auth.setMasterPassword(password);
        stdout
            .writeln('Master password initialized in ${app.auth.authFilePath}');
        if (supplied == null || supplied.isEmpty) {
          stdout
              .writeln('Generated password (save now, shown once): $password');
        }
      } finally {
        await app.close();
      }

    case 'import-file':
      final filePath = cmd['file'] as String?;
      if (filePath == null || !File(filePath).existsSync()) {
        stderr.writeln('File not found: $filePath');
        exitCode = 64;
        return;
      }
      final db = CloudDatabase.open(dataDir);
      final blobStore = BlobStore(dataDir);
      try {
        final result = await BookImporter(db, blobStore, ComicArchiveService())
            .add(
                source: File(filePath),
                fileName: filePath,
                device: '_cli_import',
                hardlink: cmd['hardlink'] == true);
        stdout.writeln(jsonEncode({
          'ok': true,
          'added': result.added,
          'bookKey': result.book.record.bookKey,
          'title': result.book.record.title,
          'deleted': result.book.record.isDeleted
        }));
      } on Object catch (e) {
        _failOperation('File import', e);
      } finally {
        db.close();
      }

    case 'gc':
      final confirm = cmd['confirm'] as String?;
      if (!results.wasParsed('data-dir') ||
          dataDir.trim().isEmpty ||
          cmd.rest.isNotEmpty ||
          confirm != null && !RegExp(r'^[a-f0-9]{64}$').hasMatch(confirm)) {
        stderr.writeln(
            'Use --data-dir DIR gc [--keep-backup FILE] [--confirm FINGERPRINT].');
        exitCode = 64;
        return;
      }
      try {
        final report = await LibraryGc.run(dataDir,
            confirm: confirm,
            keepBackups: cmd['keep-backup'] as List<String>);
        stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
        if (confirm == null) {
          stderr.writeln('Preview only. Stop the server, keep all SQLite '
              'backups in backups/ or specify --keep-backup, and review the '
              'files before using --confirm ${report['fingerprint']}.');
        }
      } on Object catch (e) {
        _failOperation('Offline cleanup', e);
      }

    case 'backup':
      if (!File(p.join(dataDir, 'db', 'anx_cloud.db')).existsSync()) {
        stderr.writeln('No cloud database in --data-dir');
        exitCode = 1;
        return;
      }
      CloudDatabase? db;
      try {
        db = CloudDatabase.open(dataDir);
        final destination = cmd['to'] as String?;
        if (destination == null) {
          final file = await HotBackups.createManualSnapshot(db);
          stdout.writeln(
              'SQLite only (no originals, assets or service key): ${file.path} (${await file.length()} bytes)');
        } else {
          await LibraryBackup.create(db, destination);
          stdout.writeln(
              'Full recovery directory created: $destination. Keep it private.');
          final known = db.getMeta('catalogue_only');
          if (known.isNotEmpty && (jsonDecode(known) as Map).isNotEmpty) {
            stdout.writeln(
                'Metadata-only comics (archive never uploaded): ${(jsonDecode(known) as Map).length}');
          }
        }
      } on Object catch (e) {
        _failOperation('Backup', e);
      } finally {
        db?.close();
      }

    case 'restore':
      final source = cmd['from'] as String?;
      if (source == null || source.trim().isEmpty) {
        stderr.writeln('Missing --from <recovery directory>');
        exitCode = 64;
        return;
      }
      try {
        await LibraryBackup.restore(source, dataDir);
        stdout.writeln(
            'Verified and restored to $dataDir. Sign in again on each device.');
      } on Object catch (e) {
        _failOperation('Restore', e);
      }

    case 'serve':
      final host = cmd['host'] as String;
      final port = int.parse(cmd['port'] as String);
      final app = AnxCloudApp(
        dataDir: dataDir,
        webDir: cmd['web-dir'] as String?,
        foliateDir: cmd['foliate-dir'] as String?,
        secureCookie: cmd['secure-cookie'] == true,
        // Book paths, quotes, and search terms must not appear in logs.
        enableRequestLog: false,
        trustedProxy: Platform.environment['ANX_TRUSTED_PROXY'],
      );
      final server = await shelf_io.serve(app.buildHandler(), host, port);
      server.autoCompress = true;
      stdout.writeln(
        'Anx Cloud Server v$cloudVersion listening on http://${server.address.host}:${server.port} (data: $dataDir)',
      );
      if (!app.auth.isPasswordConfigured) {
        stderr.writeln(
          'WARNING: Master password not set yet. Run `anx_cloud_server --data-dir $dataDir init-auth`.',
        );
      }

      bool closing = false;
      Future<void> shutdown(ProcessSignal sig) async {
        if (closing) return;
        closing = true;
        stdout.writeln('Received $sig, shutting down cleanly...');
        final stopped = server.close();
        // Streaming clients can keep a socket for the lifetime of the app.
        await app.eventBus.close();
        // HttpServer.close() has a wider declared type than the concrete
        // Future<ServerSocket>. Avoid registering a mismatched timeout callback.
        try {
          await stopped.timeout(const Duration(seconds: 20));
        } on TimeoutException {
          await server.close(force: true);
        }
        await app.close();
        exit(0);
      }

      ProcessSignal.sigint.watch().listen(shutdown);
      if (!Platform.isWindows) {
        ProcessSignal.sigterm.watch().listen(shutdown);
      }
  }
}

void _printUsage(ArgParser parser) {
  stdout.writeln('Anx Cloud Server CLI');
  stdout.writeln(
      'Usage: anx_cloud_server [--data-dir <dir>] <command> [options]');
  stdout.writeln(
      'Commands: serve, init-auth, import-file, backup, restore, gc');
  stdout.writeln('import-file --file EBOOK [--hardlink]');
  stdout.writeln(
      'backup [--to NEW_DIRECTORY] | restore --from RECOVERY_DIRECTORY');
  stdout.writeln(
      '--data-dir DIR gc [--keep-backup FILE] [--confirm FINGERPRINT] (offline)');
  stdout.writeln(parser.usage);
}

// Never print fragments of failed JSON payloads or credentials.
void _failOperation(String operation, Object error) {
  final reason = switch (error) {
    ServiceKeyUnavailable() => 'Missing or mismatched service key',
    FormatException(source: null, :final message) => message,
    StateError(:final message) => message,
    FileSystemException(:final message, :final path) => '$message ($path)',
    _ => 'Invalid input or storage error (${error.runtimeType})'
  };
  stderr.writeln('$operation failed: $reason');
  exitCode = 1;
}
