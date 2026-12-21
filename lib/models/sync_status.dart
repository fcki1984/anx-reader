import 'package:freezed_annotation/freezed_annotation.dart';
part 'sync_status.freezed.dart';

class SyncBookFile {
  const SyncBookFile(
      {required this.title, required this.bytes, required this.comic});
  final String title;
  final int? bytes;
  final bool comic;

  @override
  bool operator ==(Object other) =>
      other is SyncBookFile &&
      other.title == title &&
      other.bytes == bytes &&
      other.comic == comic;

  @override
  int get hashCode => Object.hash(title, bytes, comic);
}

@freezed
abstract class SyncStatusModel with _$SyncStatusModel {
  const factory SyncStatusModel({
    @Default(true) bool directoryKnown,
    @Default({}) Map<int, SyncBookFile> remoteDetails,
    required List<int> localOnly,
    required List<int> remoteOnly,
    required List<int> both,
    required List<int> nonExistent,
    required List<int> downloading,
    required List<int> uploading,
  }) = _SyncStatusModel;
}
