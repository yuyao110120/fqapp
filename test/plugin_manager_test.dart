import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/pages/plugin_manager_page.dart';
import 'package:fqapp/services/plugin_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PluginManager.instance.resetForTest();
  });

  tearDown(() {
    PluginManager.instance.resetForTest();
  });

  PluginInspection fakeInspect(String zipPath) {
    final text = File(zipPath).readAsStringSync();
    if (text.contains('v2.0.0')) {
      return const PluginInspection(
        id: 'org.fqapp.novel_official',
        name: '官方全媒体书源',
        version: '2.0.0',
        author: 'fqapp',
        description: '新版覆盖升级包',
        apiVersion: '1.0',
        capabilities: ['home', 'search', 'detail', 'chapters', 'content'],
        httpHosts: [],
        signedRequestHosts: ['api5-normal-sinfonlineb.fqnovel.com'],
        storage: true,
        trustLevel: 'official',
        wasmSize: 2048,
        publisher: 'official:org.fqapp',
      );
    }
    if (zipPath.contains('short_drama_discover')) {
      return const PluginInspection(
        id: 'org.fqapp.short_drama_discover',
        name: '短剧题材发现',
        version: '1.1.0',
        author: 'fqapp',
        description: '内置官方短剧发现插件',
        apiVersion: '1.0',
        capabilities: ['discover', 'drama'],
        httpHosts: [],
        signedRequestHosts: ['api5-normal-sinfonlineb.fqnovel.com'],
        storage: true,
        trustLevel: 'official',
        wasmSize: 1024,
        publisher: 'official:org.fqapp',
      );
    }
    return const PluginInspection(
      id: 'org.fqapp.novel_official',
      name: '官方全媒体书源',
      version: '1.2.1',
      author: 'fqapp',
      description: '内置官方全媒体书源',
      apiVersion: '1.0',
      capabilities: ['home', 'search', 'detail', 'chapters', 'content'],
      httpHosts: [],
      signedRequestHosts: ['api5-normal-sinfonlineb.fqnovel.com'],
      storage: true,
      trustLevel: 'official',
      wasmSize: 1024,
      publisher: 'official:org.fqapp',
    );
  }

  test('PluginInspection parses signedRequestHosts and trustLevel', () {
    final info = PluginInspection.fromNative({
      'ok': true,
      'wasmSize': 102400,
      'trustLevel': 'unsigned_third_party',
      'manifest': {
        'id': 'org.fqapp.short_drama_discover',
        'name': '短剧题材发现',
        'version': '1.0.0',
        'author': 'fqapp',
        'description': 'desc',
        'apiVersion': '1.0',
        'capabilities': ['discover'],
        'permissions': {
          'httpHosts': ['api.example.com'],
          'signedRequestHosts': ['signed.example.com'],
          'storage': true,
        },
      },
    });
    expect(info.isOfficial, isFalse);
    expect(info.usesSignedRequests, isTrue);
    expect(info.signedRequestHosts, ['signed.example.com']);
    expect(info.capabilities, ['discover']);
  });

  test(
    'fresh install auto-installs built-in official plugins; supports disable, uninstall, restore defaults, and upgrade preserving data/settings',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fq_plugin_builtin_',
      );
      addTearDown(() => tempDir.delete(recursive: true));

      final mgr = PluginManager.instance;
      void wireMocks() {
        mgr.allowBuiltInInstallInTest = true;
        mgr.documentsDirOverride = () async => tempDir;
        mgr.assetBytesLoaderOverride = (assetPath) async =>
            Uint8List.fromList('bundled:$assetPath'.codeUnits);
        mgr.inspectZipOverride = fakeInspect;
      }

      // 1. Fresh install: both built-in official plugins auto-installed & enabled.
      wireMocks();
      await mgr.init();
      expect(mgr.plugins.map((e) => e.id).toSet(), {
        'org.fqapp.novel_official',
        'org.fqapp.short_drama_discover',
      });
      expect(mgr.hasMissingBuiltInPlugins, isFalse);
      expect(mgr.findById('org.fqapp.novel_official')?.isBuiltIn, isTrue);
      expect(mgr.findById('org.fqapp.novel_official')?.enabled, isTrue);

      // Simulate isolated private storage file for novel_official.
      final privateFile = File(
        p.join(
          tempDir.path,
          'plugin_isolated_storage',
          'ns_test',
          'private_store.json',
        ),
      );
      await privateFile.parent.create(recursive: true);
      await privateFile.writeAsString('{"kv":{"k":"keep_me"}}');

      // 2. Disable short_drama_discover and activate novel_official; verify
      //    import upgrade preserves enabled state, activeSourceId, and private data.
      await mgr.setEnabled('org.fqapp.short_drama_discover', false);
      await mgr.setActiveSource('org.fqapp.novel_official');

      final v2Zip = File(p.join(tempDir.path, 'novel_v2.zip'));
      await v2Zip.writeAsString('upgraded:v2.0.0');
      final upgraded = await mgr.installZip(v2Zip.path);
      expect(upgraded.version, '2.0.0');
      expect(upgraded.enabled, isTrue);
      expect(mgr.activeSourceId, 'org.fqapp.novel_official');
      expect(await privateFile.readAsString(), contains('keep_me'));

      // Also verify upgrading a disabled plugin preserves `enabled == false`.
      await mgr.setEnabled('org.fqapp.novel_official', false);
      final upgradedWhileDisabled = await mgr.installZip(v2Zip.path);
      expect(upgradedWhileDisabled.enabled, isFalse);
      await mgr.setEnabled('org.fqapp.novel_official', true);

      // 3. Uninstall built-in short_drama_discover -> stays uninstalled on restart.
      await mgr.uninstall('org.fqapp.short_drama_discover');
      expect(mgr.findById('org.fqapp.short_drama_discover'), isNull);
      expect(mgr.hasMissingBuiltInPlugins, isTrue);

      // Simulate app restart (SharedPreferences preserved, in-memory reset).
      mgr.resetForTest();
      wireMocks();
      await mgr.init();
      expect(mgr.findById('org.fqapp.short_drama_discover'), isNull);
      expect(mgr.findById('org.fqapp.novel_official')?.version, '2.0.0');

      // 4. Restore default plugins -> restores ONLY the uninstalled built-in plugin
      //    without overwriting the upgraded v2.0.0 novel_official!
      final restored = await mgr.restoreDefaultPlugins();
      expect(restored.map((e) => e.id), ['org.fqapp.short_drama_discover']);
      expect(mgr.findById('org.fqapp.short_drama_discover')?.enabled, isTrue);
      expect(mgr.findById('org.fqapp.novel_official')?.version, '2.0.0');
      expect(mgr.hasMissingBuiltInPlugins, isFalse);
    },
  );

  testWidgets(
    'PluginManagerPage removes plugin store and offers restore defaults + import ZIP',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(const MaterialApp(home: PluginManagerPage()));
      await tester.pumpAndSettle();

      expect(find.text('书源插件'), findsOneWidget);
      expect(find.text('导入 ZIP'), findsOneWidget);
      expect(find.text('恢复默认'), findsOneWidget);
      expect(find.text('插件商店'), findsNothing);
      expect(find.textContaining('恢复默认官方插件'), findsWidgets);
    },
  );
}
