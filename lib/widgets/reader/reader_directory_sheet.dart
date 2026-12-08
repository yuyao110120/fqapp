// Flutter presentation of the pinned Legado TocScreen / TocCatalogRows.
// Chapter identity and effective reading order remain owned by the reader.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../../models/text_replacement_rule.dart';
import '../../services/ai_reading/ai_controller.dart';
import '../../services/ai_reading/ai_models.dart';
import '../../services/book_txt_export.dart';
import '../../services/chapter_text_formatter.dart';
import '../../services/reader_bookmark_store.dart';
import '../../services/reader_chapter_order.dart';
import '../../services/reader_preferences.dart';
import '../../services/reader_menu_settings.dart';
import '../../services/text_replacement_engine.dart';
import '../../services/text_replacement_store.dart';
import '../shelf/shelf_cover_image.dart';
import 'reader_directory_fast_scroll.dart';
import 'reader_theme.dart';
import 'reader_toc_preferences.dart';

class ReaderDirectorySheet extends StatefulWidget {
  const ReaderDirectorySheet({
    super.key,
    required this.chapters,
    required this.currentIndex,
    required this.cachedIds,
    required this.bookId,
    required this.aiStatuses,
    required this.aiController,
    this.preset = ReaderThemePreset.light,
    this.embedded = false,
    this.currentProgress = 0,
    this.menuSettings,
    this.title = '',
    this.author = '',
    this.cover = '',
    this.reverseToc = false,
    this.onReverseToc,
    this.onChapterSelected,
    this.onBookmarkSelected,
    this.onBrowseUnderlines,
    this.onClose,
    this.bookmarkStore,
    this.replacementStore,
    this.replacementEngine,
    this.cachedWordCount,
  });

  final List<Chapter> chapters;
  final int currentIndex;
  final Set<String> cachedIds;
  final String bookId;
  final List<AiChapterCheckStatus> aiStatuses;
  final AiReadingController aiController;
  final ReaderThemePreset preset;
  final bool embedded;
  final double currentProgress;
  final ReaderMenuSettings? menuSettings;
  final String title;
  final String author;
  final String cover;
  final bool reverseToc;
  final Future<void> Function(bool)? onReverseToc;
  final ValueChanged<String>? onChapterSelected;
  final ValueChanged<ReaderBookmark>? onBookmarkSelected;
  final VoidCallback? onBrowseUnderlines;
  final VoidCallback? onClose;
  final ReaderBookmarkStore? bookmarkStore;
  final TextReplacementStore? replacementStore;
  final TextReplacementEngine? replacementEngine;

  /// Reads existing cache only. Enabling word counts must never fetch chapters.
  final Future<int?> Function(Chapter)? cachedWordCount;

  @override
  State<ReaderDirectorySheet> createState() => _ReaderDirectorySheetState();
}

class _TocRow {
  const _TocRow.chapter(this.index, this.volumeKey) : key = '', volume = '';
  const _TocRow.volume(this.key, this.volume, this.index) : volumeKey = null;

  final String key;
  final String volume;
  final int index;
  final String? volumeKey;
  bool get isVolume => key.isNotEmpty;
}

enum _TocMenu { reverse, replace, wordCount, json, markdown }

enum _BookmarkAction { edit, delete, copy }

class _ReaderDirectorySheetState extends State<ReaderDirectorySheet>
    with SingleTickerProviderStateMixin {
  String get _catalogStyle =>
      widget.menuSettings?.text('readCatalogStyle') ?? 'card';
  bool get _compactSide => _catalogStyle == 'compactSide';
  bool get _dense => _catalogStyle == 'denseList' || _compactSide;
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  final _chapterScroll = ScrollController();
  final _bookmarkScroll = ScrollController();
  final _preferences = ReaderTocPreferences.instance;
  late final TabController _tabs;
  late List<Chapter> _chapters;
  late bool _reverseToc;
  String? _currentId;
  bool _descending = false;
  bool _searchOpen = false;
  bool _reversing = false;
  bool _preferencesReady = false;
  bool _initializingSettings = false;
  bool _lastUseReplace = false;
  bool _exporting = false;
  String _query = '';
  String? _bookmarkError;
  Timer? _searchDebounce;
  int _titleRevision = 0;
  int _bookmarkRevision = 0;
  int _scrollRevision = 0;
  int _currentIndexCache = -1;
  int _chapterRowCount = 0;
  double _rowExtent = 48;
  List<_TocRow> _rows = const [];
  List<int> _rowAnchors = const [];
  List<ReaderBookmark> _bookmarks = const [];
  List<ReaderBookmark> _filteredBookmarks = const [];
  Map<String, List<AiChapterCheckStatus>> _aiStatusesById = const {};
  Map<String, String> _titles = const {};
  final Set<String> _collapsedVolumes = {};
  final Map<String, Future<int?>> _wordCounts = {};
  TextReplacementCancellation? _replacementCancellation;

  ReaderBookmarkStore get _bookmarkStore =>
      widget.bookmarkStore ?? ReaderBookmarkStore.instance;
  TextReplacementStore get _replacementStore =>
      widget.replacementStore ?? TextReplacementStore.instance;
  TextReplacementEngine get _replacementEngine =>
      widget.replacementEngine ?? TextReplacementEngine.instance;
  ReaderThemePreset get _preset => widget.preset;
  Color get _surface => Color.alphaBlend(
    _preset.textColor.withValues(alpha: _preset.isDark ? .035 : .018),
    _preset.backgroundColor,
  );

  int get _currentIndex => _currentIndexCache;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this)..addListener(_onTabChanged);
    _rebuildAiStatuses();
    _acceptChapters();
    _preferences.addListener(_onPreferencesChanged);
    _bookmarkStore.changes.addListener(_reloadBookmarks);
    _replacementStore.addListener(_refreshTitles);
    widget.aiController.addListener(_onAiChanged);
    unawaited(_loadInitialSettings());
    unawaited(_reloadBookmarks());
    _positionCurrent();
  }

  void _rebuildAiStatuses() {
    if (widget.aiStatuses.isEmpty) {
      _aiStatusesById = const {};
      return;
    }
    final map = <String, List<AiChapterCheckStatus>>{};
    for (final status in widget.aiStatuses) {
      (map[status.chapterId] ??= []).add(status);
    }
    _aiStatusesById = map;
  }

  void _rebuildFilteredBookmarks() {
    final query = _query.toLowerCase();
    if (query.isEmpty) {
      _filteredBookmarks = _bookmarks;
      return;
    }
    _filteredBookmarks = _bookmarks
        .where(
          (bookmark) =>
              bookmark.title.toLowerCase().contains(query) ||
              bookmark.text.toLowerCase().contains(query) ||
              bookmark.note.toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  void _syncCurrentFromWidget() {
    if (widget.currentIndex >= 0 && widget.currentIndex < _chapters.length) {
      _currentIndexCache = widget.currentIndex;
      _currentId = _chapters[widget.currentIndex].itemId;
    } else {
      _currentIndexCache = -1;
      _currentId = null;
    }
  }

  void _acceptChapters() {
    _chapters = List.of(widget.chapters);
    _reverseToc = widget.reverseToc;
    _syncCurrentFromWidget();
    _rebuildRows();
  }

  @override
  void didUpdateWidget(ReaderDirectorySheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.aiController != widget.aiController) {
      oldWidget.aiController.removeListener(_onAiChanged);
      widget.aiController.addListener(_onAiChanged);
    }
    if (oldWidget.aiStatuses != widget.aiStatuses) {
      _rebuildAiStatuses();
    }
    if (oldWidget.bookmarkStore != widget.bookmarkStore) {
      (oldWidget.bookmarkStore ?? ReaderBookmarkStore.instance).changes
          .removeListener(_reloadBookmarks);
      _bookmarkStore.changes.addListener(_reloadBookmarks);
      unawaited(_reloadBookmarks());
    }
    if (oldWidget.replacementStore != widget.replacementStore) {
      (oldWidget.replacementStore ?? TextReplacementStore.instance)
          .removeListener(_refreshTitles);
      _replacementStore.addListener(_refreshTitles);
      unawaited(_loadReplacements());
    }
    if (oldWidget.replacementEngine != widget.replacementEngine) {
      _refreshTitles();
    }
    final bookChanged = oldWidget.bookId != widget.bookId;
    final chaptersChanged = oldWidget.chapters != widget.chapters;
    final reverseChanged = oldWidget.reverseToc != widget.reverseToc;
    final indexChanged = oldWidget.currentIndex != widget.currentIndex;
    if (bookChanged || chaptersChanged || reverseChanged) {
      if (chaptersChanged) _wordCounts.clear();
      if (bookChanged) {
        _collapsedVolumes.clear();
        _titles = const {};
        _wordCounts.clear();
        unawaited(_reloadBookmarks());
      }
      _acceptChapters();
      if (bookChanged || chaptersChanged) _refreshTitles();
      _positionCurrent();
    } else if (indexChanged) {
      _syncCurrentFromWidget();
      _positionCurrent();
    }
    if (oldWidget.cachedWordCount != widget.cachedWordCount ||
        !setEquals(oldWidget.cachedIds, widget.cachedIds)) {
      _wordCounts.clear();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final oldExtent = _rowExtent;
    final oldOffset = _chapterScroll.hasClients ? _chapterScroll.offset : null;
    final scaler = MediaQuery.textScalerOf(context);
    // Uniform row height keeps current positioning and fast scrolling exact.
    _rowExtent = math.max(
      48,
      (scaler.scale(_dense ? 14 : 15) * 1.3).ceilToDouble() +
          (scaler.scale(12) * 1.3).ceilToDouble() +
          (_dense ? 12 : 20),
    );
    if (oldOffset == null) {
      _positionCurrent();
    } else if (_rowExtent != oldExtent) {
      _scheduleScroll(
        (oldOffset / oldExtent).floor() * _rowExtent +
            math.min(oldOffset % oldExtent, _rowExtent - 1),
      );
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _replacementCancellation?.cancel();
    _preferences.removeListener(_onPreferencesChanged);
    _bookmarkStore.changes.removeListener(_reloadBookmarks);
    _replacementStore.removeListener(_refreshTitles);
    widget.aiController.removeListener(_onAiChanged);
    _tabs.dispose();
    _chapterScroll.dispose();
    _bookmarkScroll.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _loadInitialSettings() async {
    _initializingSettings = true;
    var preferencesOk = true;
    var replacementsOk = true;
    try {
      await Future.wait([
        _preferences.load().catchError((Object _) {
          preferencesOk = false;
        }),
        _replacementStore.load().catchError((Object _) {
          replacementsOk = false;
        }),
      ]);
    } finally {
      _initializingSettings = false;
    }
    if (!mounted) return;
    if (!preferencesOk) _message('无法读取目录设置，请重新打开目录后重试');
    if (!replacementsOk) _message('无法读取替换规则，目录保留原始标题');
    _lastUseReplace = _preferences.useReplace;
    if (preferencesOk) {
      setState(() => _preferencesReady = true);
    }
    if (_preferences.useReplace && replacementsOk) _refreshTitles();
  }

  Future<void> _loadReplacements() async {
    try {
      await _replacementStore.load();
      if (mounted) _refreshTitles();
    } catch (_) {
      _message('无法读取替换规则，目录保留原始标题');
    }
  }

  void _onPreferencesChanged() {
    if (!mounted || _initializingSettings) return;
    final replaceChanged = _lastUseReplace != _preferences.useReplace;
    _lastUseReplace = _preferences.useReplace;
    setState(() {});
    if (replaceChanged) _refreshTitles();
  }

  void _onAiChanged() {
    if (mounted) setState(() {});
  }

  void _onTabChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _reloadBookmarks() async {
    final revision = ++_bookmarkRevision;
    try {
      final bookmarks = await _bookmarkStore.loadBook(widget.bookId);
      if (!mounted || revision != _bookmarkRevision) return;
      setState(() {
        _bookmarks = bookmarks;
        _rebuildFilteredBookmarks();
        _bookmarkError = null;
      });
    } catch (_) {
      if (!mounted || revision != _bookmarkRevision) return;
      setState(() => _bookmarkError = '无法读取书签');
    }
  }

  void _refreshTitles() {
    final revision = ++_titleRevision;
    _replacementCancellation?.cancel();
    _replacementCancellation = null;
    if (!mounted) return;
    setState(() {
      _titles = const {};
      _rebuildRows();
    });
    if (!_preferences.useReplace) return;
    final snapshot = _replacementStore.snapshot;
    if (!snapshot.active) return;
    final cancellation = TextReplacementCancellation();
    _replacementCancellation = cancellation;
    unawaited(_replaceTitles(revision, snapshot, cancellation));
  }

  Future<void> _replaceTitles(
    int revision,
    TextReplacementSnapshot snapshot,
    TextReplacementCancellation cancellation,
  ) async {
    final chapters = List.of(_chapters);
    final titles = <String, String>{};
    for (var start = 0; start < chapters.length; start += 200) {
      if (!mounted || revision != _titleRevision || cancellation.cancelled) {
        return;
      }
      final batch = chapters.sublist(
        start,
        math.min(start + 200, chapters.length),
      );
      try {
        final result = await _replacementEngine.transform(
          source: ChapterContent(
            blocks: [
              for (final chapter in batch) ChapterParagraph(chapter.title),
            ],
          ),
          // A real chapter title is excluded from body replacement by the
          // engine. Here every block is a title, so no block is excluded.
          chapterTitle: '',
          snapshot: snapshot,
          cancellation: cancellation,
        );
        if (!mounted || revision != _titleRevision || cancellation.cancelled) {
          return;
        }
        if (result.error == null) {
          for (var i = 0; i < batch.length; i++) {
            final block = result.content.blocks[i];
            if (block is ChapterParagraph) titles[batch[i].itemId] = block.text;
          }
        }
      } catch (_) {
        // Timeouts and invalid rules retain the original source title.
      }
      if (!mounted || revision != _titleRevision) return;
      setState(() {
        _titles = Map.of(titles);
        if (_query.isNotEmpty) _rebuildRows();
      });
      await Future<void>.delayed(Duration.zero);
    }
  }

  String _title(Chapter chapter) => _titles[chapter.itemId] ?? chapter.title;

  void _rebuildRows() {
    final source = _reverseToc ? _chapters.reversed : _chapters;
    final sourceRows = <_TocRow>[];
    String? previousVolume;
    String? volumeKey;
    final query = _query.toLowerCase();
    var index = _reverseToc ? _chapters.length - 1 : 0;
    final step = _reverseToc ? -1 : 1;
    var chapterCount = 0;
    for (final chapter in source) {
      final volume = chapter.volumeName.trim();
      if (volume != previousVolume) {
        volumeKey = volume.isEmpty ? null : 'volume:${chapter.itemId}';
        if (volumeKey != null) {
          sourceRows.add(_TocRow.volume(volumeKey, volume, index));
        }
        previousVolume = volume;
      }
      if (query.isNotEmpty) {
        if (_title(chapter).toLowerCase().contains(query) ||
            chapter.title.toLowerCase().contains(query) ||
            volume.toLowerCase().contains(query) ||
            '${index + 1}'.contains(query)) {
          sourceRows.add(_TocRow.chapter(index, volumeKey));
          chapterCount++;
        }
      } else if (!_collapsedVolumes.contains(volumeKey)) {
        sourceRows.add(_TocRow.chapter(index, volumeKey));
        chapterCount++;
      }
      index += step;
    }
    // Resolve membership before reversal: reverse reading order leaves a volume
    // header after its children, matching TocCatalogRows.
    Iterable<_TocRow> rows = sourceRows;
    if (_query.isNotEmpty) rows = rows.where((row) => !row.isVolume);
    if (_reverseToc != _descending) rows = rows.toList().reversed;
    _rows = rows.toList(growable: false);
    _chapterRowCount = chapterCount;
    _rowAnchors = [for (final row in _rows) row.index];
  }

  void _applyQuery(String value) {
    _searchDebounce?.cancel();
    setState(() {
      _query = value.trim();
      _rebuildRows();
      _rebuildFilteredBookmarks();
    });
    if (_query.isEmpty) {
      _positionCurrent();
    } else {
      _scheduleScroll(0);
      if (_bookmarkScroll.hasClients) _bookmarkScroll.jumpTo(0);
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 160), () {
      if (mounted) _applyQuery(value);
    });
  }

  void _toggleSearch() {
    setState(() => _searchOpen = !_searchOpen);
    if (_searchOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _searchOpen) _searchFocus.requestFocus();
      });
    } else {
      _searchFocus.unfocus();
      _searchController.clear();
      _applyQuery('');
    }
  }

  void _scheduleScroll(double offset) {
    final revision = ++_scrollRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          revision != _scrollRevision ||
          !_chapterScroll.hasClients) {
        return;
      }
      _chapterScroll.jumpTo(
        offset.clamp(0.0, _chapterScroll.position.maxScrollExtent),
      );
    });
  }

  void _positionCurrent() {
    if (_query.isNotEmpty) return;
    final current = _currentIndex;
    if (current < 0) return;
    final source = _reverseToc ? _chapters.reversed : _chapters;
    String? volume;
    String? previous;
    for (final item in source) {
      if (item.volumeName.trim() != previous) {
        previous = item.volumeName.trim();
        volume = previous.isEmpty ? null : 'volume:${item.itemId}';
      }
      if (item.itemId == _currentId) break;
    }
    if (_collapsedVolumes.remove(volume)) _rebuildRows();
    final position = _rows.indexWhere(
      (row) => !row.isVolume && row.index == current,
    );
    _scheduleScroll(math.max(0, position - 1) * _rowExtent);
  }

  void _toggleVolume(_TocRow row) {
    final oldOffset = _chapterScroll.hasClients ? _chapterScroll.offset : 0.0;
    final anchorIndex = (oldOffset / _rowExtent).floor();
    final anchor = _rows.isEmpty
        ? null
        : _rows[anchorIndex.clamp(0, _rows.length - 1)];
    setState(() {
      if (!_collapsedVolumes.add(row.key)) _collapsedVolumes.remove(row.key);
      _rebuildRows();
    });
    var position = anchor == null
        ? -1
        : _rows.indexWhere(
            (item) =>
                item.isVolume == anchor.isVolume &&
                (item.isVolume
                    ? item.key == anchor.key
                    : item.index == anchor.index),
          );
    final retained = position >= 0;
    if (position < 0) {
      position = _rows.indexWhere((item) => item.key == row.key);
    }
    _scheduleScroll(
      math.max(0, position) * _rowExtent +
          (retained ? oldOffset % _rowExtent : 0),
    );
  }

  Future<void> _reverseReadingOrder() async {
    final callback = widget.onReverseToc;
    if (_reversing || callback == null) return;
    final next = !_reverseToc;
    final currentId = _currentId;
    setState(() => _reversing = true);
    try {
      await callback(next);
      if (!mounted) return;
      setState(() {
        // Embedded parents may already have supplied the updated list. Pushed
        // routes retain their widget, so update their local projection here.
        if (_reverseToc != next) _chapters = _chapters.reversed.toList();
        _reverseToc = next;
        _currentId = currentId;
        _currentIndexCache = currentId == null
            ? -1
            : _chapters.indexWhere((chapter) => chapter.itemId == currentId);
        _rebuildRows();
      });
      _positionCurrent();
    } catch (error) {
      if (mounted) {
        final actual = ReaderChapterOrder.instance.isReversed(widget.bookId);
        if (_reverseToc != actual) {
          setState(() {
            _chapters = _chapters.reversed.toList();
            _reverseToc = actual;
            _currentId = currentId;
            _currentIndexCache = currentId == null
                ? -1
                : _chapters.indexWhere(
                    (chapter) => chapter.itemId == currentId,
                  );
            _rebuildRows();
          });
          _positionCurrent();
        }
      }
      _message('目录反序失败：$error');
    } finally {
      if (mounted) setState(() => _reversing = false);
    }
  }

  Future<void> _onMenu(_TocMenu action) async {
    try {
      switch (action) {
        case _TocMenu.reverse:
          await _reverseReadingOrder();
        case _TocMenu.replace:
          await _preferences.setUseReplace(!_preferences.useReplace);
        case _TocMenu.wordCount:
          await _preferences.setLoadWordCount(!_preferences.loadWordCount);
        case _TocMenu.json:
          await _exportBookmarks(markdown: false);
        case _TocMenu.markdown:
          await _exportBookmarks(markdown: true);
      }
    } catch (error) {
      _message('目录操作失败：$error');
    }
  }

  void _close() {
    if (widget.onClose case final close?) {
      close();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  void _selectChapter(int index) {
    final callback = widget.onChapterSelected;
    if (callback != null) {
      callback(_chapters[index].itemId);
    } else {
      Navigator.of(context).pop(index);
    }
  }

  void _selectBookmark(ReaderBookmark bookmark) {
    final callback = widget.onBookmarkSelected;
    if (callback != null) {
      callback(bookmark);
    } else if (widget.onChapterSelected != null) {
      widget.onChapterSelected!(bookmark.chapterId);
    } else {
      final index = _chapters.indexWhere(
        (item) => item.itemId == bookmark.chapterId,
      );
      if (index >= 0) Navigator.of(context).pop(index);
    }
  }

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _showTitle(String title) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('章节标题'),
      content: SelectableText(title),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = _preset.theme(Theme.of(context));
    final content = Theme(
      data: theme.copyWith(
        colorScheme: theme.colorScheme.copyWith(
          primary: _preset.accentColor,
          onSurface: _preset.textColor,
          surface: _surface,
        ),
      ),
      child: Material(
        color: _preset.backgroundColor,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact =
                constraints.maxHeight < 400 || constraints.maxWidth < 340;
            final hideIdentity = _compactSide || constraints.maxHeight < 260;
            final hideSummary = constraints.maxHeight < 180;
            return Column(
              children: [
                _topBar(),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      widget.embedded || _dense ? 0 : 10,
                      8,
                      widget.embedded || _dense ? 0 : 10,
                      widget.embedded || _dense ? 0 : 12,
                    ),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: _surface,
                        borderRadius: BorderRadius.circular(_dense ? 0 : 18),
                        border: Border.all(
                          color: _preset.textColor.withValues(
                            alpha: _dense ? 0 : .09,
                          ),
                        ),
                      ),
                      child: Column(
                        children: [
                          if (!hideIdentity) _bookIdentity(compact),
                          _tabBar(),
                          if (!hideSummary) _summary(),
                          Expanded(
                            child: TabBarView(
                              controller: _tabs,
                              children: [_chapterPage(), _bookmarkPage()],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
    return widget.embedded
        ? content
        : Scaffold(
            key: _compactSide
                ? const ValueKey('reader-directory-compact-side')
                : null,
            backgroundColor: _preset.backgroundColor,
            body: SafeArea(child: content),
          );
  }

  Widget _topBar() => Padding(
    padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
    child: Material(
      color: _surface,
      borderRadius: BorderRadius.circular(28),
      child: Row(
        children: [
          IconButton(
            tooltip: '返回',
            onPressed: _close,
            icon: Icon(Icons.arrow_back, color: _preset.textColor),
          ),
          Expanded(
            child: _searchOpen
                ? TextField(
                    key: const ValueKey('reader-chapter-search'),
                    controller: _searchController,
                    focusNode: _searchFocus,
                    style: TextStyle(fontSize: 15, color: _preset.textColor),
                    decoration: InputDecoration(
                      hintText: _tabs.index == 1 ? '搜索书签' : '搜索章节、卷名或章序',
                      border: InputBorder.none,
                      isDense: true,
                      hintStyle: TextStyle(
                        fontSize: 14,
                        color: _preset.mutedTextColor,
                      ),
                    ),
                    onChanged: _onSearchChanged,
                    onSubmitted: _applyQuery,
                  )
                : Text(
                    '目录',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: _preset.textColor,
                    ),
                  ),
          ),
          IconButton(
            tooltip: _searchOpen ? '关闭搜索' : '搜索',
            onPressed: _toggleSearch,
            icon: Icon(
              _searchOpen ? Icons.close : Icons.search,
              color: _preset.textColor,
            ),
          ),
          if (!_searchOpen) _menu(),
        ],
      ),
    ),
  );

  Widget _menu() => PopupMenuButton<_TocMenu>(
    tooltip: '目录菜单',
    icon: Icon(Icons.more_vert, color: _preset.textColor),
    onSelected: _onMenu,
    itemBuilder: (context) => _tabs.index == 1
        ? [
            PopupMenuItem(
              value: _TocMenu.json,
              enabled: !_exporting,
              child: const Text('导出书签 JSON'),
            ),
            PopupMenuItem(
              value: _TocMenu.markdown,
              enabled: !_exporting,
              child: const Text('导出书签 Markdown'),
            ),
          ]
        : [
            CheckedPopupMenuItem(
              value: _TocMenu.reverse,
              checked: _reverseToc,
              enabled: !_reversing && widget.onReverseToc != null,
              child: Text(_reversing ? '正在调整目录…' : '目录反序'),
            ),
            CheckedPopupMenuItem(
              value: _TocMenu.replace,
              checked: _preferences.useReplace,
              enabled: _preferencesReady,
              child: const Text('使用替换规则'),
            ),
            CheckedPopupMenuItem(
              value: _TocMenu.wordCount,
              checked: _preferences.loadWordCount,
              enabled: _preferencesReady,
              child: const Text('显示字数'),
            ),
          ],
  );

  Widget _bookIdentity(bool compact) {
    final title = widget.title.isEmpty ? '当前书籍' : widget.title;
    final book = MediaItem(
      id: widget.bookId,
      title: title,
      cover: widget.cover,
      author: widget.author,
      badge: '',
      ep: '',
      kind: 'book',
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(14, compact ? 6 : 8, 14, compact ? 6 : 12),
      child: Row(
        crossAxisAlignment: compact
            ? CrossAxisAlignment.center
            : CrossAxisAlignment.start,
        children: [
          Semantics(
            label: '$title 封面',
            image: true,
            child: ExcludeSemantics(
              child: ShelfCoverImage(
                item: book,
                width: compact ? 30 : 78,
                height: compact ? 40 : 104,
                radius: compact ? 6 : 8,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: compact
                ? Text(
                    widget.author.isEmpty ? title : '$title · ${widget.author}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: _preset.textColor,
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          height: 1.4,
                          fontWeight: FontWeight.w600,
                          color: _preset.textColor,
                        ),
                      ),
                      if (widget.author.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          widget.author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: _preset.mutedTextColor,
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14),
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: _preset.textColor.withValues(alpha: .045),
        borderRadius: BorderRadius.circular(24),
      ),
      child: TabBar(
        controller: _tabs,
        labelColor: _preset.accentColor,
        unselectedLabelColor: _preset.mutedTextColor,
        indicatorSize: TabBarIndicatorSize.tab,
        dividerHeight: 0,
        indicator: BoxDecoration(
          color: _preset.accentColor.withValues(
            alpha: _preset.isDark ? .2 : .12,
          ),
          borderRadius: BorderRadius.circular(24),
        ),
        tabs: const [
          Tab(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.format_list_bulleted, size: 18),
                SizedBox(width: 6),
                Text('章节'),
              ],
            ),
          ),
          Tab(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.bookmark_outline, size: 18),
                SizedBox(width: 6),
                Text('书签'),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget _summary() {
    final bookmarkTab = _tabs.index == 1;
    final number = _currentIndex < 0 ? 0 : _currentIndex + 1;
    final progress = _chapters.isEmpty ? 0.0 : number / _chapters.length * 100;
    final label = bookmarkTab
        ? '${_query.isEmpty ? '共' : '找到'} ${_filteredBookmarks.length} 个书签'
        : _query.isNotEmpty
        ? '找到 $_chapterRowCount 章'
        : '已读 $number / ${_chapters.length} 章 · ${progress.toStringAsFixed(1)}%';
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
      child: Column(
        children: [
          Divider(height: 1, color: _preset.textColor.withValues(alpha: .12)),
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.35,
                    color: _preset.mutedTextColor,
                  ),
                ),
              ),
              if (!bookmarkTab)
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: _preset.textColor,
                  ),
                  onPressed: () {
                    setState(() {
                      _descending = !_descending;
                      _rebuildRows();
                    });
                    _positionCurrent();
                  },
                  icon: Icon(_descending ? Icons.south : Icons.north, size: 16),
                  label: Text(
                    _descending ? '降序' : '升序',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              if (bookmarkTab && widget.onBrowseUnderlines != null)
                TextButton.icon(
                  onPressed: widget.onBrowseUnderlines,
                  icon: const Icon(Icons.format_underlined, size: 16),
                  label: const Text('全书划线'),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 40),
                    foregroundColor: _preset.textColor,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _chapterPage() {
    if (_rows.isEmpty) return _empty(_chapters.isEmpty ? '暂无章节' : '没有匹配的章节');
    return ReaderDirectoryFastScroll(
      controller: _chapterScroll,
      chapters: _chapters,
      indexes: _rowAnchors,
      preset: _preset,
      child: ListView.builder(
        key: const ValueKey('reader-directory-scroll'),
        controller: _chapterScroll,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemExtent: _rowExtent,
        padding: const EdgeInsets.only(bottom: 8),
        itemCount: _rows.length,
        itemBuilder: (context, index) => _rows[index].isVolume
            ? _volumeRow(_rows[index])
            : _chapterRow(_rows[index].index),
      ),
    );
  }

  Widget _volumeRow(_TocRow row) {
    final collapsed = _collapsedVolumes.contains(row.key);
    return Semantics(
      expanded: !collapsed,
      button: true,
      child: InkWell(
        key: ValueKey(row.key),
        onTap: () => _toggleVolume(row),
        onLongPress: () => _showTitle(row.volume),
        child: Container(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.only(left: 8, right: 22),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: _preset.textColor.withValues(alpha: .09),
                width: .5,
              ),
            ),
          ),
          child: Row(
            children: [
              Icon(
                collapsed ? Icons.chevron_right : Icons.expand_more,
                size: 18,
                color: _preset.mutedTextColor,
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Text(
                  row.volume,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: _preset.mutedTextColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  AiChapterCheckState? _statusFor(Chapter chapter) {
    final live = widget.aiController.statusFor(widget.bookId, chapter.itemId);
    if (live.running) return AiChapterCheckState.running;
    if (live.error != null) return AiChapterCheckState.failed;
    if (live.success || live.formal != null) return AiChapterCheckState.checked;
    final statuses = _aiStatusesById[chapter.itemId];
    if (statuses == null) return null;
    for (final status in statuses) {
      if (status.chapterVersion.isEmpty ||
          chapter.version.isEmpty ||
          status.chapterVersion == chapter.version) {
        return status.state == AiChapterCheckState.unchecked
            ? null
            : status.state;
      }
    }
    return null;
  }

  Widget _chapterRow(int index) {
    final chapter = _chapters[index];
    final current = chapter.itemId == _currentId;
    final cached = widget.cachedIds.contains(chapter.itemId);
    final status = _statusFor(chapter);
    final titleColor = current
        ? _preset.accentColor
        : (cached ? _preset.textColor : _preset.mutedTextColor);
    final metaColor = current ? _preset.accentColor : _preset.mutedTextColor;
    final tag = [
      if (chapter.tag.trim().isNotEmpty) chapter.tag.trim(),
      if (status != null)
        switch (status) {
          AiChapterCheckState.running => 'AI 校对中',
          AiChapterCheckState.checked => 'AI 已校验',
          AiChapterCheckState.failed => 'AI 校对失败',
          AiChapterCheckState.unchecked => '',
        },
    ].join(' · ');
    return Semantics(
      selected: current,
      button: true,
      child: Material(
        color: current
            ? _preset.accentColor.withValues(alpha: _preset.isDark ? .2 : .12)
            : Colors.transparent,
        child: InkWell(
          key: ValueKey('reader-directory-chapter-${chapter.itemId}'),
          onTap: () => _selectChapter(index),
          onLongPress: () => _showTitle(_title(chapter)),
          child: Stack(
            children: [
              Container(
                alignment: Alignment.centerLeft,
                margin: const EdgeInsets.only(left: 8, right: 22),
                padding: EdgeInsets.symmetric(vertical: _dense ? 4 : 8),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: _preset.textColor.withValues(alpha: .09),
                      width: .5,
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _title(chapter),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: _dense ? 14 : 15,
                              height: 1.3,
                              fontWeight: current
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                              color: titleColor,
                            ),
                          ),
                          if (tag.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              tag,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.3,
                                color: _preset.mutedTextColor,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (_preferences.loadWordCount)
                      _wordCount(chapter, metaColor),
                    if (!cached)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Tooltip(
                          message: '未缓存',
                          child: Icon(
                            Icons.cloud_outlined,
                            size: 14,
                            color: metaColor,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (current)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: _preset.accentColor,
                        shape: BoxShape.circle,
                        border: Border.all(color: _surface, width: 1),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _wordCount(Chapter chapter, Color color) {
    Widget label(int? count) => count == null || count < 0
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(left: 6),
            child: Text(
              '$count 字',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(fontSize: 12, color: color),
            ),
          );
    if (chapter.wordCount != null) return label(chapter.wordCount);
    final callback = widget.cachedWordCount;
    if (callback == null || !widget.cachedIds.contains(chapter.itemId)) {
      return const SizedBox.shrink();
    }
    final future = _wordCounts.putIfAbsent(chapter.itemId, () async {
      try {
        return await callback(chapter);
      } catch (_) {
        return null;
      }
    });
    return FutureBuilder<int?>(
      future: future,
      builder: (context, snapshot) => label(snapshot.data),
    );
  }

  Widget _empty(String message) => Center(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(color: _preset.mutedTextColor),
      ),
    ),
  );

  Widget _bookmarkPage() {
    if (_bookmarkError != null) {
      return Center(
        child: TextButton.icon(
          onPressed: _reloadBookmarks,
          icon: const Icon(Icons.refresh),
          label: Text('$_bookmarkError，重试'),
        ),
      );
    }
    final bookmarks = _filteredBookmarks;
    if (bookmarks.isEmpty) return _empty(_query.isEmpty ? '暂无书签' : '没有匹配的书签');
    return Scrollbar(
      controller: _bookmarkScroll,
      interactive: true,
      child: ListView.separated(
        controller: _bookmarkScroll,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.fromLTRB(22, 8, 22, 12),
        itemCount: bookmarks.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (context, index) {
          final bookmark = bookmarks[index];
          return Material(
            key: ValueKey(bookmark.key),
            color: _preset.textColor.withValues(alpha: .04),
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => _selectBookmark(bookmark),
              onLongPress: () => _bookmarkActions(bookmark),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      bookmark.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: _preset.textColor,
                      ),
                    ),
                    if (bookmark.text.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        bookmark.text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.45,
                          color: _preset.mutedTextColor,
                        ),
                      ),
                    ],
                    if (bookmark.note.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        bookmark.note,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.4,
                          color: _preset.accentColor,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _bookmarkActions(ReaderBookmark bookmark) async {
    final action = await showModalBottomSheet<_BookmarkAction>(
      context: context,
      backgroundColor: _surface,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_note),
              title: const Text('编辑备注'),
              onTap: () => Navigator.pop(context, _BookmarkAction.edit),
            ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('复制书签'),
              onTap: () => Navigator.pop(context, _BookmarkAction.copy),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除书签'),
              onTap: () => Navigator.pop(context, _BookmarkAction.delete),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    try {
      switch (action) {
        case _BookmarkAction.edit:
          await _editBookmark(bookmark);
        case _BookmarkAction.delete:
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('删除书签'),
              content: Text('删除“${bookmark.title}”的这条书签？'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('删除'),
                ),
              ],
            ),
          );
          if (confirmed == true) await _bookmarkStore.remove(bookmark.key);
        case _BookmarkAction.copy:
          await Clipboard.setData(
            ClipboardData(
              text: [
                bookmark.title,
                if (bookmark.text.isNotEmpty) bookmark.text,
                if (bookmark.note.isNotEmpty) bookmark.note,
              ].join('\n\n'),
            ),
          );
          _message('书签已复制');
      }
    } catch (error) {
      _message('书签操作失败：$error');
    }
  }

  Future<void> _editBookmark(ReaderBookmark bookmark) async {
    final note = await showDialog<String>(
      context: context,
      builder: (context) => _BookmarkNoteDialog(note: bookmark.note),
    );
    if (note == null) return;
    await _bookmarkStore.add(
      ReaderBookmark(
        bookId: bookmark.bookId,
        chapterId: bookmark.chapterId,
        title: bookmark.title,
        text: bookmark.text,
        sourceOffset: bookmark.sourceOffset,
        createdAt: bookmark.createdAt,
        note: note,
      ),
    );
  }

  Future<void> _exportBookmarks({required bool markdown}) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final bookmarks = await _bookmarkStore.loadBook(widget.bookId);
      if (bookmarks.isEmpty) {
        _message('暂无书签可导出');
        return;
      }
      final title = widget.title.isEmpty ? widget.bookId : widget.title;
      final author = widget.author.trim();
      final heading = author.isEmpty ? title : '$title $author';
      final safeName = heading.replaceAll(
        RegExp(r'[<>:"/\\|?*\x00-\x1f]'),
        '_',
      );
      final String text;
      if (markdown) {
        final output = StringBuffer('## $heading\n\n');
        for (final bookmark in bookmarks) {
          output.writeln('#### ${bookmark.title}\n');
          if (bookmark.text.trim().isNotEmpty) {
            output.writeln('###### 原文\n${bookmark.text}\n');
          }
          if (bookmark.note.trim().isNotEmpty) {
            output.writeln('###### 备注\n${bookmark.note}\n');
          }
        }
        text = output.toString();
      } else {
        text = const JsonEncoder.withIndent(
          '  ',
        ).convert(bookmarks.map((item) => item.toMap()).toList());
      }
      final target = await const PlatformTxtSink().saveText(
        fileName: 'bookmark-$safeName.${markdown ? 'md' : 'json'}',
        text: text,
      );
      _message('书签已导出：${target.path}');
    } on ExportWriteException catch (error) {
      _message(error.cancelled ? '已取消导出' : '导出失败：${error.message}');
    } catch (error) {
      _message('导出失败：$error');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }
}

class _BookmarkNoteDialog extends StatefulWidget {
  const _BookmarkNoteDialog({required this.note});
  final String note;

  @override
  State<_BookmarkNoteDialog> createState() => _BookmarkNoteDialogState();
}

class _BookmarkNoteDialogState extends State<_BookmarkNoteDialog> {
  late final _controller = TextEditingController(text: widget.note);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('编辑书签备注'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      minLines: 3,
      maxLines: 7,
      decoration: const InputDecoration(hintText: '添加备注'),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context, _controller.text),
        child: const Text('保存'),
      ),
    ],
  );
}
