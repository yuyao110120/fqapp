import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/pages/plugin_source_pages.dart';
import 'package:fqapp/services/plugin_manager.dart';

const _official = InstalledPlugin(
  id: 'org.fqapp.novel_official',
  name: '官方全媒体书源',
  version: '1.2.3',
  author: 'FQApp',
  description: '五类频道官方书源',
  zipPath: '/tmp/official.zip',
  capabilities: [
    'home',
    'search',
    'categories',
    'rankings',
    'detail',
    'chapters',
    'content',
    'audio',
    'drama',
    'motion_comic',
    'comic',
  ],
  httpHosts: [],
  signedRequestHosts: ['api5-normal-sinfonlineb.fqnovel.com'],
  trustLevel: 'official',
  enabled: true,
  publisher: 'official:org.fqapp',
);

PluginDiscoverItem _item(String prefix, int index) => PluginDiscoverItem(
  bookId: '$prefix-$index',
  title: '$prefix $index',
  author: '作者$index',
  category: '都市',
  intro: '简介$index',
  latestChapter: '第$index章',
  status: 'ongoing',
  tags: const ['热播'],
);

Future<void> _dragToBottom(WidgetTester tester, {int times = 14}) async {
  for (var i = 0; i < times; i++) {
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -1500));
    await tester.pumpAndSettle();
  }
}

void main() {
  test('plugin discover helpers normalize Python-style flags', () {
    expect(pluginCursorOf('None'), isNull);
    expect(pluginCursorOf('null'), isNull);
    expect(pluginCursorOf(''), isNull);
    expect(pluginCursorOf('abc'), 'abc');
    expect(pluginCursorOf(42), '42');
    expect(pluginFlagOf('False'), isFalse);
    expect(pluginFlagOf('True'), isTrue);
    expect(pluginFlagOf(1), isTrue);
    expect(pluginFlagOf(null), isFalse);
  });

  testWidgets('短剧频道首屏不足一页时自动续页，取完所有页后停止且不再请求', (tester) async {
    final calls = <int>[];
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSourceHomeBody(
            plugin: _official,
            initialChannelId: 'drama',
            showChannelStrip: false,
            pageLoader: (plugin, channel, offset, limit, cursor) async {
              calls.add(offset);
              expect(channel, 'drama');
              expect(limit, 20);
              if (offset >= 12) {
                return PluginHomePage(items: const [], nextOffset: offset);
              }
              // 官方短剧插件每次只返回 6 条，且 hasMore 在 limit=20 时
              // 误报 false；客户端必须以实际返回与空页为准。
              return PluginHomePage(
                items: [
                  for (var i = offset; i < offset + 6; i++) _item('短剧', i),
                ],
                nextOffset: offset + 6,
                hasMore: false,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, [0, 6, 12]);
    expect(find.text('短剧 0'), findsOneWidget);

    await _dragToBottom(tester, times: 4);
    expect(find.text('没有更多了'), findsOneWidget);
    expect(find.text('短剧 11'), findsOneWidget);
    // 已到末页：继续下拉/触底不再发请求。
    await _dragToBottom(tester, times: 3);
    expect(calls, [0, 6, 12]);
  });

  testWidgets('小说频道触底自动加载下一页，直到空页；刷新后回到第一页', (tester) async {
    final calls = <String>[];
    var generation = 0;
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSourceHomeBody(
            plugin: _official,
            initialChannelId: 'novel',
            showChannelStrip: false,
            pageLoader: (plugin, channel, offset, limit, cursor) async {
              calls.add('$generation:$channel:$offset');
              if (offset >= 60) {
                return PluginHomePage(items: const [], nextOffset: offset);
              }
              return PluginHomePage(
                items: [
                  for (var i = offset; i < offset + 20; i++)
                    _item('轮$generation 小说', i),
                ],
                nextOffset: offset + 20,
                hasMore: true,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, ['0:novel:0']);

    await _dragToBottom(tester);
    expect(calls, ['0:novel:0', '0:novel:20', '0:novel:40', '0:novel:60']);
    expect(find.text('没有更多了'), findsOneWidget);
    expect(find.text('轮0 小说 59'), findsOneWidget);

    // 滚回顶部并点刷新按钮：重新从 offset 0 拉取最新一代数据。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 6000));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 6000));
    await tester.pumpAndSettle();
    // 回到顶部途中可能已经触发过一次下拉刷新；清空记录后单独验证按钮。
    calls.clear();
    generation = 1;
    final refresh = find.byKey(const ValueKey('plugin-home-refresh'));
    await tester.ensureVisible(refresh);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    // 刷新只取第一页（头条已换新）；旧一代的后续页面被丢弃。
    expect(calls, ['1:novel:0']);
    expect(find.text('轮1 小说 0'), findsOneWidget);
    expect(find.text('轮0 小说 0'), findsNothing);
  });

  testWidgets('短剧频道下拉手势会触发重新拉取', (tester) async {
    var loads = 0;
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSourceHomeBody(
            plugin: _official,
            initialChannelId: 'drama',
            showChannelStrip: false,
            pageLoader: (plugin, channel, offset, limit, cursor) async {
              if (offset == 0) loads++;
              if (offset >= 12) {
                return PluginHomePage(items: const [], nextOffset: offset);
              }
              return PluginHomePage(
                items: [
                  for (var i = offset; i < offset + 6; i++) _item('剧', i),
                ],
                nextOffset: offset + 6,
                hasMore: false,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, 1);
    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, 420),
      1200,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(loads, 2);
  });
}
