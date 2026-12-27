import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:path/path.dart' as p;

class ServiceKeyUnavailable implements Exception {
  const ServiceKeyUnavailable();
}

/// The server's key stays outside the SQLite backup. A missing key on
/// restore is an error, never a request to silently generate a replacement.
class ServiceVault {
  ServiceVault(String directory)
      : _file = File(p.join(directory, 'secrets', 'services.key'));
  final File _file;
  final _cipher = DartAesGcm.with256bits();
  SecretKeyData _key({required bool create}) {
    if (!_file.existsSync() && create) {
      _file.parent.createSync(recursive: true);
      if (Platform.isLinux || Platform.isMacOS) {
        if (Process.runSync('chmod', ['700', _file.parent.path]).exitCode !=
            0) {
          throw StateError('Cannot secure the service key directory');
        }
      }
      final rng = Random.secure();
      _file.createSync(exclusive: true);
      if ((Platform.isLinux || Platform.isMacOS) &&
          Process.runSync('chmod', ['600', _file.path]).exitCode != 0) {
        throw StateError('Cannot secure the service key file');
      }
      _file.writeAsBytesSync(List.generate(32, (_) => rng.nextInt(256)),
          flush: true);
    }
    if (!_file.existsSync() || _file.lengthSync() != 32) {
      throw const ServiceKeyUnavailable();
    }
    return SecretKeyData(_file.readAsBytesSync());
  }

  Map<String, dynamic> seal(Map<String, dynamic> settings) {
    final box = _cipher.encryptSync(utf8.encode(jsonEncode(settings)),
        secretKeyData: _key(create: true));
    return {'version': 1, 'sealed': base64Encode(box.concatenation())};
  }

  Map<String, dynamic> open(Map<String, dynamic> stored) {
    try {
      final box = SecretBox.fromConcatenation(
          base64Decode(stored['sealed'] as String),
          nonceLength: _cipher.nonceLength,
          macLength: _cipher.macAlgorithm.macLength);
      final plain =
          _cipher.decryptSync(box, secretKeyData: _key(create: false));
      return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    } on Object {
      throw const ServiceKeyUnavailable();
    }
  }
}
