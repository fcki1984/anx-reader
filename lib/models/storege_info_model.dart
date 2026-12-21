import 'dart:io';
import 'dart:math';

typedef StorageFile = ({File file, int bytes});

class StorageInfoModel {
  final int databaseSize;
  final List<StorageFile> books;
  final List<StorageFile> fonts;
  final List<StorageFile> covers;
  final int cacheSize;
  final int clearableCacheSize;
  final int logSize;

  StorageInfoModel({
    required this.databaseSize,
    required this.books,
    required this.fonts,
    required this.cacheSize,
    required this.clearableCacheSize,
    required this.logSize,
    required this.covers,
  });

  int _sum(List<StorageFile> files) =>
      files.fold(0, (n, item) => n + item.bytes);
  late final int booksSize = _sum(books);
  late final int fontSize = _sum(fonts);
  late final int coverSize = _sum(covers);

  String get databaseSizeStr => formatSize(databaseSize);
  String get booksSizeStr => formatSize(booksSize);
  String get fontSizeStr => formatSize(fontSize);
  String get cacheSizeStr => formatSize(cacheSize);
  String get clearableCacheSizeStr => formatSize(clearableCacheSize);
  String get logSizeStr => formatSize(logSize);
  String get coverSizeStr => formatSize(coverSize);

  String get totalSizeStr => formatSize(
      databaseSize + booksSize + fontSize + cacheSize + logSize + coverSize);
  String get dataFilesSizeStr => formatSize(booksSize + fontSize + coverSize);

  static String formatSize(int bytes) {
    if (bytes <= 0) return '0 B';
    const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
    final i = (log(bytes) / log(1024)).floor().clamp(0, suffixes.length - 1);
    return '${(bytes / pow(1024, i)).toStringAsFixed(2)} ${suffixes[i]}';
  }
}
