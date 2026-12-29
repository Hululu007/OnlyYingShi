/// Credential storage. Source entry URLs may embed userInfo credentials:
/// they are never logged or displayed (see SourceEntry.displayUrl).
///
/// Platform backends:
///   Android/TV: Keystore-backed secure storage
///   iOS:        Keychain (first-unlock accessibility)
///   Windows:    DPAPI-backed secure storage
///   macOS:      local AES-256-GCM encrypted file in the app-support
///               container — NO Keychain at all (v1.4.3, user decision).
///               The unsigned/ad-hoc Mac build made macOS pop a
///               Keychain authorization prompt on credential access;
///               a local encrypted file never prompts. Trade-off,
///               stated plainly: the random vault key lives in a
///               sibling 0600 file inside the sandbox container, so
///               this protects against plaintext leakage / casual
///               reading and accidental sharing, not against an
///               attacker who already has the user's local files.
///               Old Keychain entries are deliberately NOT read back
///               (reading them is exactly what prompts), so Mac users
///               may need to sign in to a netdisk once more.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

abstract class CredentialStore {
  Future<void> save(String key, String secret);
  Future<String?> read(String key);
  Future<void> delete(String key);
}

/// Default store: macOS -> local encrypted file (no Keychain prompt),
/// every other platform -> platform secure storage as before.
class SecureCredentialStore implements CredentialStore {
  SecureCredentialStore({Directory? macVaultDirectory, bool? forceLocalFile})
    : _local = (forceLocalFile ?? (!kIsWeb && Platform.isMacOS))
          ? LocalEncryptedFileCredentialStore(directory: macVaultDirectory)
          : null,
      _storage = const FlutterSecureStorage(
        iOptions: IOSOptions(
          accessibility: KeychainAccessibility.first_unlock,
        ),
      );

  final LocalEncryptedFileCredentialStore? _local;
  final FlutterSecureStorage _storage;

  @override
  Future<void> save(String key, String secret) =>
      _local?.save(key, secret) ?? _storage.write(key: key, value: secret);

  @override
  Future<String?> read(String key) =>
      _local?.read(key) ?? _storage.read(key: key);

  @override
  Future<void> delete(String key) =>
      _local?.delete(key) ?? _storage.delete(key: key);
}

/// AES-256-GCM encrypted JSON vault file + random key file, both
/// 0600 inside the app-support container (macOS backend).
class LocalEncryptedFileCredentialStore implements CredentialStore {
  LocalEncryptedFileCredentialStore({Directory? directory})
    : _directoryOverride = directory;

  final Directory? _directoryOverride;

  /// Serializes read-modify-write cycles so concurrent saves of
  /// different keys cannot clobber each other.
  Future<void> _queue = Future<void>.value();

  Future<Directory> _dir() async {
    final base = _directoryOverride ?? await getApplicationSupportDirectory();
    final dir = Directory(
      '${base.path}${Platform.pathSeparator}only_yingshi',
    );
    await dir.create(recursive: true);
    return dir;
  }

  Future<File> _vaultFile() async =>
      File('${(await _dir()).path}${Platform.pathSeparator}credentials.vault.json');

  Future<File> _keyFile() async =>
      File('${(await _dir()).path}${Platform.pathSeparator}credentials.key');

  Future<SecretKey> _key() async {
    final file = await _keyFile();
    if (await file.exists()) {
      final bytes = base64Decode((await file.readAsString()).trim());
      if (bytes.length == 32) return SecretKey(bytes);
    }
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    await file.writeAsString(base64Encode(bytes), flush: true);
    await _chmod600(file);
    return SecretKey(bytes);
  }

  Future<void> _chmod600(File file) async {
    if (kIsWeb || Platform.isWindows) return;
    try {
      await Process.run('chmod', ['600', file.path]);
    } catch (_) {
      // Permissions are defense-in-depth; sandbox container already
      // scopes access to this app/user.
    }
  }

  Future<Map<String, String>> _readAll() async {
    final file = await _vaultFile();
    if (!await file.exists()) return {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return {};
      final nonce = base64Decode(decoded['nonce'] as String);
      final box = SecretBox(
        base64Decode(decoded['ciphertext'] as String),
        nonce: nonce,
        mac: Mac(base64Decode(decoded['mac'] as String)),
      );
      final clear = await AesGcm.with256bits().decrypt(
        box,
        secretKey: await _key(),
      );
      final map = jsonDecode(utf8.decode(clear));
      if (map is! Map) return {};
      return map.map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {
      // Corrupt/tampered vault: behave as empty rather than crash
      // startup; the next save rewrites a fresh vault.
      return {};
    }
  }

  Future<void> _writeAll(Map<String, String> map) async {
    final file = await _vaultFile();
    if (map.isEmpty) {
      if (await file.exists()) await file.delete();
      return;
    }
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode(map)),
      secretKey: await _key(),
    );
    final payload = jsonEncode({
      'v': 1,
      'alg': 'aes-256-gcm',
      'nonce': base64Encode(box.nonce),
      'ciphertext': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    });
    // Atomic replace so a crash mid-write cannot truncate the vault.
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(payload, flush: true);
    await _chmod600(tmp);
    await tmp.rename(file.path);
    await _chmod600(file);
  }

  Future<T> _serialized<T>(Future<T> Function() op) {
    final run = _queue.then((_) => op());
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  @override
  Future<void> save(String key, String secret) => _serialized(() async {
    final map = await _readAll();
    map[key] = secret;
    await _writeAll(map);
  });

  @override
  Future<String?> read(String key) =>
      _serialized(() async => (await _readAll())[key]);

  @override
  Future<void> delete(String key) => _serialized(() async {
    final map = await _readAll();
    if (map.remove(key) != null) await _writeAll(map);
  });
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
