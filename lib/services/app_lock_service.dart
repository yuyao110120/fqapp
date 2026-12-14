import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/key_derivators/api.dart';
import 'package:pointycastle/key_derivators/pbkdf2.dart';
import 'package:pointycastle/macs/hmac.dart';

import 'native_secure_key_storage.dart';
import 'secure_key_storage.dart';

enum AppLockStatus { loading, disabled, enabled, unavailable }

enum AppLockOperationResult {
  success,
  invalidPasscode,
  confirmationMismatch,
  unavailable,
}

/// Stores only a salted verifier in the platform-protected credential store.
/// No app-lock state or passcode is written to ordinary preferences or logs.
class AppLockService extends ChangeNotifier {
  AppLockService({
    SecureKeyStorage? storage,
    this.storageTimeout = const Duration(seconds: 5),
    @visibleForTesting this.verifierForTesting,
  }) : _storage = storage ?? _defaultAppLockStorage(),
       _status =
           storage == null && Platform.environment.containsKey('FLUTTER_TEST')
           ? AppLockStatus.disabled
           : AppLockStatus.loading;

  static SecureKeyStorage _defaultAppLockStorage() {
    final native = NativeSecureKeyStorage();
    if (native.isSupported) return native;
    return const FlutterSecureKeyStorage();
  }

  static final AppLockService instance = AppLockService();

  static const _credentialKey = 'fqapp_app_lock_credential_v1';
  static const _formatVersion = 1;
  static const _iterations = 120000;
  static const _saltLength = 16;
  static const _verifierLength = 32;

  final SecureKeyStorage _storage;
  @visibleForTesting
  final Future<List<int>> Function(String passcode, List<int> salt)?
  verifierForTesting;
  final Duration storageTimeout;
  AppLockStatus _status;
  _AppLockCredential? _credential;
  Future<void>? _loadFuture;

  AppLockStatus get status => _status;
  bool get isEnabled => _status == AppLockStatus.enabled;

  /// Resolves startup state before the application content is mounted.
  /// Storage errors and malformed records remain unavailable (fail closed).
  Future<void> load({bool retry = false}) {
    final pending = _loadFuture;
    if (pending != null) return pending;
    if (!retry && _status != AppLockStatus.loading) {
      return Future<void>.value();
    }
    _status = AppLockStatus.loading;
    notifyListeners();
    final future = _readStoredCredential();
    _loadFuture = future;
    return future.whenComplete(() => _loadFuture = null);
  }

  Future<void> _readStoredCredential() async {
    try {
      final stored = await _storage
          .read(_credentialKey)
          .timeout(storageTimeout);
      if (stored == null) {
        _credential = null;
        _status = AppLockStatus.disabled;
      } else {
        _credential = _AppLockCredential.decode(stored);
        _status = AppLockStatus.enabled;
      }
    } on MissingPluginException {
      // No native secure-storage channel is attached in this host (e.g. Dart
      // widget test environment without a registered platform plugin).
      _credential = null;
      _status = AppLockStatus.disabled;
    } on PlatformException catch (error) {
      if (error.code == 'KEYCHAIN' && error.details == -34018) {
        // Unsigned iOS Simulator builds have no Keychain entitlement
        // (errSecMissingEntitlement) and cannot have enrolled an app lock.
        _credential = null;
        _status = AppLockStatus.disabled;
      } else {
        _credential = null;
        _status = AppLockStatus.unavailable;
      }
    } catch (_) {
      _credential = null;
      _status = AppLockStatus.unavailable;
    }
    notifyListeners();
  }

  /// Creates the lock only after the user has re-entered the same six digits.
  Future<AppLockOperationResult> enable({
    required String passcode,
    required String confirmation,
  }) async {
    if (!isValidPasscode(passcode)) {
      return AppLockOperationResult.invalidPasscode;
    }
    if (passcode != confirmation) {
      return AppLockOperationResult.confirmationMismatch;
    }
    if (_status != AppLockStatus.disabled) {
      return AppLockOperationResult.unavailable;
    }

    final salt = Uint8List.fromList(
      List<int>.generate(_saltLength, (_) => Random.secure().nextInt(256)),
    );
    final credential = _AppLockCredential(
      salt: salt,
      verifier: Uint8List.fromList(await _deriveVerifier(passcode, salt)),
    );
    final encoded = credential.encode();

    try {
      await _storage.write(_credentialKey, encoded).timeout(storageTimeout);
      final confirmed = await _storage
          .read(_credentialKey)
          .timeout(storageTimeout);
      if (confirmed != encoded) {
        await _refreshAfterWriteFailure(credential, encoded);
        return AppLockOperationResult.unavailable;
      }
      _credential = credential;
      _status = AppLockStatus.enabled;
      notifyListeners();
      return AppLockOperationResult.success;
    } catch (_) {
      await _refreshAfterWriteFailure(credential, encoded);
      return AppLockOperationResult.unavailable;
    }
  }

  Future<void> _refreshAfterWriteFailure(
    _AppLockCredential attempted,
    String encoded,
  ) async {
    try {
      final stored = await _storage
          .read(_credentialKey)
          .timeout(storageTimeout);
      if (stored == null) {
        _credential = null;
        _status = AppLockStatus.disabled;
      } else if (stored == encoded) {
        _credential = attempted;
        _status = AppLockStatus.enabled;
      } else {
        _credential = _AppLockCredential.decode(stored);
        _status = AppLockStatus.enabled;
      }
    } on MissingPluginException {
      // No native secure-storage channel is attached in this host (e.g. Dart
      // widget test environment without a registered platform plugin).
      _credential = null;
      _status = AppLockStatus.disabled;
    } on PlatformException catch (error) {
      if (error.code == 'KEYCHAIN' && error.details == -34018) {
        // Unsigned iOS Simulator builds have no Keychain entitlement
        // (errSecMissingEntitlement) and cannot have enrolled an app lock.
        _credential = null;
        _status = AppLockStatus.disabled;
      } else {
        _credential = null;
        _status = AppLockStatus.unavailable;
      }
    } catch (_) {
      _credential = null;
      _status = AppLockStatus.unavailable;
    }
    notifyListeners();
  }

  Future<bool> verify(String passcode) async {
    final credential = _credential;
    if (_status != AppLockStatus.enabled ||
        credential == null ||
        !isValidPasscode(passcode)) {
      return false;
    }
    final candidate = await _deriveVerifier(passcode, credential.salt);
    return _constantTimeEquals(candidate, credential.verifier);
  }

  /// Disabling always requires the current passcode and confirms that the
  /// secure-store entry was removed before changing in-memory state.
  Future<AppLockOperationResult> disable(String passcode) async {
    if (_status != AppLockStatus.enabled || _credential == null) {
      return AppLockOperationResult.unavailable;
    }
    if (!await verify(passcode)) return AppLockOperationResult.invalidPasscode;

    final previous = _credential!;
    try {
      await _storage.delete(_credentialKey).timeout(storageTimeout);
      final remaining = await _storage
          .read(_credentialKey)
          .timeout(storageTimeout);
      if (remaining != null) {
        await _refreshAfterWriteFailure(previous, previous.encode());
        return AppLockOperationResult.unavailable;
      }
      _credential = null;
      _status = AppLockStatus.disabled;
      notifyListeners();
      return AppLockOperationResult.success;
    } catch (_) {
      await _refreshAfterWriteFailure(previous, previous.encode());
      return AppLockOperationResult.unavailable;
    }
  }

  static bool isValidPasscode(String value) =>
      RegExp(r'^\d{6}$').hasMatch(value);

  Future<List<int>> _deriveVerifier(String passcode, Uint8List salt) =>
      verifierForTesting?.call(passcode, salt) ??
      compute(_derivePbkdf2Sha256, (
        passcode: passcode,
        salt: salt.toList(),
      ), debugLabel: 'app-lock-credential');

  static bool _constantTimeEquals(List<int> left, List<int> right) {
    if (left.length != right.length) return false;
    var difference = 0;
    for (var index = 0; index < left.length; index++) {
      difference |= left[index] ^ right[index];
    }
    return difference == 0;
  }
}

List<int> _derivePbkdf2Sha256(({String passcode, List<int> salt}) input) {
  final derivator = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
    ..init(
      Pbkdf2Parameters(
        Uint8List.fromList(input.salt),
        AppLockService._iterations,
        AppLockService._verifierLength,
      ),
    );
  return derivator.process(Uint8List.fromList(utf8.encode(input.passcode)));
}

class _AppLockCredential {
  const _AppLockCredential({required this.salt, required this.verifier});

  final Uint8List salt;
  final Uint8List verifier;

  String encode() => jsonEncode({
    'version': AppLockService._formatVersion,
    'salt': base64Encode(salt),
    'verifier': base64Encode(verifier),
  });

  factory _AppLockCredential.decode(String encoded) {
    final value = jsonDecode(encoded);
    if (value is! Map<String, dynamic> ||
        value['version'] != AppLockService._formatVersion ||
        value['salt'] is! String ||
        value['verifier'] is! String) {
      throw const FormatException('Invalid app-lock credential');
    }
    final salt = base64Decode(value['salt'] as String);
    final verifier = base64Decode(value['verifier'] as String);
    if (salt.length != AppLockService._saltLength ||
        verifier.length != AppLockService._verifierLength) {
      throw const FormatException('Invalid app-lock credential length');
    }
    return _AppLockCredential(
      salt: Uint8List.fromList(salt),
      verifier: Uint8List.fromList(verifier),
    );
  }
}
