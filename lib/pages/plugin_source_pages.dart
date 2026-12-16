import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_style_tokens.dart';
import '../services/legado_source_store.dart';
import '../services/plugin_manager.dart';
import '../services/plugin_media_router.dart';
import '../widgets/book_source_error.dart';
import '../widgets/book_source_switcher.dart';
import '../widgets/home/home_archive.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_media_card.dart';
import '../widgets/home/home_shelf.dart';
import '../widgets/home/home_skeleton.dart';
import '../widgets/plugin_capability_degraded.dart';
import '../widgets/plugin_source_unavailable_view.dart';
import 'legado_book_pages.dart';
import 'plugin_novel_pages.dart';
import 'search_page.dart';

/// Unified search entry point shared by HomePage, LibraryPage, Desktop title
/// bar, and desktop video chrome. Enforces strict book-source separation:
/// - Active Legado source -> [LegadoSearchPage]
/// - Effective active WASM plugin -> [PluginNovelSearchPage] or degraded view
/// - Strict separation + no available source -> [PluginSourceUnavailableView]
///   (never silently falls back to direct [SearchPage])
/// - Legacy non-separated test mode -> [SearchPage]
Future<void> openBookSourceSearch(
  BuildContext context, {
  String initialQuery = '',
  NavigatorState? navigator,
}) async {
  final nav = navigator ?? Navigator.of(context);
  final activeLegado = LegadoSourceStore.instance.activeSource;
  if (activeLegado != null) {
    await nav.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => LegadoSearchPage(
          initialSource: activeLegado,
          initialQuery: initialQuery,
        ),
      ),
    );
    return;
  }
  final active = PluginManager.instance.effectiveActivePlugin;
  if (active != null) {
    await nav.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => active.supportsSearch
            ? PluginNovelSearchPage(plugin: active, initialQuery: initialQuery)
            : PluginSourceSearchDegradedPage(plugin: active),
      ),
    );
    return;
  }
  if (PluginManager.instance.sourceSeparationEnabled) {
    await nav.push<void>(
      MaterialPageRoute<void>(
        builder: (routeCtx) => Scaffold(
          appBar: AppBar(title: const Text('搜索')),
          body: PluginSourceUnavailableView(
            featureLabel: '搜索',
            onRecovered: (plugin) {
              Navigator.pushReplacement<void, void>(
                routeCtx,
                MaterialPageRoute<void>(
                  builder: (_) => plugin.supportsSearch
                      ? PluginNovelSearchPage(
                          plugin: plugin,
                          initialQuery: initialQuery,
                        )
                      : PluginSourceSearchDegradedPage(plugin: plugin),
                ),
              );
            },
          ),
        ),
      ),
    );
    return;
  }
  await nav.push<void>(
    SearchRoute.open<void>(
      context,
      builder: (_) =>
          SearchPage(initialQuery: initialQuery.isEmpty ? null : initialQuery),
    ),
  );
}

/// Media channels supported across first-class plugin book sources.
class PluginMediaChannel {
  const PluginMediaChannel({
    required this.id,
    required this.label,
    required this.icon,
  });

  final String id;
  final String label;
  final IconData icon;

  bool isSupportedBy(InstalledPlugin plugin) {
    return switch (id) {
      'novel' => plugin.supportsHome || plugin.supportsNovelFullChain,
      'audio' => plugin.supportsAudio,
      'drama' => plugin.supportsDrama || plugin.supportsDiscover,
      'motion_comic' => plugin.supportsMotionComic,
      'comic' => plugin.supportsComic,
      _ => plugin.supportsHome,
    };
  }
}

const List<PluginMediaChannel> kPluginMediaChannels = [
  PluginMediaChannel(id: 'novel', label: '小说', icon: Icons.menu_book_outlined),
  PluginMediaChannel(id: 'audio', label: '听书', icon: Icons.headphones_outlined),
  PluginMediaChannel(
    id: 'drama',
    label: '短剧',
    icon: Icons.smart_display_outlined,
  ),
  PluginMediaChannel(
    id: 'motion_comic',
    label: '漫剧',
    icon: Icons.movie_filter_outlined,
  ),
  PluginMediaChannel(
    id: 'comic',
    label: '漫画',
    icon: Icons.auto_stories_outlined,
  ),
];

/// Home feed body rendered when a first-class WASM plugin book source is active.
/// Reuses the built-in [HomeMediaCard] + [homeShelfDelegate] grid layout so
/// covers, authors, heat/scores, and tags match the built-in store seamlessly.
class PluginSourceHomeBody extends StatefulWidget {
  const PluginSourceHomeBody({
    super.key,
    required this.plugin,
    this.loader,
    this.pageLoader,
    this.initialChannelId,
    this.showChannelStrip = true,
    this.hasHomeToolbar = false,
  });

  final InstalledPlugin plugin;

  /// Optional initial channel (e.g. `'drama'` when hosted in the bottom Drama tab).
  final String? initialChannelId;

  /// Whether to show the 5-channel selector strip at the top.
  final bool showChannelStrip;
  final bool hasHomeToolbar;

  /// Optional test loader to inject synthetic/partial items without FFI.
  /// Treated as a single complete page (no automatic load-more).
  final Future<List<PluginDiscoverItem>> Function(
    InstalledPlugin plugin,
    String channel,
  )?
  loader;

  /// Optional test page loader (offset / cursor pagination without FFI).
  final Future<PluginHomePage> Function(
    InstalledPlugin plugin,
    String channel,
    int offset,
    int limit,
    String? cursor,
  )?
  pageLoader;

  @override
  State<PluginSourceHomeBody> createState() => _PluginSourceHomeBodyState();
}

class _PluginFeedCache {
  const _PluginFeedCache({
    required this.items,
    required this.nextOffset,
    required this.nextCursor,
    required this.hasMore,
  });

  final List<PluginDiscoverItem> items;
  final int nextOffset;
  final String? nextCursor;
  final bool hasMore;
}

class _PluginSourceHomeBodyState extends State<PluginSourceHomeBody> {
  static final Map<String, _PluginFeedCache> _memoryFeedCache = {};
  static const String _diskCachePrefix = 'fq_plugin_home_cache_v1_';
  static const int _pageSize = 20;
  static const int _maxAutoFillPages = 10;

  List<PluginDiscoverItem> _items = const [];
  bool _loading = false;
  Object? _error;
  int _channelIndex = 0;
  int _loadSeq = 0;

  final ScrollController _scrollController = ScrollController();
  bool _loadingMore = false;
  bool _refreshing = false;
  bool _hasMore = false;
  int _nextOffset = 0;
  String? _nextCursor;
  Object? _loadMoreError;

  PluginMediaChannel get _channel => kPluginMediaChannels[_channelIndex];

  String _cacheKey(InstalledPlugin plugin, String channelId) =>
      '${plugin.id}@${plugin.version}::$channelId';

  String _diskCacheKey(InstalledPlugin plugin, String channelId) =>
      '$_diskCachePrefix${plugin.id}_${plugin.version}_$channelId';

  Future<List<PluginDiscoverItem>?> _readDiskCache(
    InstalledPlugin plugin,
    String channelId,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_diskCacheKey(plugin, channelId));
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      final items = decoded
          .whereType<Map>()
          .map((e) => PluginDiscoverItem.fromJson(e.cast<String, dynamic>()))
          .where((e) => e.bookId.isNotEmpty)
          .toList(growable: false);
      return items.isEmpty ? null : items;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeDiskCache(
    InstalledPlugin plugin,
    String channelId,
    List<PluginDiscoverItem> items,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final trimmed = items.take(20).map((e) => e.toJson()).toList();
      await prefs.setString(
        _diskCacheKey(plugin, channelId),
        jsonEncode(trimmed),
      );
    } catch (_) {
      // Best-effort first-screen cache.
    }
  }

  void _resetPaging() {
    _loadingMore = false;
    _refreshing = false;
    _hasMore = false;
    _nextOffset = 0;
    _nextCursor = null;
    _loadMoreError = null;
  }

  void _remember(InstalledPlugin plugin, String channelId) {
    _memoryFeedCache[_cacheKey(plugin, channelId)] = _PluginFeedCache(
      items: List<PluginDiscoverItem>.unmodifiable(_items),
      nextOffset: _nextOffset,
      nextCursor: _nextCursor,
      hasMore: _hasMore,
    );
  }

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _channelIndex = _defaultChannelIndex(widget.plugin);
    if (_channel.isSupportedBy(widget.plugin) && widget.plugin.supportsHome) {
      _loadFromCacheOrFetch();
    }
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  int _defaultChannelIndex(InstalledPlugin plugin) {
    final preferred = widget.initialChannelId;
    if (preferred != null && preferred.isNotEmpty) {
      final idx = kPluginMediaChannels.indexWhere((c) => c.id == preferred);
      if (idx >= 0) return idx;
    }
    for (var i = 0; i < kPluginMediaChannels.length; i++) {
      if (kPluginMediaChannels[i].isSupportedBy(plugin)) return i;
    }
    return 0;
  }

  @override
  void didUpdateWidget(covariant PluginSourceHomeBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.plugin.id != widget.plugin.id ||
        oldWidget.plugin.version != widget.plugin.version ||
        oldWidget.plugin.zipPath != widget.plugin.zipPath ||
        oldWidget.initialChannelId != widget.initialChannelId) {
      _loadSeq++;
      _items = const [];
      _error = null;
      _loading = false;
      _resetPaging();
      _channelIndex = _defaultChannelIndex(widget.plugin);
      if (_channel.isSupportedBy(widget.plugin) && widget.plugin.supportsHome) {
        _loadFromCacheOrFetch();
      }
    }
  }

  Future<PluginHomePage> _fetchPage(
    InstalledPlugin plugin,
    String channelId,
    int offset,
    String? cursor,
  ) {
    final injected = widget.pageLoader;
    if (injected != null) {
      return injected(plugin, channelId, offset, _pageSize, cursor);
    }
    return PluginManager.instance.homePage(
      plugin,
      channel: channelId,
      offset: offset,
      limit: _pageSize,
      cursor: cursor,
    );
  }

  void _loadFromCacheOrFetch() {
    if (widget.loader == null && widget.pageLoader == null) {
      final cached = _memoryFeedCache[_cacheKey(widget.plugin, _channel.id)];
      if (cached != null && cached.items.isNotEmpty) {
        _items = cached.items;
        _loading = false;
        _error = null;
        _nextOffset = cached.nextOffset;
        _nextCursor = cached.nextCursor;
        _hasMore = cached.hasMore;
        _loadMoreError = null;
        return;
      }
      unawaited(_loadWithDiskWarmup());
      return;
    }
    _load();
  }

  Future<void> _loadWithDiskWarmup() async {
    final seq = ++_loadSeq;
    final plugin = widget.plugin;
    final channelId = _channel.id;
    setState(() {
      _loading = true;
      _error = null;
    });
    final cached = await _readDiskCache(plugin, channelId);
    if (!mounted || seq != _loadSeq) return;
    if (cached != null && cached.isNotEmpty) {
      setState(() {
        _items = cached;
        _loading = false;
      });
    }
    await _load(
      silentIfNonEmpty: cached != null && cached.isNotEmpty,
      seq: seq,
    );
  }

  Future<void> _selectChannel(int index) async {
    if (_channelIndex == index) return;
    _loadSeq++;
    setState(() {
      _channelIndex = index;
      _items = const [];
      _error = null;
      _loading = false;
      _resetPaging();
    });
    if (_channel.isSupportedBy(widget.plugin) && widget.plugin.supportsHome) {
      if (widget.loader == null && widget.pageLoader == null) {
        final cached = _memoryFeedCache[_cacheKey(widget.plugin, _channel.id)];
        if (cached != null && cached.items.isNotEmpty) {
          setState(() {
            _items = cached.items;
            _loading = false;
            _nextOffset = cached.nextOffset;
            _nextCursor = cached.nextCursor;
            _hasMore = cached.hasMore;
            _loadMoreError = null;
          });
          return;
        }
        await _loadWithDiskWarmup();
      } else {
        await _load();
      }
    }
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _loadMoreError = null;
    });
    try {
      await _load(silentIfNonEmpty: true);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _load({bool silentIfNonEmpty = false, int? seq}) async {
    final activeSeq = seq ?? ++_loadSeq;
    final plugin = widget.plugin;
    final channelId = _channel.id;
    // 新一轮刷新 / 切频道会让尚未返回的「加载更多」失效。
    setState(() {
      _loadingMore = false;
      _loadMoreError = null;
      if (!silentIfNonEmpty || _items.isEmpty) {
        _loading = true;
        _error = null;
      }
    });
    try {
      final injected = widget.loader;
      if (injected != null) {
        final list = await injected(plugin, channelId);
        if (!mounted || activeSeq != _loadSeq) return;
        setState(() {
          _items = list;
          _loading = false;
          _error = null;
          _nextOffset = list.length;
          _nextCursor = null;
          _hasMore = false;
        });
        return;
      }
      final usesOffsetPaging =
          widget.pageLoader != null || plugin.hasCapability('home');
      final collected = <PluginDiscoverItem>[];
      final seen = <String>{};
      var offset = 0;
      String? cursor;
      var hasMore = false;
      var pages = 0;
      Object? tailError;
      while (true) {
        final PluginHomePage page;
        try {
          page = await _fetchPage(plugin, channelId, offset, cursor);
        } catch (e) {
          // 自动补页失败时保留已拿到的内容；首屏失败才显示整页错误。
          if (pages == 0) rethrow;
          hasMore = true;
          tailError = e;
          break;
        }
        if (!mounted || activeSeq != _loadSeq) return;
        pages++;
        for (final item in page.items) {
          if (seen.add(item.bookId)) collected.add(item);
        }
        final pageEmpty = page.items.isEmpty;
        if (usesOffsetPaging) {
          final next = page.nextOffset > offset
              ? page.nextOffset
              : offset + page.items.length;
          offset = next;
          if (pageEmpty) {
            hasMore = false;
            break;
          }
          // 首页不足一页（官方短剧每次只回 6 条）时继续补页：既避免首屏
          // 只剩 6 条，也保证内容高度超过视口、触底事件能正常发生。
          // 官方插件的 hasMore 在短剧 limit=20 时误报 false，因此这里
          // 不信 hasMore，只以实际返回与空页为准。
          if (collected.length < _pageSize && pages < _maxAutoFillPages) {
            continue;
          }
          hasMore = true;
          break;
        }
        final previousCursor = cursor;
        cursor = page.nextCursor;
        if (pageEmpty ||
            cursor == null ||
            cursor == previousCursor ||
            pages >= _maxAutoFillPages) {
          hasMore = false;
          break;
        }
        hasMore = true;
        if (collected.length >= _pageSize) break;
      }
      if (!mounted || activeSeq != _loadSeq) return;
      setState(() {
        _items = List<PluginDiscoverItem>.unmodifiable(collected);
        _nextOffset = offset;
        _nextCursor = cursor;
        _hasMore = hasMore && collected.isNotEmpty;
        _loadMoreError = tailError;
        _loading = false;
        _loadingMore = false;
        _error = null;
      });
      if (collected.isNotEmpty) {
        _remember(plugin, channelId);
        unawaited(_writeDiskCache(plugin, channelId, collected));
      }
    } catch (e) {
      if (!mounted || activeSeq != _loadSeq) return;
      setState(() {
        if (_items.isEmpty) {
          _error = e;
        }
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loading || _loadingMore || _refreshing || !_hasMore) return;
    final activeSeq = _loadSeq;
    final plugin = widget.plugin;
    final channelId = _channel.id;
    final sentOffset = _nextOffset;
    final sentCursor = _nextCursor;
    final usesOffsetPaging =
        widget.pageLoader != null || plugin.hasCapability('home');
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await _fetchPage(plugin, channelId, sentOffset, sentCursor);
      if (!mounted || activeSeq != _loadSeq) return;
      final seen = _items.map((e) => e.bookId).toSet();
      final added = <PluginDiscoverItem>[];
      for (final item in page.items) {
        if (seen.add(item.bookId)) added.add(item);
      }
      final pageEmpty = page.items.isEmpty;
      var hasMore = false;
      var nextOffset = _nextOffset;
      var nextCursor = _nextCursor;
      if (usesOffsetPaging) {
        nextOffset = page.nextOffset > sentOffset
            ? page.nextOffset
            : sentOffset + page.items.length;
        hasMore = !pageEmpty;
      } else {
        nextCursor = page.nextCursor;
        hasMore = !pageEmpty && nextCursor != null && nextCursor != sentCursor;
      }
      setState(() {
        if (added.isNotEmpty) {
          _items = List<PluginDiscoverItem>.unmodifiable([..._items, ...added]);
        }
        _nextOffset = nextOffset;
        _nextCursor = nextCursor;
        _hasMore = hasMore;
        _loadingMore = false;
        _loadMoreError = null;
      });
      _remember(plugin, channelId);
    } catch (e) {
      if (!mounted || activeSeq != _loadSeq) return;
      setState(() {
        _loadingMore = false;
        _loadMoreError = e;
      });
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    if (position.pixels <= 0) return;
    if (position.pixels >= position.maxScrollExtent - 360) {
      unawaited(_loadMore());
    }
  }

  Widget _buildLoadMoreFooter(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();
    final palette = HomePalette.of(context);
    if (_loadingMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
            Text(
              '正在加载更多…',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: palette.muted),
            ),
          ],
        ),
      );
    }
    if (_loadMoreError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: TextButton.icon(
            key: const ValueKey('plugin-home-load-more'),
            onPressed: _loadMore,
            icon: const Icon(Icons.refresh, size: 16),
            label: const Text('加载失败，点击重试'),
          ),
        ),
      );
    }
    if (_hasMore) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: TextButton(
            key: const ValueKey('plugin-home-load-more'),
            onPressed: _loadMore,
            child: const Text('加载更多'),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Center(
        child: Text(
          '没有更多了',
          key: const ValueKey('plugin-home-end'),
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: palette.muted),
        ),
      ),
    );
  }

  Widget _buildChannelStrip() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(homeGutter, 6, homeGutter, 4),
      child: Row(
        children: [
          for (var i = 0; i < kPluginMediaChannels.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            ChoiceChip(
              key: ValueKey(
                'plugin_media_channel_${kPluginMediaChannels[i].id}',
              ),
              avatar: Icon(kPluginMediaChannels[i].icon, size: 16),
              showCheckmark: false,
              label: Text(kPluginMediaChannels[i].label),
              selected: _channelIndex == i,
              onSelected: (_) => _selectChannel(i),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final channelSupported = _channel.isSupportedBy(widget.plugin);
    Widget content;
    if (!widget.plugin.supportsHome) {
      content = PluginCapabilityDegradedView(
        plugin: widget.plugin,
        capabilityLabel: '首页',
        onSwitchSource: () => showBookSourceSwitcherSheet(context),
      );
    } else if (!channelSupported) {
      content = PluginCapabilityDegradedView(
        plugin: widget.plugin,
        capabilityLabel: '${_channel.label}频道',
        onSwitchSource: () => showBookSourceSwitcherSheet(context),
      );
    } else if (_loading && _items.isEmpty) {
      content = SingleChildScrollView(
        padding: EdgeInsets.only(bottom: homeBottomClearance(context)),
        child: const HomeSkeleton(),
      );
    } else if (_error != null && _items.isEmpty) {
      content = BookSourceError(
        title: '${_channel.label}频道暂时无法打开',
        error: _error!,
        onRetry: _refresh,
        onSwitchSource: () => showBookSourceSwitcherSheet(context),
        bottomInset: homeBottomClearance(context),
      );
    } else {
      final kind = pluginChannelToKind(_channel.id);
      final tokens = AppStyleTokens.of(context);
      final classic = tokens.isClassic;
      final radius = classic ? 12.0 : tokens.coverRadius;
      content = LayoutBuilder(
        builder: (context, constraints) {
          final gridWidth = (constraints.maxWidth - homeGutter * 2).clamp(
            200.0,
            double.infinity,
          );
          final cardWidth = homeShelfCardWidth(context, gridWidth);
          // 桌面端默认不让鼠标拖动滚动视图，也就无法触发下拉刷新；
          // 这里放开鼠标/触控板拖动，同时保留顶部明显的刷新按钮。
          final behavior = ScrollConfiguration.of(context).copyWith(
            dragDevices: const {
              PointerDeviceKind.touch,
              PointerDeviceKind.mouse,
              PointerDeviceKind.trackpad,
              PointerDeviceKind.stylus,
              PointerDeviceKind.invertedStylus,
            },
          );
          return ScrollConfiguration(
            behavior: behavior,
            child: RefreshIndicator(
              key: const ValueKey('plugin-home-refresh-indicator'),
              onRefresh: _refresh,
              child: CustomScrollView(
                controller: _scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  SliverPadding(
                    padding: widget.hasHomeToolbar
                        ? const EdgeInsets.symmetric(horizontal: homeGutter)
                        : const EdgeInsets.fromLTRB(
                            homeGutter,
                            8,
                            homeGutter,
                            12,
                          ),
                    sliver: SliverToBoxAdapter(
                      child: _PluginSourceBanner(
                        plugin: widget.plugin,
                        hasHomeToolbar: widget.hasHomeToolbar,
                        onRefresh: _refresh,
                        refreshing: _refreshing,
                      ),
                    ),
                  ),
                  if (_items.isEmpty)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(child: Text('当前频道暂无内容')),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: homeGutter,
                      ),
                      sliver: SliverGrid(
                        gridDelegate: homeShelfDelegate(context, gridWidth),
                        delegate: SliverChildBuilderDelegate((context, index) {
                          final raw = _items[index];
                          final media = raw.toMediaItem(
                            kind: kind,
                            source: widget.plugin.id,
                          );
                          return HomeMediaCard(
                            item: media,
                            coverWidth: cardWidth,
                            radius: radius,
                            titleSize: classic ? 15 : homeCardTitleSize,
                            archiveCode: classic ? null : homeFileCode(media),
                            onTap: () => openPluginMediaCard(
                              context,
                              plugin: widget.plugin,
                              item: raw,
                              channelId: _channel.id,
                            ),
                          );
                        }, childCount: _items.length),
                      ),
                    ),
                  SliverToBoxAdapter(child: _buildLoadMoreFooter(context)),
                  SliverToBoxAdapter(
                    child: SizedBox(height: homeBottomClearance(context)),
                  ),
                ],
              ),
            ),
          );
        },
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.showChannelStrip) _buildChannelStrip(),
        Expanded(child: content),
      ],
    );
  }
}

class _PluginSourceBanner extends StatelessWidget {
  const _PluginSourceBanner({
    required this.plugin,
    required this.hasHomeToolbar,
    required this.onRefresh,
    required this.refreshing,
  });

  final InstalledPlugin plugin;
  final bool hasHomeToolbar;
  final Future<void> Function() onRefresh;
  final bool refreshing;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    // 桌面端用滚轮滚动时不会产生下拉手势；显式刷新按钮保证随时能重新拉取。
    final refreshButton = IconButton(
      key: const ValueKey('plugin-home-refresh'),
      tooltip: '刷新',
      visualDensity: VisualDensity.compact,
      onPressed: refreshing ? null : onRefresh,
      icon: refreshing
          ? const SizedBox(
              width: 17,
              height: 17,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.refresh, size: 19),
    );
    final rankings = TextButton.icon(
      onPressed: () => Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => PluginSourceRankPage(plugin: plugin),
        ),
      ),
      icon: Icon(
        plugin.supportsRankings ? Icons.leaderboard_outlined : Icons.block,
        size: 17,
      ),
      label: Text(plugin.supportsRankings ? '榜单' : '不支持榜单'),
    );
    if (hasHomeToolbar) {
      final unavailable = [
        if (!plugin.supportsSearch) '搜索',
        if (!plugin.supportsCategories) '分类',
      ];
      return Row(
        children: [
          Expanded(
            child: Text(
              unavailable.isEmpty ? '推荐作品' : '当前书源不支持${unavailable.join('、')}',
              style: unavailable.isEmpty
                  ? Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    )
                  : Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: palette.muted),
            ),
          ),
          Flexible(
            child: Align(alignment: Alignment.centerRight, child: rankings),
          ),
          refreshButton,
        ],
      );
    }
    final caps = plugin.capabilityLabels.join(' / ');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: palette.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                plugin.isOfficial
                    ? Icons.verified_outlined
                    : Icons.extension_outlined,
                size: 18,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '当前书源：${plugin.name}（v${plugin.version}）· $caps',
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: palette.ink),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              refreshButton,
              TextButton(
                onPressed: () => showBookSourceSwitcherSheet(context),
                child: const Text('切换'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ActionChip(
                avatar: Icon(
                  plugin.supportsSearch ? Icons.search : Icons.block,
                  size: 16,
                ),
                label: Text(plugin.supportsSearch ? '搜索' : '搜索(未支持)'),
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => plugin.supportsSearch
                          ? PluginNovelSearchPage(plugin: plugin)
                          : PluginSourceSearchDegradedPage(plugin: plugin),
                    ),
                  );
                },
              ),
              ActionChip(
                avatar: Icon(
                  plugin.supportsCategories
                      ? Icons.category_outlined
                      : Icons.block,
                  size: 16,
                ),
                label: Text(plugin.supportsCategories ? '分类' : '分类(未支持)'),
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => PluginSourceCategoryPage(plugin: plugin),
                    ),
                  );
                },
              ),
              rankings,
            ],
          ),
        ],
      ),
    );
  }
}

/// Category page routed from HomePage when a plugin book source is active.
/// Uses a clean responsive category tile grid matching the built-in style.
class PluginSourceCategoryPage extends StatefulWidget {
  const PluginSourceCategoryPage({super.key, required this.plugin});

  final InstalledPlugin plugin;

  @override
  State<PluginSourceCategoryPage> createState() =>
      _PluginSourceCategoryPageState();
}

class _PluginSourceCategoryPageState extends State<PluginSourceCategoryPage> {
  static final Map<String, List<PluginCategoryItem>> _categoryCache = {};

  List<PluginCategoryItem> _categories = const [];
  bool _loading = false;
  Object? _error;

  String get _cacheKey => '${widget.plugin.id}@${widget.plugin.version}';

  @override
  void initState() {
    super.initState();
    if (widget.plugin.supportsCategories) {
      final cached = _categoryCache[_cacheKey];
      if (cached != null && cached.isNotEmpty) {
        _categories = cached;
      } else {
        _load();
      }
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await PluginManager.instance.categories(widget.plugin);
      if (list.isNotEmpty) {
        _categoryCache[_cacheKey] = list;
      }
      if (!mounted) return;
      setState(() {
        _categories = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(title: Text('${widget.plugin.name} · 分类')),
      body: !widget.plugin.supportsCategories
          ? PluginCapabilityDegradedView(
              plugin: widget.plugin,
              capabilityLabel: '分类',
              onSwitchSource: () => showBookSourceSwitcherSheet(context),
            )
          : _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? BookSourceError(title: '未能打开分类', error: _error!, onRetry: _load)
          : LayoutBuilder(
              builder: (context, constraints) {
                final cols = constraints.maxWidth >= 900
                    ? 5
                    : (constraints.maxWidth >= 600 ? 4 : 3);
                return GridView.builder(
                  padding: const EdgeInsets.all(homeGutter),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: 2.35,
                  ),
                  itemCount: _categories.length,
                  itemBuilder: (_, index) {
                    final cat = _categories[index];
                    return Material(
                      color: palette.surface,
                      borderRadius: BorderRadius.circular(10),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () {
                          if (!widget.plugin.supportsSearch) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  '当前书源「${widget.plugin.name}」未声明「搜索」能力',
                                ),
                              ),
                            );
                            return;
                          }
                          Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                              builder: (_) => PluginNovelSearchPage(
                                plugin: widget.plugin,
                                initialQuery: cat.name,
                              ),
                            ),
                          );
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: palette.line),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                cat.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: palette.ink,
                                ),
                              ),
                              if (cat.count > 0)
                                Text(
                                  '${cat.count} 本',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: palette.muted,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
    );
  }
}

/// Rankings page routed from HomePage when a plugin book source is active.
/// Renders built-in-style rank cards with cover artwork, rank medal, author,
/// heat/score, category/tag pills, and synopsis excerpt.
class PluginSourceRankPage extends StatefulWidget {
  const PluginSourceRankPage({super.key, required this.plugin, this.loader});

  final InstalledPlugin plugin;
  final Future<List<PluginRankItem>> Function(InstalledPlugin plugin)? loader;

  @override
  State<PluginSourceRankPage> createState() => _PluginSourceRankPageState();
}

class _PluginSourceRankPageState extends State<PluginSourceRankPage> {
  static final Map<String, List<PluginRankItem>> _rankCache = {};

  List<PluginRankItem> _items = const [];
  bool _loading = false;
  Object? _error;

  String get _cacheKey => '${widget.plugin.id}@${widget.plugin.version}';

  @override
  void initState() {
    super.initState();
    if (widget.plugin.supportsRankings) {
      if (widget.loader == null) {
        final cached = _rankCache[_cacheKey];
        if (cached != null && cached.isNotEmpty) {
          _items = cached;
          return;
        }
      }
      _load();
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = widget.loader != null
          ? await widget.loader!(widget.plugin)
          : await PluginManager.instance.rankings(widget.plugin);
      if (widget.loader == null && list.isNotEmpty) {
        _rankCache[_cacheKey] = list;
      }
      if (!mounted) return;
      setState(() {
        _items = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  Color _rankBadgeColor(int rank, HomePalette palette) => switch (rank) {
    1 => const Color(0xFFD93829),
    2 => const Color(0xFFE67E22),
    3 => const Color(0xFFD4A017),
    _ => palette.muted.withValues(alpha: 0.72),
  };

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(title: Text('${widget.plugin.name} · 榜单')),
      body: !widget.plugin.supportsRankings
          ? PluginCapabilityDegradedView(
              plugin: widget.plugin,
              capabilityLabel: '榜单',
              onSwitchSource: () => showBookSourceSwitcherSheet(context),
            )
          : _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? BookSourceError(title: '未能打开榜单', error: _error!, onRetry: _load)
          : ListView.separated(
              padding: const EdgeInsets.all(homeGutter),
              itemCount: _items.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (_, index) {
                final item = _items[index];
                final discover = item.toDiscoverItem();
                final media = discover.toMediaItem(source: widget.plugin.id);
                final badgeColor = _rankBadgeColor(item.rank, palette);
                return Material(
                  color: palette.surface,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      if (!widget.plugin.supportsDetail) return;
                      Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => PluginNovelDetailPage(
                            plugin: widget.plugin,
                            bookId: item.bookId,
                            initialTitle: item.title,
                            initialItem: discover,
                          ),
                        ),
                      );
                    },
                    child: Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: palette.line),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Stack(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: SizedBox(
                                  width: 68,
                                  height: 92,
                                  child: StoryCover(
                                    item: media,
                                    cacheWidth: 204,
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 0,
                                left: 0,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: badgeColor,
                                    borderRadius: const BorderRadius.only(
                                      topLeft: Radius.circular(8),
                                      bottomRight: Radius.circular(8),
                                    ),
                                  ),
                                  child: Text(
                                    '${item.rank}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: palette.ink,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  [
                                    if (item.author.isNotEmpty) item.author,
                                    if (item.category.isNotEmpty) item.category,
                                    if (item.score.isNotEmpty) item.score,
                                  ].join(' · '),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: palette.muted,
                                  ),
                                ),
                                if (item.intro.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    item.intro,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      height: 1.35,
                                      color: palette.muted,
                                    ),
                                  ),
                                ],
                                if (item.tags.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      for (final tag in item.tags.take(3))
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: palette.canvas,
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                            border: Border.all(
                                              color: palette.line,
                                            ),
                                          ),
                                          child: Text(
                                            tag,
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              color: palette.muted,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
    );
  }
}

/// Drama bottom-nav tab powered strictly by the active WASM book source plugin
/// (never directly calling Fanqie drama content APIs).
class PluginDramaTabPage extends StatefulWidget {
  const PluginDramaTabPage({super.key});

  @override
  State<PluginDramaTabPage> createState() => _PluginDramaTabPageState();
}

class _PluginDramaTabPageState extends State<PluginDramaTabPage> {
  @override
  void initState() {
    super.initState();
    PluginManager.instance.init();
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      body: SafeArea(
        bottom: false,
        child: ListenableBuilder(
          listenable: PluginManager.instance,
          builder: (context, _) {
            final plugin = PluginManager.instance.effectiveActivePlugin;
            if (plugin == null) {
              return const PluginSourceUnavailableView(
                featureLabel: '短剧频道',
                reserveBottomDockClearance: true,
              );
            }
            return PluginSourceHomeBody(
              plugin: plugin,
              initialChannelId: 'drama',
              showChannelStrip: false,
            );
          },
        ),
      ),
    );
  }
}

/// Degraded search page shown when the active plugin does not declare `search`.
class PluginSourceSearchDegradedPage extends StatelessWidget {
  const PluginSourceSearchDegradedPage({super.key, required this.plugin});

  final InstalledPlugin plugin;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${plugin.name} · 搜索')),
      body: PluginCapabilityDegradedView(
        plugin: plugin,
        capabilityLabel: '搜索',
        onSwitchSource: () => showBookSourceSwitcherSheet(context),
      ),
    );
  }
}

/// Book comments section embedded in `PluginNovelDetailPage`.
class PluginBookCommentsSection extends StatefulWidget {
  const PluginBookCommentsSection({
    super.key,
    required this.plugin,
    required this.bookId,
  });

  final InstalledPlugin plugin;
  final String bookId;

  @override
  State<PluginBookCommentsSection> createState() =>
      _PluginBookCommentsSectionState();
}

class _PluginBookCommentsSectionState extends State<PluginBookCommentsSection> {
  List<PluginCommentItem> _comments = const [];
  bool _loading = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    if (widget.plugin.supportsBookReviews) {
      _load();
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await PluginManager.instance.bookComments(
        widget.plugin,
        widget.bookId,
      );
      if (!mounted) return;
      setState(() {
        _comments = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.plugin.supportsBookReviews) {
      return PluginCapabilityDegradedView(
        plugin: widget.plugin,
        capabilityLabel: '评论',
        compact: true,
      );
    }
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null) {
      return BookSourceError(title: '未能打开评论', error: _error!, onRetry: _load);
    }
    if (_comments.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Text('暂无书评'),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            '书评（${_comments.length}）',
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
        for (final c in _comments.take(10))
          ListTile(
            dense: true,
            title: Text(c.author),
            subtitle: Text(
              c.content,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: c.likes > 0 ? Text('👍 ${c.likes}') : null,
          ),
      ],
    );
  }
}
