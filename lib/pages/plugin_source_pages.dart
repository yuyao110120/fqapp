import 'dart:async';
import 'dart:convert';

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
  final Future<List<PluginDiscoverItem>> Function(
    InstalledPlugin plugin,
    String channel,
  )?
  loader;

  @override
  State<PluginSourceHomeBody> createState() => _PluginSourceHomeBodyState();
}

class _PluginSourceHomeBodyState extends State<PluginSourceHomeBody> {
  static final Map<String, List<PluginDiscoverItem>> _memoryFeedCache = {};
  static const String _diskCachePrefix = 'fq_plugin_home_cache_v1_';

  List<PluginDiscoverItem> _items = const [];
  bool _loading = false;
  Object? _error;
  int _channelIndex = 0;
  int _loadSeq = 0;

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

  @override
  void initState() {
    super.initState();
    _channelIndex = _defaultChannelIndex(widget.plugin);
    if (_channel.isSupportedBy(widget.plugin) && widget.plugin.supportsHome) {
      _loadFromCacheOrFetch();
    }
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
        oldWidget.initialChannelId != widget.initialChannelId) {
      _loadSeq++;
      _items = const [];
      _error = null;
      _channelIndex = _defaultChannelIndex(widget.plugin);
      if (_channel.isSupportedBy(widget.plugin) && widget.plugin.supportsHome) {
        _loadFromCacheOrFetch();
      }
    }
  }

  void _loadFromCacheOrFetch() {
    if (widget.loader == null) {
      final cached = _memoryFeedCache[_cacheKey(widget.plugin, _channel.id)];
      if (cached != null && cached.isNotEmpty) {
        _items = cached;
        _loading = false;
        _error = null;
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
      _memoryFeedCache[_cacheKey(plugin, channelId)] = cached;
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
    });
    if (_channel.isSupportedBy(widget.plugin) && widget.plugin.supportsHome) {
      final cached = widget.loader == null
          ? _memoryFeedCache[_cacheKey(widget.plugin, _channel.id)]
          : null;
      if (cached != null && cached.isNotEmpty) {
        setState(() {
          _items = cached;
          _loading = false;
        });
      } else if (widget.loader == null) {
        await _loadWithDiskWarmup();
      } else {
        await _load();
      }
    }
  }

  Future<void> _load({bool silentIfNonEmpty = false, int? seq}) async {
    final activeSeq = seq ?? ++_loadSeq;
    final plugin = widget.plugin;
    final channelId = _channel.id;
    if (!silentIfNonEmpty || _items.isEmpty) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final list = widget.loader != null
          ? await widget.loader!(plugin, channelId)
          : await PluginManager.instance.home(plugin, channel: channelId);
      if (widget.loader == null && list.isNotEmpty) {
        _memoryFeedCache[_cacheKey(plugin, channelId)] = list;
        unawaited(_writeDiskCache(plugin, channelId, list));
      }
      if (!mounted || activeSeq != _loadSeq) return;
      setState(() {
        _items = list;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || activeSeq != _loadSeq) return;
      setState(() {
        if (_items.isEmpty) {
          _error = e;
        }
        _loading = false;
      });
    }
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
        onRetry: _load,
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
          return RefreshIndicator(
            onRefresh: _load,
            child: CustomScrollView(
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
                    padding: const EdgeInsets.symmetric(horizontal: homeGutter),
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
                SliverToBoxAdapter(
                  child: SizedBox(height: homeBottomClearance(context)),
                ),
              ],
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
  });

  final InstalledPlugin plugin;
  final bool hasHomeToolbar;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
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
