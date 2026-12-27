import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// PBKDF2-HMAC-SHA256 password hashing with constant-time comparison.
abstract final class PasswordHasher {
  static const int defaultIterations = 120000;
  static const int keyLength = 32;

  static String hashPassword(String password,
      {int iterations = defaultIterations}) {
    final rng = Random.secure();
    final salt =
        Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    final derived = _pbkdf2(utf8.encode(password), salt, iterations, keyLength);
    return 'pbkdf2_sha256\$$iterations\$${base64UrlEncode(salt)}\$${base64UrlEncode(derived)}';
  }

  static bool verifyPassword(String password, String encoded) {
    final parts = encoded.split(r'$');
    if (parts.length != 4 || parts[0] != 'pbkdf2_sha256') return false;
    final iterations = int.tryParse(parts[1]);
    if (iterations == null || iterations < 10000) return false;
    try {
      final salt = base64Url.decode(parts[2]);
      final expected = base64Url.decode(parts[3]);
      if (salt.length != 16 || expected.length != keyLength) return false;
      final actual =
          _pbkdf2(utf8.encode(password), salt, iterations, keyLength);
      return constantTimeEquals(actual, expected);
    } catch (_) {
      return false;
    }
  }

  static String randomToken({int bytes = 32, String prefix = ''}) {
    final rng = Random.secure();
    final raw =
        Uint8List.fromList(List<int>.generate(bytes, (_) => rng.nextInt(256)));
    return '$prefix${base64UrlEncode(raw).replaceAll('=', '')}';
  }

  static String sha256Hex(String input) =>
      sha256.convert(utf8.encode(input)).toString();

  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static Uint8List _pbkdf2(
    List<int> password,
    List<int> salt,
    int iterations,
    int dkLen,
  ) {
    final hmac = Hmac(sha256, password);
    const hLen = 32;
    final numBlocks = (dkLen + hLen - 1) ~/ hLen;
    final output = Uint8List(numBlocks * hLen);

    for (var block = 1; block <= numBlocks; block++) {
      final blockBytes = Uint8List(salt.length + 4);
      blockBytes.setAll(0, salt);
      blockBytes[salt.length] = (block >> 24) & 0xff;
      blockBytes[salt.length + 1] = (block >> 16) & 0xff;
      blockBytes[salt.length + 2] = (block >> 8) & 0xff;
      blockBytes[salt.length + 3] = block & 0xff;

      var u = Uint8List.fromList(hmac.convert(blockBytes).bytes);
      final t = Uint8List.fromList(u);
      for (var i = 1; i < iterations; i++) {
        u = Uint8List.fromList(hmac.convert(u).bytes);
        for (var j = 0; j < hLen; j++) {
          t[j] ^= u[j];
        }
      }
      output.setAll((block - 1) * hLen, t);
    }
    return Uint8List.sublistView(output, 0, dkLen);
  }
}
