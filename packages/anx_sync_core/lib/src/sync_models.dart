import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'hlc.dart';
import 'note_types.dart';
import 'thought_versions.dart';

const int syncV2SchemaVersion = 2;

/// Stable attribution for totals imported before per-device tracking.
/// Changing this identifier would count the historic seconds again.
const String externalBridgeDeviceId = '_external_bridge';

/// Canonical stable keys shared by extraction, cloud server, and merging.
class SyncKeyBuilder {
  static String bookKey({
    String? fileMd5,
    required String filePath,
    String? title,
  }) {
    final cleanMd5 = fileMd5?.trim().toLowerCase();
    if (cleanMd5 != null && cleanMd5.isNotEmpty) {
      return 'md5:$cleanMd5';
    }
    final normalizedPath = filePath.replaceAll('\\', '/').trim();
    final base = p.posix.basename(normalizedPath).toLowerCase();
    if (base.isNotEmpty && base != '.' && base != '/') {
      return 'path:$base';
    }
    final digest = sha1.convert(utf8.encode(title ?? '')).toString();
    return 'title:${digest.substring(0, 16)}';
  }

  static String noteKey({
    required String bookKey,
    required String type,
    required String cfi,
    String? createTimeIso,
    String? content,
  }) {
    final normType = type.trim().toLowerCase();
    final normCfi = cfi.trim();
    final basis = normCfi.isNotEmpty
        ? '$bookKey|$normType|$normCfi'
        : '$bookKey|$normType|${createTimeIso ?? ''}|${content ?? ''}';
    final digest = sha1.convert(utf8.encode(basis)).toString();
    return 'note_${digest.substring(0, 20)}';
  }

  static String groupKey({
    required int id,
    required String name,
    String? parentKey,
  }) {
    if (id == 0) return 'group:root';
    final normName = name.trim().toLowerCase();
    final parent =
        (parentKey == null || parentKey.isEmpty) ? 'group:root' : parentKey;
    final digest = sha1.convert(utf8.encode('$parent|$normName')).toString();
    return 'group_${digest.substring(0, 16)}';
  }

  static String tagKey(String name) {
    final norm = name.trim().toLowerCase();
    final digest = sha1.convert(utf8.encode(norm)).toString();
    return 'tag_${digest.substring(0, 16)}';
  }

  static String bookTagKey(String bookKey, String tagKey) =>
      '$bookKey::$tagKey';

  static String themeKey({
    required String backgroundColor,
    required String textColor,
    required String backgroundImagePath,
  }) {
    final norm =
        '${backgroundColor.trim().toLowerCase()}|${textColor.trim().toLowerCase()}|${backgroundImagePath.trim().toLowerCase()}';
    final digest = sha1.convert(utf8.encode(norm)).toString();
    return 'theme_${digest.substring(0, 16)}';
  }

  static String readingTimeKey(String bookKey, String date) =>
      '$bookKey|${date.trim()}';

  static (String bookKey, String date)? parseReadingTimeKey(String key) {
    final idx = key.lastIndexOf('|');
    if (idx <= 0 || idx >= key.length - 1) return null;
    return (key.substring(0, idx), key.substring(idx + 1));
  }
}

class SyncBookRecord {
  static const retention = Duration(days: 30);

  // Explicit early expiry is a positive, already expired timestamp so older
  // clients and the offline collector also exclude it from the recovery window.
  static const permanentDeletionMs = 1;
  bool get permanentlyDeleted =>
      isDeleted && explicitDelete && deletedAtMs == permanentDeletionMs;

  int daysInTrashLeft(int nowMs) {
    final stamp = deletedAtMs;
    if (!isDeleted || stamp == null || stamp <= 0 || stamp > nowMs) return 0;
    final left = retention.inMilliseconds - (nowMs - stamp);
    return left <= 0 ? 0 : (left / Duration.millisecondsPerDay).ceil();
  }

  bool trashExpired(int nowMs) =>
      isDeleted &&
      (deletedAtMs == null || nowMs - deletedAtMs! >= retention.inMilliseconds);

  const SyncBookRecord({
    required this.bookKey,
    this.fileMd5,
    required this.title,
    required this.author,
    this.description,
    required this.coverPath,
    required this.filePath,
    required this.rating,
    required this.groupKey,
    required this.createTimeIso,
    required this.metaHlc,
    required this.lastReadPosition,
    required this.readingPercentage,
    this.lastReadAtIso,
    required this.progressUpdateTimeIso,
    required this.progressHlc,
    required this.isDeleted,
    required this.deleteHlc,
    this.explicitDelete = false,
    this.deletedAtMs,
  });

  final String bookKey;
  final String? fileMd5;
  final String title;
  final String author;
  final String? description;
  final String coverPath;
  final String filePath;
  final double rating;
  final String groupKey;
  final String createTimeIso;
  final HlcTimestamp metaHlc;

  final String lastReadPosition;
  final double readingPercentage;
  // A visit can change shelf order without changing the saved location or
  // its version. Only absolute times participate in the cross-device merge.
  final String? lastReadAtIso;

  static DateTime? absoluteTime(String? value) {
    final parsed = DateTime.tryParse(value ?? '');
    return parsed != null && parsed.isUtc ? parsed : null;
  }

  static String? latestReadAt(String? left, String? right) {
    final a = absoluteTime(left);
    final b = absoluteTime(right);
    return (a == null || b != null && b.isAfter(a) ? b : a)?.toIso8601String();
  }

  final String progressUpdateTimeIso;
  final HlcTimestamp progressHlc;

  final bool isDeleted;
  final HlcTimestamp deleteHlc;
  final bool explicitDelete;
  final int? deletedAtMs;

  HlcTimestamp get maxHlc {
    var m = metaHlc;
    if (progressHlc > m) m = progressHlc;
    if (deleteHlc > m) m = deleteHlc;
    return m;
  }

  bool metaEquals(SyncBookRecord other) =>
      fileMd5 == other.fileMd5 &&
      title == other.title &&
      author == other.author &&
      description == other.description &&
      coverPath == other.coverPath &&
      filePath == other.filePath &&
      (rating - other.rating).abs() < 1e-6 &&
      groupKey == other.groupKey;

  bool progressEquals(SyncBookRecord other) =>
      lastReadPosition == other.lastReadPosition &&
      (readingPercentage - other.readingPercentage).abs() < 1e-6;

  bool contentEquals(SyncBookRecord other) =>
      bookKey == other.bookKey &&
      metaEquals(other) &&
      progressEquals(other) &&
      lastReadAtIso == other.lastReadAtIso &&
      isDeleted == other.isDeleted &&
      (!isDeleted || deletedAtMs == other.deletedAtMs);

  SyncBookRecord copyWith({
    String? fileMd5,
    String? title,
    String? author,
    String? description,
    String? coverPath,
    String? filePath,
    double? rating,
    String? groupKey,
    String? createTimeIso,
    HlcTimestamp? metaHlc,
    String? lastReadPosition,
    double? readingPercentage,
    String? lastReadAtIso,
    String? progressUpdateTimeIso,
    HlcTimestamp? progressHlc,
    bool? isDeleted,
    HlcTimestamp? deleteHlc,
    bool? explicitDelete,
    int? deletedAtMs,
  }) {
    return SyncBookRecord(
      bookKey: bookKey,
      fileMd5: fileMd5 ?? this.fileMd5,
      title: title ?? this.title,
      author: author ?? this.author,
      description: description ?? this.description,
      coverPath: coverPath ?? this.coverPath,
      filePath: filePath ?? this.filePath,
      rating: rating ?? this.rating,
      groupKey: groupKey ?? this.groupKey,
      createTimeIso: createTimeIso ?? this.createTimeIso,
      metaHlc: metaHlc ?? this.metaHlc,
      lastReadPosition: lastReadPosition ?? this.lastReadPosition,
      readingPercentage: readingPercentage ?? this.readingPercentage,
      lastReadAtIso: lastReadAtIso ?? this.lastReadAtIso,
      progressUpdateTimeIso:
          progressUpdateTimeIso ?? this.progressUpdateTimeIso,
      progressHlc: progressHlc ?? this.progressHlc,
      isDeleted: isDeleted ?? this.isDeleted,
      deleteHlc: deleteHlc ?? this.deleteHlc,
      explicitDelete: explicitDelete ?? this.explicitDelete,
      deletedAtMs: (isDeleted ?? this.isDeleted)
          ? deletedAtMs ?? this.deletedAtMs
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'bookKey': bookKey,
        if (fileMd5 != null && fileMd5!.isNotEmpty) 'fileMd5': fileMd5,
        'title': title,
        'author': author,
        if (description != null) 'description': description,
        'coverPath': coverPath,
        'filePath': filePath,
        'rating': rating,
        'groupKey': groupKey,
        'createTimeIso': createTimeIso,
        'metaHlc': metaHlc.encode(),
        'lastReadPosition': lastReadPosition,
        'readingPercentage': readingPercentage,
        if (lastReadAtIso != null) 'lastReadAtIso': lastReadAtIso,
        'progressUpdateTimeIso': progressUpdateTimeIso,
        'progressHlc': progressHlc.encode(),
        'isDeleted': isDeleted,
        'deleteHlc': deleteHlc.encode(),
        if (isDeleted && deletedAtMs != null) 'deletedAtMs': deletedAtMs,
        if (isDeleted && explicitDelete) 'explicitDelete': true,
      };

  factory SyncBookRecord.fromJson(Map<String, dynamic> json) {
    return SyncBookRecord(
      bookKey: json['bookKey']?.toString() ?? '',
      fileMd5: json['fileMd5']?.toString(),
      title: json['title']?.toString() ?? '',
      author: json['author']?.toString() ?? '',
      description: json['description']?.toString(),
      coverPath: json['coverPath']?.toString() ?? '',
      filePath: json['filePath']?.toString() ?? '',
      rating: (json['rating'] as num?)?.toDouble() ?? 0.0,
      groupKey: json['groupKey']?.toString() ?? 'group:root',
      createTimeIso:
          json['createTimeIso']?.toString() ?? DateTime.now().toIso8601String(),
      metaHlc: HlcTimestamp.parse(json['metaHlc']?.toString()),
      lastReadPosition: json['lastReadPosition']?.toString() ?? '',
      readingPercentage: (json['readingPercentage'] as num?)?.toDouble() ?? 0.0,
      lastReadAtIso:
          absoluteTime(json['lastReadAtIso']?.toString())?.toIso8601String(),
      progressUpdateTimeIso: json['progressUpdateTimeIso']?.toString() ??
          DateTime.now().toIso8601String(),
      progressHlc: HlcTimestamp.parse(json['progressHlc']?.toString()),
      isDeleted: json['isDeleted'] == true,
      deleteHlc: HlcTimestamp.parse(json['deleteHlc']?.toString()),
      deletedAtMs: (json['deletedAtMs'] as num?)?.toInt(),
      explicitDelete: json['explicitDelete'] == true,
    );
  }
}

class SyncNoteRecord {
  const SyncNoteRecord({
    required this.noteKey,
    required this.bookKey,
    required this.cfi,
    required this.type,
    required this.content,
    required this.chapter,
    required this.color,
    required this.styleHlc,
    this.readerNote,
    required this.readerNoteHlc,
    this.createTimeIso,
    required this.updateTimeIso,
    required this.isDeleted,
    required this.deleteHlc,
    this.versions,
    this.referenceJson,
    this.referenceHlc = HlcTimestamp.zero,
  });

  final ThoughtVersions? versions;
  String? get excerptSourcesJson => versions?.visibleSources;
  final String? referenceJson;
  final HlcTimestamp referenceHlc;

  bool get isThought => NoteTypeCodec.isThought(type);
  bool get isAiThought => NoteTypeCodec.isAiThought(type);
  String? get thoughtId => NoteTypeCodec.thoughtId(type);
  String? get replyTo => NoteTypeCodec.replyTo(type);
  bool get tracksText => type != 'bookmark';

  ThoughtVersions get history =>
      versions ??
      ThoughtVersions.unversioned(
          isDeleted
              ? deleteHlc
              : !readerNoteHlc.isZero
                  ? readerNoteHlc
                  : !deleteHlc.isZero
                      ? deleteHlc
                      : styleHlc,
          isDeleted ? null : readerNote ?? '');

  SyncNoteRecord withHistory(ThoughtVersions history) {
    final primary = history.primary;
    return copyWith(
      versions: history,
      readerNote: history.visible,
      clearReaderNote: history.deleted,
      readerNoteHlc: primary,
      isDeleted: history.deleted,
      deleteHlc: primary,
    );
  }

  final String noteKey;
  final String bookKey;
  final String cfi;
  final String type;
  final String content;
  final String chapter;
  final String color;
  final HlcTimestamp styleHlc;
  final String? readerNote;
  final HlcTimestamp readerNoteHlc;
  final String? createTimeIso;
  final String updateTimeIso;
  final bool isDeleted;
  final HlcTimestamp deleteHlc;

  HlcTimestamp get maxHlc {
    var m = styleHlc;
    if (referenceHlc > m) m = referenceHlc;
    if (readerNoteHlc > m) m = readerNoteHlc;
    if (deleteHlc > m) m = deleteHlc;
    return m;
  }

  bool styleEquals(SyncNoteRecord other) =>
      content == other.content &&
      chapter == other.chapter &&
      color == other.color &&
      type == other.type;

  bool readerNoteEquals(SyncNoteRecord other) =>
      (readerNote ?? '') == (other.readerNote ?? '');

  bool contentEquals(SyncNoteRecord other) =>
      noteKey == other.noteKey &&
      bookKey == other.bookKey &&
      cfi == other.cfi &&
      styleEquals(other) &&
      referenceJson == other.referenceJson &&
      referenceHlc == other.referenceHlc &&
      readerNoteEquals(other) &&
      excerptSourcesJson == other.excerptSourcesJson &&
      versions?.conflict == other.versions?.conflict &&
      isDeleted == other.isDeleted;

  SyncNoteRecord copyWith({
    ThoughtVersions? versions,
    SyncNoteRecord? referenceFrom,
    String? content,
    String? chapter,
    String? color,
    HlcTimestamp? styleHlc,
    String? readerNote,
    bool clearReaderNote = false,
    HlcTimestamp? readerNoteHlc,
    String? createTimeIso,
    String? updateTimeIso,
    bool? isDeleted,
    HlcTimestamp? deleteHlc,
  }) {
    return SyncNoteRecord(
      versions: versions ?? this.versions,
      referenceJson: (referenceFrom ?? this).referenceJson,
      referenceHlc: (referenceFrom ?? this).referenceHlc,
      noteKey: noteKey,
      bookKey: bookKey,
      cfi: cfi,
      type: type,
      content: content ?? this.content,
      chapter: chapter ?? this.chapter,
      color: color ?? this.color,
      styleHlc: styleHlc ?? this.styleHlc,
      readerNote: clearReaderNote ? null : (readerNote ?? this.readerNote),
      readerNoteHlc: readerNoteHlc ?? this.readerNoteHlc,
      createTimeIso: createTimeIso ?? this.createTimeIso,
      updateTimeIso: updateTimeIso ?? this.updateTimeIso,
      isDeleted: isDeleted ?? this.isDeleted,
      deleteHlc: deleteHlc ?? this.deleteHlc,
    );
  }

  Map<String, dynamic> toJson() => {
        if (versions != null &&
            (versions!.seen.isNotEmpty ||
                versions!.heads.length > 1 ||
                versions!.sources.isNotEmpty))
          'thoughtVersions': versions!.toJson(includeSources: false),
        if (versions?.sources.isNotEmpty == true)
          'excerptSources': versions!.sourceMap,
        if (referenceJson != null) 'referenceJson': referenceJson,
        if (!referenceHlc.isZero) 'referenceHlc': referenceHlc.encode(),
        'noteKey': noteKey,
        'bookKey': bookKey,
        'cfi': cfi,
        'type': type,
        'content': content,
        'chapter': chapter,
        'color': color,
        'styleHlc': styleHlc.encode(),
        if (readerNote != null) 'readerNote': readerNote,
        'readerNoteHlc': readerNoteHlc.encode(),
        if (createTimeIso != null) 'createTimeIso': createTimeIso,
        'updateTimeIso': updateTimeIso,
        'isDeleted': isDeleted,
        'deleteHlc': deleteHlc.encode(),
      };

  factory SyncNoteRecord.fromJson(Map<String, dynamic> json) {
    return SyncNoteRecord(
      versions: json['thoughtVersions'] is Map
          ? ThoughtVersions.fromJson(json['thoughtVersions'] as Map,
              excerptSources: json['excerptSources'])
          : null,
      referenceJson: json['referenceJson'] as String?,
      referenceHlc: HlcTimestamp.parse(json['referenceHlc']?.toString()),
      noteKey: json['noteKey']?.toString() ?? '',
      bookKey: json['bookKey']?.toString() ?? '',
      cfi: json['cfi']?.toString() ?? '',
      type: json['type']?.toString() ?? 'highlight',
      content: json['content']?.toString() ?? '',
      chapter: json['chapter']?.toString() ?? '',
      color: json['color']?.toString() ?? '',
      styleHlc: HlcTimestamp.parse(json['styleHlc']?.toString()),
      readerNote: json['readerNote']?.toString(),
      readerNoteHlc: HlcTimestamp.parse(json['readerNoteHlc']?.toString()),
      createTimeIso: json['createTimeIso']?.toString(),
      updateTimeIso:
          json['updateTimeIso']?.toString() ?? DateTime.now().toIso8601String(),
      isDeleted: json['isDeleted'] == true,
      deleteHlc: HlcTimestamp.parse(json['deleteHlc']?.toString()),
    );
  }
}

class SyncGroupRecord {
  const SyncGroupRecord({
    required this.groupKey,
    required this.name,
    this.parentKey,
    this.manualOrder,
    this.shelf,
    this.shelfOrders,
    required this.isDeleted,
    this.createTimeIso,
    this.updateTimeIso,
    required this.hlc,
  });

  final String groupKey;
  final String name;
  final String? parentKey;
  final String? manualOrder;
  final String? shelf;
  final String? shelfOrders;
  final bool isDeleted;
  final String? createTimeIso;
  final String? updateTimeIso;
  final HlcTimestamp hlc;

  // A deleted name can be reused. Old snapshots without a creation stamp
  // still belong to the same folder until a distinct generation is known.
  bool differentCreation(String? other) =>
      groupKey != 'group:root' &&
      createTimeIso != null &&
      other != null &&
      other != createTimeIso;

  bool contentEquals(SyncGroupRecord other) =>
      groupKey == other.groupKey &&
      !differentCreation(other.createTimeIso) &&
      name == other.name &&
      parentKey == other.parentKey &&
      manualOrder == other.manualOrder &&
      shelf == other.shelf &&
      shelfOrders == other.shelfOrders &&
      isDeleted == other.isDeleted;

  SyncGroupRecord copyWith({
    String? name,
    String? parentKey,
    String? manualOrder,
    String? shelf,
    String? shelfOrders,
    bool? isDeleted,
    String? createTimeIso,
    String? updateTimeIso,
    HlcTimestamp? hlc,
  }) {
    return SyncGroupRecord(
      groupKey: groupKey,
      name: name ?? this.name,
      parentKey: parentKey ?? this.parentKey,
      manualOrder: manualOrder ?? this.manualOrder,
      shelf: shelf ?? this.shelf,
      shelfOrders: shelfOrders ?? this.shelfOrders,
      isDeleted: isDeleted ?? this.isDeleted,
      createTimeIso: createTimeIso ?? this.createTimeIso,
      updateTimeIso: updateTimeIso ?? this.updateTimeIso,
      hlc: hlc ?? this.hlc,
    );
  }

  Map<String, dynamic> toJson() => {
        'groupKey': groupKey,
        'name': name,
        if (parentKey != null) 'parentKey': parentKey,
        if (manualOrder != null) 'manualOrder': manualOrder,
        if (shelf != null) 'shelf': shelf,
        if (shelfOrders != null) 'shelfOrders': shelfOrders,
        'isDeleted': isDeleted,
        if (createTimeIso != null) 'createTimeIso': createTimeIso,
        if (updateTimeIso != null) 'updateTimeIso': updateTimeIso,
        'hlc': hlc.encode(),
      };

  factory SyncGroupRecord.fromJson(Map<String, dynamic> json) {
    return SyncGroupRecord(
      groupKey: json['groupKey']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      parentKey: json['parentKey']?.toString(),
      manualOrder: json['manualOrder']?.toString(),
      shelf: const ['book', 'comic', 'mixed'].contains(json['shelf'])
          ? json['shelf'] as String
          : null,
      shelfOrders: json['shelfOrders']?.toString(),
      isDeleted: json['isDeleted'] == true,
      createTimeIso: json['createTimeIso']?.toString(),
      updateTimeIso: json['updateTimeIso']?.toString(),
      hlc: HlcTimestamp.parse(json['hlc']?.toString()),
    );
  }
}

class SyncTagRecord {
  const SyncTagRecord({
    required this.tagKey,
    required this.name,
    this.colorValue,
    required this.isDeleted,
    required this.hlc,
  });

  final String tagKey;
  final String name;
  final int? colorValue;
  final bool isDeleted;
  final HlcTimestamp hlc;

  bool contentEquals(SyncTagRecord other) =>
      tagKey == other.tagKey &&
      name == other.name &&
      colorValue == other.colorValue &&
      isDeleted == other.isDeleted;

  Map<String, dynamic> toJson() => {
        'tagKey': tagKey,
        'name': name,
        if (colorValue != null) 'colorValue': colorValue,
        'isDeleted': isDeleted,
        'hlc': hlc.encode(),
      };

  factory SyncTagRecord.fromJson(Map<String, dynamic> json) {
    return SyncTagRecord(
      tagKey: json['tagKey']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      colorValue: (json['colorValue'] as num?)?.toInt(),
      isDeleted: json['isDeleted'] == true,
      hlc: HlcTimestamp.parse(json['hlc']?.toString()),
    );
  }
}

class SyncBookTagRecord {
  const SyncBookTagRecord({
    required this.key,
    required this.bookKey,
    required this.tagKey,
    required this.isDeleted,
    required this.hlc,
  });

  final String key;
  final String bookKey;
  final String tagKey;
  final bool isDeleted;
  final HlcTimestamp hlc;

  bool contentEquals(SyncBookTagRecord other) =>
      key == other.key &&
      bookKey == other.bookKey &&
      tagKey == other.tagKey &&
      isDeleted == other.isDeleted;

  Map<String, dynamic> toJson() => {
        'key': key,
        'bookKey': bookKey,
        'tagKey': tagKey,
        'isDeleted': isDeleted,
        'hlc': hlc.encode(),
      };

  factory SyncBookTagRecord.fromJson(Map<String, dynamic> json) {
    return SyncBookTagRecord(
      key: json['key']?.toString() ?? '',
      bookKey: json['bookKey']?.toString() ?? '',
      tagKey: json['tagKey']?.toString() ?? '',
      isDeleted: json['isDeleted'] == true,
      hlc: HlcTimestamp.parse(json['hlc']?.toString()),
    );
  }
}

class SyncThemeRecord {
  const SyncThemeRecord({
    required this.themeKey,
    required this.backgroundColor,
    required this.textColor,
    required this.backgroundImagePath,
    required this.isDeleted,
    required this.hlc,
  });

  final String themeKey;
  final String backgroundColor;
  final String textColor;
  final String backgroundImagePath;
  final bool isDeleted;
  final HlcTimestamp hlc;

  bool contentEquals(SyncThemeRecord other) =>
      themeKey == other.themeKey &&
      backgroundColor == other.backgroundColor &&
      textColor == other.textColor &&
      backgroundImagePath == other.backgroundImagePath &&
      isDeleted == other.isDeleted;

  Map<String, dynamic> toJson() => {
        'themeKey': themeKey,
        'backgroundColor': backgroundColor,
        'textColor': textColor,
        'backgroundImagePath': backgroundImagePath,
        'isDeleted': isDeleted,
        'hlc': hlc.encode(),
      };

  factory SyncThemeRecord.fromJson(Map<String, dynamic> json) {
    return SyncThemeRecord(
      themeKey: json['themeKey']?.toString() ?? '',
      backgroundColor: json['backgroundColor']?.toString() ?? '',
      textColor: json['textColor']?.toString() ?? '',
      backgroundImagePath: json['backgroundImagePath']?.toString() ?? '',
      isDeleted: json['isDeleted'] == true,
      hlc: HlcTimestamp.parse(json['hlc']?.toString()),
    );
  }
}

class ReadingTimeCounterRecord {
  const ReadingTimeCounterRecord({
    required this.deviceId,
    required this.bookKey,
    required this.date,
    required this.seconds,
  });

  final String deviceId;
  final String bookKey;
  final String date;
  final int seconds;

  String get cellKey => SyncKeyBuilder.readingTimeKey(bookKey, date);

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'bookKey': bookKey,
        'date': date,
        'seconds': seconds,
      };

  factory ReadingTimeCounterRecord.fromJson(Map<String, dynamic> json) {
    return ReadingTimeCounterRecord(
      deviceId: json['deviceId']?.toString() ?? '',
      bookKey: json['bookKey']?.toString() ?? '',
      date: json['date']?.toString() ?? '',
      seconds: (json['seconds'] as num?)?.toInt() ?? 0,
    );
  }
}

class ReadingTimeClearedRecord {
  const ReadingTimeClearedRecord({
    required this.writerDeviceId,
    required this.bookKey,
    required this.date,
    required this.clearedSeconds,
  });

  final String writerDeviceId;
  final String bookKey;
  final String date;
  final int clearedSeconds;

  String get cellKey => SyncKeyBuilder.readingTimeKey(bookKey, date);

  Map<String, dynamic> toJson() => {
        'writerDeviceId': writerDeviceId,
        'bookKey': bookKey,
        'date': date,
        'clearedSeconds': clearedSeconds,
      };

  factory ReadingTimeClearedRecord.fromJson(Map<String, dynamic> json) {
    return ReadingTimeClearedRecord(
      writerDeviceId: json['writerDeviceId']?.toString() ?? '',
      bookKey: json['bookKey']?.toString() ?? '',
      date: json['date']?.toString() ?? '',
      clearedSeconds: (json['clearedSeconds'] as num?)?.toInt() ?? 0,
    );
  }
}

class DeviceManifest {
  const DeviceManifest({
    required this.schemaVersion,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.updatedAtIso,
    required this.latestHlc,
    required this.stateHash,
    this.aiHistoryHash,
    this.settingsHash,
  });

  final int schemaVersion;
  final String deviceId;
  final String deviceName;
  final String platform;
  final String updatedAtIso;
  final HlcTimestamp latestHlc;
  final String stateHash;
  final String? aiHistoryHash;
  final String? settingsHash;

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform,
        'updatedAtIso': updatedAtIso,
        'latestHlc': latestHlc.encode(),
        'stateHash': stateHash,
        if (aiHistoryHash != null) 'aiHistoryHash': aiHistoryHash,
        if (settingsHash != null) 'settingsHash': settingsHash,
      };

  factory DeviceManifest.fromJson(Map<String, dynamic> json) {
    return DeviceManifest(
      schemaVersion: (json['schemaVersion'] as num?)?.toInt() ?? 2,
      deviceId: json['deviceId']?.toString() ?? '',
      deviceName: json['deviceName']?.toString() ?? '',
      platform: json['platform']?.toString() ?? 'unknown',
      updatedAtIso: json['updatedAtIso']?.toString() ?? '',
      latestHlc: HlcTimestamp.parse(json['latestHlc']?.toString()),
      stateHash: json['stateHash']?.toString() ?? '',
      aiHistoryHash: json['aiHistoryHash']?.toString(),
      settingsHash: json['settingsHash']?.toString(),
    );
  }
}

class DeviceStateSnapshot {
  const DeviceStateSnapshot({
    this.schemaVersion = syncV2SchemaVersion,
    required this.deviceId,
    required this.deviceName,
    required this.generatedAtIso,
    required this.latestHlc,
    required this.books,
    required this.notes,
    required this.groups,
    required this.tags,
    required this.bookTags,
    required this.themes,
    required this.ownReadingTime,
    this.externalReadingTime = const {},
    this.readingTimeCleared = const {},
  });

  final int schemaVersion;
  final String deviceId;
  final String deviceName;
  final String generatedAtIso;
  final HlcTimestamp latestHlc;
  final Map<String, SyncBookRecord> books;
  final Map<String, SyncNoteRecord> notes;
  final Map<String, SyncGroupRecord> groups;
  final Map<String, SyncTagRecord> tags;
  final Map<String, SyncBookTagRecord> bookTags;
  final Map<String, SyncThemeRecord> themes;
  final Map<String, int> ownReadingTime;
  final Map<String, int> externalReadingTime;
  final Map<String, Map<String, int>> readingTimeCleared;

  String computeSemanticHash() {
    final canonical = {
      'schemaVersion': schemaVersion,
      'deviceId': deviceId,
      'books': _sortedMapJson(books, (v) => v.toJson()),
      'notes': _sortedMapJson(notes, (v) => v.toJson()),
      'groups': _sortedMapJson(groups, (v) => v.toJson()),
      'tags': _sortedMapJson(tags, (v) => v.toJson()),
      'bookTags': _sortedMapJson(bookTags, (v) => v.toJson()),
      'themes': _sortedMapJson(themes, (v) => v.toJson()),
      'ownReadingTime': _sortedIntMap(ownReadingTime),
      'externalReadingTime': _sortedIntMap(externalReadingTime),
      if (readingTimeCleared.isNotEmpty)
        'readingTimeCleared': _sortedMapJson(readingTimeCleared, _sortedIntMap),
    };
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
  }

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'generatedAtIso': generatedAtIso,
        'latestHlc': latestHlc.encode(),
        'books': _sortedMapJson(books, (v) => v.toJson()),
        'notes': _sortedMapJson(notes, (v) => v.toJson()),
        'groups': _sortedMapJson(groups, (v) => v.toJson()),
        'tags': _sortedMapJson(tags, (v) => v.toJson()),
        'bookTags': _sortedMapJson(bookTags, (v) => v.toJson()),
        'themes': _sortedMapJson(themes, (v) => v.toJson()),
        'ownReadingTime': _sortedIntMap(ownReadingTime),
        'externalReadingTime': _sortedIntMap(externalReadingTime),
        if (readingTimeCleared.isNotEmpty)
          'readingTimeCleared':
              _sortedMapJson(readingTimeCleared, _sortedIntMap),
      };

  factory DeviceStateSnapshot.fromJson(Map<String, dynamic> json) {
    Map<String, T> parseMap<T>(
      dynamic raw,
      T Function(Map<String, dynamic>) fromJson,
    ) {
      final out = <String, T>{};
      if (raw is Map) {
        for (final entry in raw.entries) {
          final value = entry.value;
          if (value is Map) {
            out[entry.key.toString()] = fromJson(
              value.map((k, v) => MapEntry(k.toString(), v)),
            );
          }
        }
      }
      return out;
    }

    Map<String, int> parseIntMap(dynamic raw) {
      final out = <String, int>{};
      if (raw is Map) {
        for (final entry in raw.entries) {
          final v = entry.value;
          if (v is num) {
            out[entry.key.toString()] = v.toInt();
          }
        }
      }
      return out;
    }

    return DeviceStateSnapshot(
      schemaVersion:
          (json['schemaVersion'] as num?)?.toInt() ?? syncV2SchemaVersion,
      deviceId: json['deviceId']?.toString() ?? '',
      deviceName: json['deviceName']?.toString() ?? '',
      generatedAtIso: json['generatedAtIso']?.toString() ?? '',
      latestHlc: HlcTimestamp.parse(json['latestHlc']?.toString()),
      books: parseMap(json['books'], SyncBookRecord.fromJson),
      notes: parseMap(json['notes'], SyncNoteRecord.fromJson),
      groups: parseMap(json['groups'], SyncGroupRecord.fromJson),
      tags: parseMap(json['tags'], SyncTagRecord.fromJson),
      bookTags: parseMap(json['bookTags'], SyncBookTagRecord.fromJson),
      themes: parseMap(json['themes'], SyncThemeRecord.fromJson),
      ownReadingTime: parseIntMap(json['ownReadingTime']),
      externalReadingTime: parseIntMap(json['externalReadingTime']),
      readingTimeCleared: parseMap(json['readingTimeCleared'], parseIntMap),
    );
  }

  static Map<String, dynamic> _sortedMapJson<T>(
    Map<String, T> input,
    Map<String, dynamic> Function(T) mapper,
  ) {
    final keys = input.keys.toList()..sort();
    return {for (final k in keys) k: mapper(input[k] as T)};
  }

  static Map<String, int> _sortedIntMap(Map<String, int> input) {
    final keys = input.keys.toList()..sort();
    return {for (final k in keys) k: input[k]!};
  }
}

class ProgressJumpNotice {
  const ProgressJumpNotice({
    required this.bookKey,
    required this.bookTitle,
    required this.previousPosition,
    required this.previousPercentage,
    required this.syncedPosition,
    required this.syncedPercentage,
    required this.sourceDeviceName,
    required this.recordedAtIso,
  });

  final String bookKey;
  final String bookTitle;
  final String previousPosition;
  final double previousPercentage;
  final String syncedPosition;
  final double syncedPercentage;
  final String sourceDeviceName;
  final String recordedAtIso;

  Map<String, dynamic> toJson() => {
        'bookKey': bookKey,
        'bookTitle': bookTitle,
        'previousPosition': previousPosition,
        'previousPercentage': previousPercentage,
        'syncedPosition': syncedPosition,
        'syncedPercentage': syncedPercentage,
        'sourceDeviceName': sourceDeviceName,
        'recordedAtIso': recordedAtIso,
      };

  factory ProgressJumpNotice.fromJson(Map<String, dynamic> json) {
    return ProgressJumpNotice(
      bookKey: json['bookKey']?.toString() ?? '',
      bookTitle: json['bookTitle']?.toString() ?? '',
      previousPosition: json['previousPosition']?.toString() ?? '',
      previousPercentage:
          (json['previousPercentage'] as num?)?.toDouble() ?? 0.0,
      syncedPosition: json['syncedPosition']?.toString() ?? '',
      syncedPercentage: (json['syncedPercentage'] as num?)?.toDouble() ?? 0.0,
      sourceDeviceName: json['sourceDeviceName']?.toString() ?? '',
      recordedAtIso: json['recordedAtIso']?.toString() ?? '',
    );
  }
}
