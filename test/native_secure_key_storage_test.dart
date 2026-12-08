import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/macos_key_store.dart';
import 'package:fqapp/services/migrating_secure_key_storage.dart';
import 'package:fqapp/services/native_secure_key_storage.dart';
import 'package:fqapp/services/secure_key_provider.dart';
import 'package:fqapp/services/secure_key_storage.dart';

/// Which backend a platform gets. macOS has its own runner, so it gets
/// [MacOSKeyStore]; Fuchsia (no runner, no channel) keeps the legacy store
/// rather than failing every read.
void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    test('${platform.name} imports legacy keys into the native store', () {
      debugDefaultTargetPlatformOverride = platform;
      final storage = defaultSecureKeyStorage();
      expect(storage, isA<MigratingSecureKeyStorage>());
      expect(
        (storage as MigratingSecureKeyStorage).primary,
        isA<NativeSecureKeyStorage>(),
      );
    });
  }

  test('a platform without a backend keeps the legacy store', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.fuchsia;
    expect(defaultSecureKeyStorage(), isA<FlutterSecureKeyStorage>());
    debugDefaultTargetPlatformOverride = null;
  });

  test('macOS has a native backend and is not the legacy fallback', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final store = NativeSecureKeyStorage(macOS: InMemorySecureKeyStorage());
    expect(store.isSupported, isTrue);
    expect(defaultSecureKeyStorage(), isNot(isA<FlutterSecureKeyStorage>()));
    debugDefaultTargetPlatformOverride = null;
  });

  test('macOS key store keeps values through its fallback file', () async {
    // ad-hoc 构建拿不到 keychain-access-groups（-34018），MacOSKeyStore 必须
    // 把值落进容器文件，否则设备密钥每次启动都会重新生成。
    final directory = await Directory.systemTemp.createTemp('fqapp-macos-keys-');
    addTearDown(() => directory.delete(recursive: true));
    final store = MacOSKeyStore(
      keychain: _FailingKeyStore(),
      file: MacOSFileKeyStore(supportDirectory: () async => directory),
    );
    await store.write('device_pool', 'value-1');
    expect(await store.read('device_pool'), 'value-1');
    await store.delete('device_pool');
    expect(await store.read('device_pool'), isNull);
  });
}

/// Keychain stand-in for ad-hoc builds: every SecItem call fails with -34018.
class _FailingKeyStore implements SecureKeyStorage {
  @override
  Future<String?> read(String key) async => throw const _MissingEntitlement();

  @override
  Future<void> write(String key, String value) async =>
      throw const _MissingEntitlement();

  @override
  Future<void> delete(String key) async => throw const _MissingEntitlement();
}

class _MissingEntitlement implements Exception {
  const _MissingEntitlement();
}
