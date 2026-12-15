import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:dio/dio.dart';

class SettingsWebDav implements SyncClientBase {
  final files = <String, Uint8List>{};
  bool offline = false;
  bool failUpload = false;

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    if (offline) throw const SocketException('offline');
    return files[remotePath];
  }

  @override
  Future<Never?> writeBytesAtomic(String path, Uint8List data,
      {CancelToken? cancelToken}) async {
    if (failUpload) throw const SocketException('disconnected during upload');
    files[path] = data;
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  String payload(String device) =>
      utf8.decode(files['anx/sync_v2/devices/$device/settings.json']!);
}
