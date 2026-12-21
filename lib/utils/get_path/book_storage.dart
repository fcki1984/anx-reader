import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

/// Query the volume that will receive the books, including custom locations.
/// An unsupported device or a failed query must not look like a full drive.
Future<int?> availableBookBytes() => availableStorageBytes(getFileDir().path);

Future<int?> availableStorageBytes(String path) async {
  try {
    if (Platform.isWindows) {
      return await Isolate.run(() => _windowsAvailableBytes(path));
    }
    if (Platform.isAndroid) {
      return await const MethodChannel('com.anxcye.anx_reader/book_storage')
          .invokeMethod<int>('availableBytes', path);
    }
  } catch (_) {
    return null;
  }
  return null;
}

int? _windowsAvailableBytes(String path) {
  final getSpace = DynamicLibrary.open('kernel32.dll').lookupFunction<
      Int32 Function(
          Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(
          Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)>(
    'GetDiskFreeSpaceExW',
  );
  return using((arena) {
    final available = arena<Uint64>();
    final ok = getSpace(
        path.toNativeUtf16(allocator: arena), available, nullptr, nullptr);
    return ok == 0 ? null : available.value;
  });
}
