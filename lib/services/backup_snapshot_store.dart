import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/backup_extras.dart';
import '../models/media_item.dart';
import '../models/shelf_identity.dart';
import 'library_store.dart';
import 'portable_settings_store.dart';
import 'reader_bookmark_store.dart';
import 'reader_underline_store.dart';
import 'shelf_group_store.dart';
import 'shelf_store.dart';
import 'text_replacement_store.dart';

/// Metadata for one local pre-restore / pre-sync rollback snapshot.
@immutable
class BackupSnapshotMeta {
  const BackupSnapshotMeta({
    required this.id,
    required this.createdAt,
    required this.reason,
    required this.summary,
    required this.sha256Hex,
    required this.byteLength,
  });

  final String id;
  final DateTime createdAt;
  final String reason;
  final String summary;
  final String sha256Hex;
  final int byteLength;

  Map<String, dynamic> toJson() => {
    'id': id,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'reason': reason,
    'summary': summary,
    'sha256': sha256Hex,
    'byteLength': byteLength,
  };

  static BackupSnapshotMeta? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final createdAt = raw['createdAt'];
    final reason = raw['reason'];
    final summary = raw['summary'];
    final sha256Hex = raw['sha256'];
    final byteLength = raw['byteLength'];
    if (id is! String ||
        id.isEmpty ||
        createdAt is! int ||
        reason is! String ||
        summary is! String ||
        sha256Hex is! String ||
        byteLength is! int) {
      return null;
    }
    return BackupSnapshotMeta(
      id: id,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      reason: reason,
      summary: summary,
      sha256Hex: sha256Hex,
      byteLength: byteLength,
    );
  }
}

/// Manages local gzipped pre-restore / pre-sync rollback snapshots under
/// `<appSupport>/backup_snapshots/` with SHA-256 verification and max-10 retention.
///
/// Captures full local library/shelf/stats/groups/marks/rules/themes/allowlisted
/// settings (never credentials, tokens, passwords, or API keys).
class BackupSnapshotStore {
  BackupSnapshotStore({this.supportDirectoryProvider, this.maxSnapshots = 10});

  static final BackupSnapshotStore instance = BackupSnapshotStore();

  final Future<Directory> Function()? supportDirectoryProvider;
  final int maxSnapshots;
  final ValueNotifier<int> changes = ValueNotifier<int>(0);
  Future<void>? _serial;
  static final _random = Random.secure();
  static final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{4,80}$');

  Future<T> _enqueue<T>(Future<T> Function() work) {
    final previous = _serial;
    final next = previous == null ? work() : previous.then((_) => work());
    late final Future<void> tail;
    void clear() {
      if (identical(_serial, tail)) _serial = null;
    }

    tail = next.then<void>((_) => clear(), onError: (Object _) => clear());
    _serial = tail;
    return next;
  }

  Future<Directory> _dir() async {
    final provider = supportDirectoryProvider;
    if (provider == null && Platform.environment['FLUTTER_TEST'] == 'true') {
      throw StateError('测试环境未注入快照目录');
    }
    final support = await (provider ?? getApplicationSupportDirectory)()
        .timeout(const Duration(seconds: 2));
    final dir = Directory(
      '${support.path}${Platform.pathSeparator}backup_snapshots',
    );
    await dir.create(recursive: true);
    return dir;
  }

  File _indexFile(Directory dir) =>
      File('${dir.path}${Platform.pathSeparator}index.json');

  File _payloadFile(Directory dir, String id) =>
      File('${dir.path}${Platform.pathSeparator}$id.json.gz');

  Future<List<BackupSnapshotMeta>> _readIndex(Directory dir) async {
    final file = _indexFile(dir);
    if (!await file.exists()) return [];
    try {
      final raw = jsonDecode(await file.readAsString(encoding: utf8));
      if (raw is! List) return [];
      final items = <BackupSnapshotMeta>[];
      for (final entry in raw) {
        final meta = BackupSnapshotMeta.fromJson(entry);
        if (meta != null && _idPattern.hasMatch(meta.id)) {
          items.add(meta);
        }
      }
      items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return items;
    } catch (_) {
      return [];
    }
  }

  Future<void> _writeIndex(
    Directory dir,
    List<BackupSnapshotMeta> items,
  ) async {
    final file = _indexFile(dir);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode([for (final item in items) item.toJson()]),
      encoding: utf8,
      flush: true,
    );
    await tmp.rename(file.path);
  }

  Future<List<BackupSnapshotMeta>> list() => _enqueue(() async {
    final dir = await _dir();
    final items = await _readIndex(dir);
    final existing = <BackupSnapshotMeta>[];
    for (final item in items) {
      if (await _payloadFile(dir, item.id).exists()) {
        existing.add(item);
      }
    }
    return List.unmodifiable(existing);
  });

  /// Captures a full-fidelity gzipped local snapshot and prunes beyond [maxSnapshots].
  Future<BackupSnapshotMeta> capture({
    required String reason,
  }) => _enqueue(() async {
    final dir = await _dir();
    final library = LibraryStore.instance;
    final shelfStore = ShelfStore.instance;
    if (!library.isInitialized || !shelfStore.isReady) {
      throw StateError('本机数据尚未初始化，无法创建快照');
    }
    final libSnap = await library.backupSnapshot();
    final readTimeDays = library.readTimeSnapshot();
    final readTimeKinds = library.readTimeKindSnapshot();
    final shelfRecords = shelfStore.records();
    final groups = ShelfGroupStore.instance.isReady
        ? ShelfGroupStore.instance.exportOrganization()
        : const <String, dynamic>{};

    var bookmarks = const <ReaderBookmark>[];
    var paragraphs = const <ReaderUnderline>[];
    var selections = const <ReaderRangeUnderline>[];
    if (ReaderBookmarkStore.hiveReady) {
      try {
        bookmarks = await ReaderBookmarkStore.instance.backupSnapshot();
      } catch (_) {}
    }
    if (ReaderUnderlineStore.hiveReady) {
      try {
        final underlines = await ReaderUnderlineStore.instance.backupSnapshot();
        paragraphs = underlines.paragraphs;
        selections = underlines.selections;
      } catch (_) {}
    }

    await TextReplacementStore.instance.load();
    final replacements = TextReplacementsBackup(
      enabled: TextReplacementStore.instance.snapshot.enabled,
      rules: TextReplacementStore.instance.snapshot.rules,
    );

    final sp = await SharedPreferences.getInstance();
    final themes = PortableSettingsStore.captureTheme(sp);
    final settings = PortableSettingsStore.captureSettings(sp);

    final now = DateTime.now();
    final id =
        'snap_${now.millisecondsSinceEpoch}_${_random.nextInt(1 << 24).toRadixString(16)}';

    final payload = <String, dynamic>{
      'format': 'fqapp.local-snapshot',
      'version': 1,
      'id': id,
      'createdAt': now.millisecondsSinceEpoch,
      'reason': reason,
      'shelf': [for (final r in shelfRecords) _encodeShelfRecord(r)],
      'history': libSnap.history,
      'watched': libSnap.watched,
      'readTimeDays': readTimeDays,
      'readTimeKinds': readTimeKinds,
      'groups': groups,
      'bookmarks': [for (final b in bookmarks) b.toMap()],
      'paragraphs': [for (final p in paragraphs) p.toMap()],
      'selections': [for (final s in selections) s.toMap()],
      'textReplacements': replacements.toJson(),
      'themes': themes.toJson(),
      'settings': settings.toJson(),
    };

    final jsonBytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    final compressed = Uint8List.fromList(gzip.encode(jsonBytes));
    final digest = sha256.convert(compressed).toString();

    final target = _payloadFile(dir, id);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsBytes(compressed, flush: true);
    await tmp.rename(target.path);

    final summary =
        '${shelfRecords.length} 收藏 · ${libSnap.history.length} 进度 · '
        '${readTimeDays.length} 统计 · ${replacements.rules.length} 规则 · '
        '${bookmarks.length + paragraphs.length + selections.length} 标记';

    final meta = BackupSnapshotMeta(
      id: id,
      createdAt: now,
      reason: reason,
      summary: summary,
      sha256Hex: digest,
      byteLength: compressed.length,
    );

    final existing = await _readIndex(dir);
    final next = [meta, ...existing];
    if (next.length > maxSnapshots) {
      final removed = next.sublist(maxSnapshots);
      next.removeRange(maxSnapshots, next.length);
      for (final stale in removed) {
        try {
          final f = _payloadFile(dir, stale.id);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
    await _writeIndex(dir, next);
    changes.value++;
    return meta;
  });

  /// Verifies integrity and rolls back ALL captured local stores to [snapshotId].
  Future<void> rollback(String snapshotId) => _enqueue(() async {
    if (!_idPattern.hasMatch(snapshotId)) {
      throw const FormatException('快照标识无效');
    }
    final dir = await _dir();
    final index = await _readIndex(dir);
    BackupSnapshotMeta? meta;
    for (final item in index) {
      if (item.id == snapshotId) {
        meta = item;
        break;
      }
    }
    if (meta == null) throw StateError('找不到指定的快照记录');
    final file = _payloadFile(dir, snapshotId);
    if (!await file.exists()) throw StateError('快照文件已丢失');

    final compressed = await file.readAsBytes();
    final digest = sha256.convert(compressed).toString();
    if (digest != meta.sha256Hex) {
      throw const FormatException('快照校验失败（SHA-256 不匹配），已取消回滚');
    }

    final decoded = jsonDecode(utf8.decode(gzip.decode(compressed)));
    if (decoded is! Map<String, dynamic> ||
        decoded['format'] != 'fqapp.local-snapshot' ||
        decoded['version'] != 1) {
      throw const FormatException('快照格式不受支持');
    }

    final shelf = <ShelfRecord>[
      for (final raw in (decoded['shelf'] as List? ?? const []))
        ?_decodeShelfRecord(raw),
    ];
    final history = <Map<String, dynamic>>[
      for (final raw in (decoded['history'] as List? ?? const []))
        if (raw is Map) Map<String, dynamic>.from(raw),
    ];
    final watched = <String, Map<String, int>>{};
    final rawWatched = decoded['watched'];
    if (rawWatched is Map) {
      for (final entry in rawWatched.entries) {
        if (entry.value is Map) {
          watched[entry.key.toString()] = {
            for (final ep in (entry.value as Map).entries)
              ep.key.toString(): (ep.value as num).toInt(),
          };
        }
      }
    }
    final readTimeDays = <String, Map<String, double>>{};
    final rawDays = decoded['readTimeDays'];
    if (rawDays is Map) {
      for (final entry in rawDays.entries) {
        if (entry.value is Map) {
          readTimeDays[entry.key.toString()] = {
            for (final day in (entry.value as Map).entries)
              if (day.value is num)
                day.key.toString(): (day.value as num).toDouble(),
          };
        }
      }
    }
    final readTimeKinds = <String, String>{};
    final rawKinds = decoded['readTimeKinds'];
    if (rawKinds is Map) {
      for (final entry in rawKinds.entries) {
        if (entry.value is String) {
          readTimeKinds[entry.key.toString()] = entry.value as String;
        }
      }
    }

    final groups = decoded['groups'] is Map
        ? Map<String, dynamic>.from(decoded['groups'] as Map)
        : const <String, dynamic>{};

    final bookmarks = <ReaderBookmark>[
      for (final raw in (decoded['bookmarks'] as List? ?? const []))
        ?ReaderBookmark.fromMap(raw),
    ];
    final paragraphs = <ReaderUnderline>[
      for (final raw in (decoded['paragraphs'] as List? ?? const []))
        ?ReaderUnderline.fromMap(raw),
    ];
    final selections = <ReaderRangeUnderline>[
      for (final raw in (decoded['selections'] as List? ?? const []))
        ?ReaderRangeUnderline.fromMap(raw),
    ];

    final replacements = decoded['textReplacements'] != null
        ? TextReplacementsBackup.fromJson(decoded['textReplacements'])
        : const TextReplacementsBackup();
    final themes = decoded['themes'] != null
        ? ThemeBackup.fromJson(decoded['themes'])
        : const ThemeBackup();
    final settings = decoded['settings'] != null
        ? PortableSettingsBackup.fromJson(
            decoded['settings'],
            allowlist: PortableSettingsStore.allowlist,
          )
        : const PortableSettingsBackup();

    // Commit rollback across all local stores.
    await ShelfStore.instance.replaceAllForRollback(shelf);
    await LibraryStore.instance.replaceAllForRollback(
      history: history,
      watched: watched,
      readTimeDays: readTimeDays,
      readTimeKinds: readTimeKinds,
    );
    if (ShelfGroupStore.instance.isReady) {
      await ShelfGroupStore.instance.replaceOrganizationForRollback(groups);
    }
    if (ReaderBookmarkStore.hiveReady) {
      await ReaderBookmarkStore.instance.replaceAllForRollback(bookmarks);
    }
    if (ReaderUnderlineStore.hiveReady) {
      await ReaderUnderlineStore.instance.replaceAllForRollback(
        paragraphs: paragraphs,
        selections: selections,
      );
    }
    await TextReplacementStore.instance.replaceForRollback(replacements);
    final sp = await SharedPreferences.getInstance();
    await PortableSettingsStore.applyTheme(sp, themes, replace: true);
    await PortableSettingsStore.applySettings(sp, settings, replace: true);
    await PortableSettingsStore.reloadAllInMemoryStores(sp);
  });

  Future<void> delete(String snapshotId) => _enqueue(() async {
    if (!_idPattern.hasMatch(snapshotId)) return;
    final dir = await _dir();
    final existing = await _readIndex(dir);
    final next = [
      for (final item in existing)
        if (item.id != snapshotId) item,
    ];
    await _writeIndex(dir, next);
    final file = _payloadFile(dir, snapshotId);
    if (await file.exists()) await file.delete();
    changes.value++;
  });

  static Map<String, dynamic> _encodeShelfRecord(ShelfRecord record) => {
    'id': record.item.id,
    'kind': record.item.kind,
    'title': record.item.title,
    'cover': record.item.cover,
    'author': record.item.author,
    'badge': record.item.badge,
    'ep': record.item.ep,
    if (record.item.source != ShelfIdentity.fanqie)
      'source': record.item.source,
    if (record.item.intro.isNotEmpty) 'intro': record.item.intro,
    if (record.item.categories.isNotEmpty) 'categories': record.item.categories,
    if (record.item.creationStatus >= 0)
      'creationStatus': record.item.creationStatus,
    if (record.item.wordNumber > 0) 'wordNumber': record.item.wordNumber,
    if (record.item.seriesId != null) 'seriesId': record.item.seriesId,
    if (record.item.episodeId != null) 'episodeId': record.item.episodeId,
    'addedAt': record.addedAt.millisecondsSinceEpoch,
    if (record.pinned) 'pinnedAt': record.pinnedAt,
    if (record.note.isNotEmpty) 'note': record.note,
    if (record.editedFields.isNotEmpty)
      'editedFields': [
        for (final field in record.editedFields)
          if (ShelfRecord.editableFields.contains(field)) field,
      ]..sort(),
  };

  static ShelfRecord? _decodeShelfRecord(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id']?.toString() ?? '';
    final title = raw['title']?.toString() ?? '';
    if (id.isEmpty && title.isEmpty) return null;
    final item = MediaItem(
      id: id,
      title: title.isEmpty ? '未知作品' : title,
      cover: raw['cover']?.toString() ?? '',
      author: raw['author']?.toString() ?? '',
      badge: raw['badge']?.toString() ?? '',
      ep: raw['ep']?.toString() ?? '',
      kind: raw['kind']?.toString() ?? 'book',
      source: raw['source']?.toString() ?? ShelfIdentity.fanqie,
      intro: raw['intro']?.toString() ?? '',
      categories: [
        if (raw['categories'] is List)
          for (final c in raw['categories'] as List)
            if (c is String && c.isNotEmpty) c,
      ],
      creationStatus: raw['creationStatus'] is num
          ? (raw['creationStatus'] as num).toInt()
          : -1,
      wordNumber: raw['wordNumber'] is num
          ? (raw['wordNumber'] as num).toInt()
          : 0,
      seriesId: raw['seriesId']?.toString(),
      episodeId: raw['episodeId']?.toString(),
    );
    final added = raw['addedAt'];
    final addedAt = added is num && added.isFinite && added >= 0
        ? DateTime.fromMillisecondsSinceEpoch(added.toInt())
        : DateTime.fromMillisecondsSinceEpoch(0);
    final rawPinned = raw['pinnedAt'];
    final pinnedAt = rawPinned is num && rawPinned.isFinite && rawPinned > 0
        ? rawPinned.toInt()
        : null;
    final note = raw['note'] is String ? raw['note'] as String : '';
    final editedFields = <String>{
      if (raw['editedFields'] is List)
        for (final entry in raw['editedFields'] as List)
          if (entry is String && ShelfRecord.editableFields.contains(entry))
            entry,
    };
    return ShelfRecord(
      item: item,
      addedAt: addedAt,
      pinnedAt: pinnedAt,
      note: note,
      editedFields: editedFields,
    );
  }
}
