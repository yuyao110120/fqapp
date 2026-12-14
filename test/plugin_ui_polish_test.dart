import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/pages/plugin_novel_pages.dart';
import 'package:fqapp/pages/plugin_source_pages.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/services/plugin_media_router.dart';
import 'package:fqapp/widgets/home/home_media_card.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const officialPlugin = InstalledPlugin(
    id: 'org.fqapp.novel_official',
    name: '官方全媒体书源',
    version: '1.2.2',
    author: 'fqapp',
    description: '全媒体书源',
    zipPath: '/tmp/novel.zip',
    capabilities: [
      'home',
      'search',
      'categories',
      'rankings',
      'detail',
      'chapters',
      'content',
      'bookReviews',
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

  final example = PluginDiscoverItem.fromJson({
    'bookId': 'first',
    'title': '清晨的书店',
  });

  testWidgets(
    'compact home keeps the first title and ranking above the dock after retry',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var attempts = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.only(top: 130),
              child: PluginSourceHomeBody(
                plugin: officialPlugin,
                hasHomeToolbar: true,
                loader: (plugin, channel) async {
                  if (++attempts == 1) throw StateError('UPSTREAM_ERROR');
                  return [example];
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('UPSTREAM_ERROR'), findsNothing);
      expect(find.text('切换书源').hitTestable(), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('榜单').hitTestable(), findsOneWidget);
      expect(find.text('搜索'), findsNothing);
      expect(find.text('分类'), findsNothing);
      expect(
        tester.getBottomLeft(find.text(example.title)).dy,
        lessThan(640 - 72),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'source search focuses on entry and retries only the submitted query',
    (tester) async {
      final queries = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: PluginNovelSearchPage(
            plugin: officialPlugin,
            searchLoader: (plugin, query) async {
              queries.add(query);
              if (query == '1984') throw StateError('UPSTREAM_ERROR');
              return const [];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await tester.enterText(field, ' 1984 ');
      await tester.pump();
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull,
      );
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      expect(queries, ['1984']);
      expect(find.textContaining('UPSTREAM_ERROR'), findsNothing);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(queries, ['1984', '1984']);
      await tester.enterText(field, '新书名');
      await tester.pumpAndSettle();
      expect(find.text('重试'), findsNothing);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(queries, ['1984', '1984', '新书名']);
      expect(find.textContaining('未找到「新书名」'), findsOneWidget);
    },
  );

  testWidgets(
    'editing and resubmitting the same keyword ignores a late failure',
    (tester) async {
      final pending = Completer<List<PluginDiscoverItem>>();
      var attempts = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginNovelSearchPage(
            plugin: officialPlugin,
            initialQuery: '书店',
            searchLoader: (plugin, query) async {
              if (++attempts == 1) return pending.future;
              return [example];
            },
          ),
        ),
      );
      await tester.pump();
      final field = find.byType(TextField);
      await tester.enterText(field, '书');
      await tester.enterText(field, '书店');
      await tester.pump();
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      pending.completeError(StateError('late failure'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.text(example.title), findsOneWidget);
      expect(find.text('重试'), findsNothing);
    },
  );

  testWidgets(
    'detail opened with a preview distinguishes a failed directory from an empty one',
    (tester) async {
      var attempts = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PluginNovelDetailPage(
            plugin: officialPlugin,
            bookId: example.bookId,
            initialTitle: example.title,
            initialItem: example,
            detailLoader: (plugin, id) async => PluginBookDetail.fromJson({
              'bookId': id,
              'title': example.title,
            }),
            chaptersLoader: (plugin, id) async {
              if (++attempts == 1) throw StateError('UPSTREAM_ERROR');
              return const [];
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('暂无章节目录'), findsNothing);
      expect(find.textContaining('UPSTREAM_ERROR'), findsNothing);
      expect(find.text('加入书架'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('暂无章节目录'), findsOneWidget);
    },
  );

  test(
    'pluginChannelToKind maps all 5 media channels to native MediaItem kinds',
    () {
      expect(pluginChannelToKind('novel'), 'book');
      expect(pluginChannelToKind('audio'), 'audio');
      expect(pluginChannelToKind('drama'), 'video');
      expect(pluginChannelToKind('motion_comic'), 'manju');
      expect(pluginChannelToKind('comic'), 'manga');
    },
  );

  testWidgets(
    'PluginSourceHomeBody renders built-in HomeMediaCard grid and degrades gracefully on sparse third-party fields',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PluginSourceHomeBody(
              plugin: officialPlugin,
              loader: (_, _) async => const [
                PluginDiscoverItem(
                  bookId: 'b1',
                  title: '完整元数据作品',
                  author: '作者甲',
                  category: '玄幻',
                  intro: '精彩简介',
                  latestChapter: '第100章',
                  status: 'ongoing',
                  tags: ['爽文', '热血'],
                  coverUrl: '',
                  hot: '9.4分',
                  wordCount: 1500000,
                ),
                // Sparse third-party item with almost all optional fields missing.
                PluginDiscoverItem(
                  bookId: 'b2',
                  title: '',
                  author: '',
                  category: '',
                  intro: '',
                  latestChapter: '',
                  status: '',
                  tags: [],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(HomeMediaCard), findsNWidgets(2));
      expect(find.byType(StoryCover), findsNWidgets(2));
      expect(find.text('完整元数据作品'), findsOneWidget);
      expect(find.text('未命名作品'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'PluginSourceRankPage renders StoryCover rank cards with score, tags, and sparse fallback',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: PluginSourceRankPage(
            plugin: officialPlugin,
            loader: (_) async => const [
              PluginRankItem(
                rank: 1,
                bookId: 'r1',
                title: '榜首作品',
                author: '大神',
                score: '9800万热度',
                category: '都市',
                intro: '简介内容',
                tags: ['都市', '逆袭'],
              ),
              PluginRankItem(
                rank: 2,
                bookId: 'r2',
                title: '极简第三方榜单项',
                author: '',
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(StoryCover), findsNWidgets(2));
      expect(find.text('榜首作品'), findsOneWidget);
      expect(find.textContaining('9800万热度'), findsOneWidget);
      expect(find.text('逆袭'), findsOneWidget);
      expect(find.text('极简第三方榜单项'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'PluginNovelDetailPage renders native-parity hero cover, pills, tags, and chapters',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: PluginNovelDetailPage(
            plugin: officialPlugin,
            bookId: 'b1',
            initialTitle: '大奉打更人',
            detailLoader: (_, _) async => const PluginBookDetail(
              bookId: 'b1',
              title: '大奉打更人',
              author: '卖报小郎君',
              intro: '这个世界，有儒；有道；有佛。',
              category: '仙侠',
              status: 'completed',
              wordCount: 3800000,
              chapterCount: 2,
              latestChapter: '第二章',
              score: '9.6分',
              tags: ['仙侠', '探案'],
            ),
            chaptersLoader: (_, _) async => const [
              PluginChapterItem(
                chapterId: 'c1',
                title: '第一章 牢狱之灾',
                index: 0,
                volume: '',
              ),
              PluginChapterItem(
                chapterId: 'c2',
                title: '第二章 税银案',
                index: 1,
                volume: '',
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(StoryCover), findsOneWidget);
      expect(find.text('卖报小郎君'), findsOneWidget);
      expect(find.text('已完结'), findsOneWidget);
      expect(find.text('380.0万字'), findsOneWidget);
      expect(find.text('9.6分'), findsOneWidget);
      expect(find.text('#探案'), findsOneWidget);
      expect(find.text('开始阅读'), findsOneWidget);
      expect(find.text('目录（共 2 章）'), findsOneWidget);
      expect(find.text('第一章 牢狱之灾'), findsOneWidget);
    },
  );
}
