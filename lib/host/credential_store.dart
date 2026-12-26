/// Credential storage. Source entry URLs may embed userInfo credentials:
/// they are never logged or displayed (see SourceEntry.displayUrl) and are
/// persisted only through platform secure storage:
///   Android/TV: Keystore-backed storage
///   iOS/macOS:  Keychain (macOS uses the legacy keychain, not the data
///               protection keychain, to avoid entitlement/distribution
///               pitfalls with unsigned/self-signed builds)
///   Windows:    DPAPI-backed storage
/// No plain-file fallback is provided on purpose.
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract class CredentialStore {
  Future<void> save(String key, String secret);
  Future<String?> read(String key);
  Future<void> delete(String key);
}

class SecureCredentialStore implements CredentialStore {
  SecureCredentialStore()
      : _storage = const FlutterSecureStorage(
          mOptions: MacOsOptions(usesDataProtectionKeychain: false),
          iOptions: IOSOptions(
              accessibility: KeychainAccessibility.first_unlock),
        );

  final FlutterSecureStorage _storage;

  @override
  Future<void> save(String key, String secret) =>
      _storage.write(key: key, value: secret);

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Test-only in-memory implementation.
class InMemoryCredentialStore implements CredentialStore {
  final _map = <String, String>{};
  @override
  Future<void> save(String key, String secret) async => _map[key] = secret;
  @override
  Future<String?> read(String key) async => _map[key];
  @override
  Future<void> delete(String key) async => _map.remove(key);
}
