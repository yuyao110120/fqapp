import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persisted locale selection. Existing installations without a saved value
/// keep Simplified Chinese (`zhCN`) as the backward-compatible default.
enum AppLocalePreference {
  zhCN('zh_CN'),
  enUS('en_US'),
  system('system');

  const AppLocalePreference(this.storageValue);

  final String storageValue;

  static AppLocalePreference fromStorage(String? raw) {
    for (final value in values) {
      if (value.storageValue == raw) return value;
    }
    return AppLocalePreference.zhCN;
  }
}

class AppLocaleService {
  AppLocaleService._();

  static final AppLocaleService instance = AppLocaleService._();
  static const String _storageKey = 'app_locale_preference_v1';

  final ValueNotifier<AppLocalePreference> preference =
      ValueNotifier<AppLocalePreference>(AppLocalePreference.zhCN);

  bool _loaded = false;
  Future<void>? _loading;

  /// Synchronous startup initialization from an already-loaded [SharedPreferences].
  void loadFrom(SharedPreferences prefs) {
    preference.value = AppLocalePreference.fromStorage(
      prefs.getString(_storageKey),
    );
    _loaded = true;
  }

  Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      preference.value = AppLocalePreference.fromStorage(
        prefs.getString(_storageKey),
      );
      _loaded = true;
    } catch (_) {
      preference.value = AppLocalePreference.zhCN;
    } finally {
      _loading = null;
    }
  }

  Future<void> select(AppLocalePreference next) async {
    preference.value = next;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKey, next.storageValue);
    } catch (_) {
      // Keep in-memory selection active even if storage is unavailable.
    }
  }

  /// Returns an explicit [Locale] for `MaterialApp.locale`, or `null` when
  /// following the system locale (resolved via [resolveLocale]).
  Locale? get materialLocale => switch (preference.value) {
    AppLocalePreference.zhCN => const Locale('zh', 'CN'),
    AppLocalePreference.enUS => const Locale('en', 'US'),
    AppLocalePreference.system => null,
  };

  /// Deterministic locale resolution for [MaterialApp.localeResolutionCallback].
  /// Any unsupported locale safely falls back to Simplified Chinese.
  static Locale resolveLocale(
    Locale? deviceLocale,
    Iterable<Locale> supportedLocales,
  ) {
    if (deviceLocale != null) {
      if (deviceLocale.languageCode.toLowerCase() == 'en') {
        return const Locale('en', 'US');
      }
      if (deviceLocale.languageCode.toLowerCase() == 'zh') {
        return const Locale('zh', 'CN');
      }
    }
    return const Locale('zh', 'CN');
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    _loading = null;
    preference.value = AppLocalePreference.zhCN;
  }
}
