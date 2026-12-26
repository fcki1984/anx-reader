import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/auth/password_hasher.dart';
import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/import/anx_dir_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_cloud_server/storage/comic_archive.dart';
import 'package:anx_cloud_server/storage/epub_metadata.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as shelf_io;

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('data-dir',
        defaultsTo: Platform.environment['ANX_DATA_DIR'] ?? './data',
        help: 'Persistent data directory for SQLite DB, blobs, auth, and backups.')
    ..addFlag('help', abbr: 'h', negatable: false);

  final serveCmd = ArgParser()
    ..addOption('host',
        defaultsTo: Platform.environment['ANX_HOST'] ?? '127.0.0.1')
    ..addOption('port',
        defaultsTo: Platform.environment['ANX_PORT'] ?? '8080')
    ..addOption('web-dir',
        defaultsTo: Platform.environment['ANX_WEB_DIR'])
    ..addOption('foliate-dir',
        defaultsTo: Platform.environment['ANX_FOLIATE_DIR'])
    ..addFlag('secure-cookie',
        defaultsTo: Platform.environment['ANX_SECURE_COOKIE'] == 'true');

  final initAuthCmd = ArgParser()
    ..addOption('password', help: 'Master password (auto-generated if omitted).');

  final importCmd = ArgParser()
    ..addOption('from-anx-dir',
        help: 'Read-only path to existing VPS /webdav/<user>/anx/ or local backup directory.')
    ..addOption('link-mode',
        allowed: ['copy', 'hardlink'],
        defaultsTo: 'copy',
        help: 'copy (safe default) or hardlink (zero extra disk on same VPS filesystem).')
    ..addFlag('dry-run', negatable: false, help: 'Preview import stats without writing.');

  final importFileCmd = ArgParser()
    ..addOption('file', help: 'Local ebook file (.epub/.pdf/.cbz) to import directly on VPS.')
    ..addFlag('hardlink', negatable: false);

  final backupCmd = ArgParser();

  parser
    ..addCommand('serve', serveCmd)
    ..addCommand('init-auth', initAuthCmd)
    ..addCommand('import', importCmd)
    ..addCommand('import-file', importFileCmd)
    ..addCommand('backup', backupCmd);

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
        stdout.writeln('Master password initialized in ${app.auth.authFilePath}');
        if (supplied == null || supplied.isEmpty) {
          stdout.writeln('Generated password (save now, shown once): $password');
        }
      } finally {
        await app.close();
      }

    case 'import':
      final sourceDir = cmd['from-anx-dir'] as String?;
      if (sourceDir == null || sourceDir.trim().isEmpty) {
        stderr.writeln('Missing required option: --from-anx-dir <path>');
        exitCode = 64;
        return;
      }
      final db = CloudDatabase.open(dataDir);
      final blobStore = BlobStore(dataDir);
      try {
        final importer = AnxDirImporter(db: db, blobStore: blobStore);
        final report = await importer.importDirectory(
          sourceDir,
          dryRun: cmd['dry-run'] == true,
          hardlink: cmd['link-mode'] == 'hardlink',
        );
        stdout.writeln(const JsonEncoder.withIndent('  ').convert(report.toJson()));
      } finally {
        db.close();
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
        final file = File(filePath);
        final safeName = p.basename(file.path);
        final format = CloudDatabase.inferFormat(safeName);
        final blob = await blobStore.ingestLocalFile(
          file,
          kind: 'book',
          hardlink: cmd['hardlink'] == true,
        );
        var title = p.basenameWithoutExtension(safeName);
        var author = '';
        String? description;
        StoredBlob? coverBlob;
        if (format == 'epub') {
          final meta = EpubMetadataExtractor.extract(
            await file.readAsBytes(),
            fallbackFileName: safeName,
          );
          title = meta.title;
          author = meta.author;
          description = meta.description;
          if (meta.coverBytes != null && meta.coverBytes!.isNotEmpty) {
            coverBlob = await blobStore.putBytes(
              meta.coverBytes!,
              kind: 'cover',
              originalFileName: 'cover${meta.coverExt ?? '.png'}',
            );
          }
        } else if (format == 'cbz') {
          final cover = ComicArchiveService().extractCover(
            filePath: blobStore.absolutePath(blob.relPath),
            cacheKey: blob.sha256,
          );
          if (cover != null && cover.bytes.isNotEmpty) {
            coverBlob = await blobStore.putBytes(
              cover.bytes,
              kind: 'cover',
              originalFileName: 'cover${cover.ext}',
            );
          }
        }
        final bookKey = SyncKeyBuilder.bookKey(
          fileMd5: blob.md5,
          filePath: 'file/$safeName',
          title: title,
        );
        final nowIso = DateTime.now().toUtc().toIso8601String();
        await db.writeTxn(() {
          db.registerBlob(blob);
          if (coverBlob != null) db.registerBlob(coverBlob);
          final hlc = db.nextServerHlc(nodeId: '_cli_import');
          db.upsertMergedBookInTxn(
            SyncBookRecord(
              bookKey: bookKey,
              fileMd5: blob.md5,
              title: title,
              author: author,
              description: description,
              coverPath: coverBlob != null
                  ? 'cover/${coverBlob.sha256}${coverBlob.ext}'
                  : '',
              filePath: 'file/$safeName',
              rating: 0,
              groupKey: 'group:root',
              createTimeIso: nowIso,
              metaHlc: hlc,
              lastReadPosition: '',
              readingPercentage: 0,
              progressUpdateTimeIso: nowIso,
              progressHlc: HlcTimestamp.zero,
              isDeleted: false,
              deleteHlc: hlc,
            ),
            sourceDevice: '_cli_import',
            fileSha256: blob.sha256,
            coverSha256: coverBlob?.sha256,
            formatOverride: format,
          );
        });
        stdout.writeln(jsonEncode({'ok': true, 'bookKey': bookKey, 'title': title}));
      } finally {
        db.close();
      }

    case 'backup':
      final db = CloudDatabase.open(dataDir);
      try {
        final file = await db.createHotBackup(p.join(dataDir, 'backups'));
        stdout.writeln('Hot backup created: ${file.path} (${await file.length()} bytes)');
      } finally {
        db.close();
      }

    case 'serve':
      final host = cmd['host'] as String;
      final port = int.parse(cmd['port'] as String);
      final app = AnxCloudApp(
        dataDir: dataDir,
        webDir: cmd['web-dir'] as String?,
        foliateDir: cmd['foliate-dir'] as String?,
        secureCookie: cmd['secure-cookie'] == true,
        enableRequestLog: true,
      );
      final server = await shelf_io.serve(app.buildHandler(), host, port);
      server.autoCompress = true;
      stdout.writeln(
        'Anx Cloud Server v2.1.0 listening on http://${server.address.host}:${server.port} (data: $dataDir)',
      );
      if (!app.auth.isPasswordConfigured) {
        stderr.writeln(
          'WARNING: Master password not set yet. Run `anx_cloud_server --data-dir $dataDir init-auth`.',
        );
      }

      Future<void> shutdown(ProcessSignal sig) async {
        stdout.writeln('Received $sig, shutting down cleanly...');
        await server.close();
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
  stdout.writeln('Usage: anx_cloud_server [--data-dir <dir>] <command> [options]');
  stdout.writeln('Commands: serve, init-auth, import, import-file, backup');
  stdout.writeln(parser.usage);
}
