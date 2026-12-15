import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/main.dart';
import 'package:fqapp/models/homepage_page.dart';
import 'package:fqapp/pages/home_provider.dart';
import 'package:fqapp/pages/settings_page.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/desktop_platform.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/platform_capabilities.dart';
import 'package:fqapp/services/shelf_group_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/services/shelf_view_store.dart';
import 'package:fqapp/widgets/classic_shell_dock.dart';
import 'package:fqapp/widgets/desktop_app_frame.dart';
import 'package:fqapp/widgets/desktop_shell_scope.dart';
import 'package:fqapp/widgets/desktop_settings_body.dart';
import 'package:fqapp/widgets/shell_dock.dart';

import 'support/fakes.dart';

/// macOS 端口：macOS 与 Windows 共用桌面外壳（NavigationRail），
/// 不再退回底部 dock 的移动版式。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory hiveDirectory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    hiveDirectory = await Directory.systemTemp.createTemp('fqapp-macos-shell-');
    Hive.init(hiveDirectory.path);
    await LibraryStore.instance.init();
    await ShelfStore.instance.init();
    await ShelfGroupStore.instance.init();
    await ShelfViewStore.instance.load();
  });

  tearDown(() async {
    await Hive.close();
    if (hiveDirectory.existsSync()) {
      await hiveDirectory.delete(recursive: true);
    }
  });

  test('macOS 被当作桌面外壳，但仍不是 Windows', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      expect(isMacOSDesktop, isTrue);
      expect(isWindowsDesktop, isFalse);
      expect(isDesktopShell, isTrue);
      expect(isMediaDesktop, isTrue);
      expect(supportsVideoPlayback, isTrue);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('Android 与 iOS 不进入桌面外壳', () {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        expect(isDesktopShell, isFalse, reason: platform.name);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  testWidgets('macOS 根壳走 DesktopAppFrame，不再渲染底部 dock', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      desktopTab.value = 0;
      DesktopPlatform.fullscreen.value = false;
      addTearDown(() {
        desktopTab.value = 0;
        DesktopPlatform.fullscreen.value = false;
      });

      final store = AppThemeStyleStore();
      addTearDown(store.dispose);
      await pumpReaderWidget(
        tester,
        _withFakeHome(
          FqApp(
            initializer: _isolatedStartup,
            backendStarter: () async {},
            styleStore: store,
          ),
        ),
      );
      await pumpReaderAndSettle(tester);

      expect(find.byType(DesktopAppFrame), findsOneWidget);
      expect(find.byType(ShellDock), findsNothing);
      expect(find.byType(ClassicShellDock), findsNothing);

      await tester.tap(find.byKey(const Key('desktop-settings')));
      await pumpReaderAndSettle(tester);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byType(DesktopSettingsBody), findsOneWidget);

      await pumpReaderWidget(tester, const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('macOS 侧栏在短剧 tab 也保持通高，不切成 Windows 的悬浮导航', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      desktopTab.value = 0;
      DesktopShellState.reset();
      await tester.pumpWidget(
        const MaterialApp(home: DesktopAppFrame(child: SizedBox.expand())),
      );
      await tester.pumpAndSettle();
      final homeSize = tester.getSize(find.byKey(const Key('desktop-nav-pane')));

      desktopTab.value = 1;
      await tester.pumpAndSettle();
      final dramaSize = tester.getSize(find.byKey(const Key('desktop-nav-pane')));
      expect(dramaSize, homeSize);
      expect(dramaSize.height, greaterThan(600));
      expect(find.byKey(const Key('desktop-sidebar-toggle')), findsOneWidget);

      desktopTab.value = 0;
      await tester.pumpWidget(const SizedBox.shrink());
      DesktopShellState.reset();
    } finally {
      desktopTab.value = 0;
      await tester.binding.setSurfaceSize(null);
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

Future<void> _isolatedStartup() async {
  await LibraryStore.instance.init();
  await ShelfStore.instance.init();
  await ShelfGroupStore.instance.init();
  await ShelfViewStore.instance.load();
}

Widget _withFakeHome(Widget child) => ProviderScope(
  overrides: [
    homeProvider.overrideWith(
      () => HomeNotifier(
        usesLocalTabs: true,
        homepageLoader:
            ({int tabType = 2, int offset = 0, String? sessionId}) async =>
                const HomepagePage(
                  items: [],
                  cells: [],
                  nextOffset: null,
                  sessionId: null,
                ),
        searchLoader: (query, {int page = 1}) async => const [],
      ),
    ),
  ],
  child: child,
);