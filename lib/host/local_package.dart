/// Local cat-source package support （本地包）.
///
/// Cat-source local packages in the wild are one of:
///  * a `.zip` containing `index.js` (+ optional `index.config.js`,
///    optional `index.js.md5` manifest), possibly nested in one folder;
///  * a bare bundle `index.js` / `*.mjs`;
///  * a subscription `.json` config.
/// Import copies the payload into the app support directory (the
/// picked file may live in a transient cache), verifies the declared
/// MD5 when a manifest is present, rejects HTML/empty payloads and
/// zip-slip entries, then registers the package as a `file://`
/// subscription so the existing bundle host boots it exactly like an
/// online bundle. Re-importing over the same package id is the update
/// path; deleting removes the installed files and the record.
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';

import 'md5.dart' as host_md5;

class LocalPackageInstall {
  const LocalPackageInstall({
    required this.id,
    required this.name,
    required this.entryUrl,
    required this.md5,
    required this.sizeBytes,
  });

  final String id;
  final String name;

  /// `file://.../index.js` (bundle) or `file://.../config.json`.
  final String entryUrl;
  final String md5;
  final int sizeBytes;
}

class LocalPackageService {
  static const int maxPackageBytes = 200 * 1024 * 1024;

  static Future<Directory> packagesRoot() async {
    final support = await getApplicationSupportDirectory();
    final root = Directory(
      '${support.path}${Platform.pathSeparator}only_yingshi'
      '${Platform.pathSeparator}local_packages',
    );
    await root.create(recursive: true);
    return root;
  }

  static String packageIdFor(String name, String md5) {
    final stem = name
        .replaceAll(
          RegExp(r'\.(zip|js|mjs|json|md5)$', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'[^A-Za-z0-9_\-]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final base = stem.isEmpty ? 'package' : stem;
    return '${base}_${md5.substring(0, 8)}';
  }

  /// Installs [pickedPath] (zip/js/mjs/json). [replaceId] forces the
  /// update path: the new payload overwrites that package directory.
  static Future<LocalPackageInstall> install(
    String pickedPath, {
    String? replaceId,
  }) async {
    final file = File(pickedPath);
    if (!await file.exists()) {
      throw const FormatException('所选文件不存在或已被移动');
    }
    final size = await file.length();
    if (size <= 0) throw const FormatException('所选文件为空');
    if (size > maxPackageBytes) {
      throw const FormatException('本地包超过 200MB 上限，已拒绝导入');
    }
    final name = pickedPath.split(Platform.pathSeparator).last;
    final lower = name.toLowerCase();

    List<int> indexJs;
    List<int>? configJs;
    String? declaredMd5;
    var entryName = 'index.js';

    if (lower.endsWith('.zip')) {
      final archive = ZipDecoder().decodeBytes(await file.readAsBytes());
      // dist__2.zip shape (measured): index.js + index.config.js +
      // both .md5 manifests at root, plus __MACOSX/._* AppleDouble
      // metadata that must never be mistaken for payload files.
      final entries = <String, ArchiveFile>{};
      ArchiveFile? index;
      var indexDir = '';
      for (final entry in archive.files) {
        if (!entry.isFile) continue;
        final path = entry.name.replaceAll('\\', '/');
        if (path.contains('..') || path.startsWith('/')) {
          throw const FormatException('压缩包包含不安全路径，已拒绝导入');
        }
        final segments = path.split('/');
        final base = segments.last.toLowerCase();
        if (segments.contains('__MACOSX') || base.startsWith('._')) continue;
        entries[path.toLowerCase()] = entry;
        if (base == 'index.js' || base == 'index.mjs') {
          // Shallowest index wins; ties go to the larger payload.
          final dir = segments.sublist(0, segments.length - 1).join('/');
          if (index == null ||
              dir.split('/').length < indexDir.split('/').length ||
              (dir == indexDir && entry.size > index.size)) {
            index = entry;
            indexDir = dir;
          }
        }
      }
      if (index == null) {
        throw const FormatException(
          '压缩包内未找到 index.js，这不是猫源本地包（整包应含 index.js，'
          '可选 index.config.js / index.js.md5）',
        );
      }
      // Config/manifest only from the SAME directory as the chosen
      // index.js — a stray config elsewhere in the zip must not
      // initialise this bundle's db with another package's settings.
      String sibling(String name) =>
          (indexDir.isEmpty ? name : '$indexDir/$name').toLowerCase();
      final config = entries[sibling('index.config.js')];
      final manifest =
          entries[sibling('index.js.md5')] ??
          entries[sibling('index.mjs.md5')];
      final configManifest = entries[sibling('index.config.js.md5')];
      indexJs = index.content as List<int>;
      configJs = config?.content as List<int>?;
      String? parseManifest(ArchiveFile? f) {
        if (f == null) return null;
        final text = utf8.decode(
          f.content as List<int>,
          allowMalformed: true,
        );
        // Accept bare hash and md5sum format (`hash  index.js`).
        return RegExp(r'[0-9a-fA-F]{32}').firstMatch(text)?.group(0)?.toLowerCase();
      }

      declaredMd5 = parseManifest(manifest);
      final declaredConfigMd5 = parseManifest(configManifest);
      if (configJs != null &&
          declaredConfigMd5 != null &&
          declaredConfigMd5 != host_md5.md5Hex(configJs)) {
        throw const FormatException('本地包 index.config.js MD5 校验失败，已拒绝安装');
      }
    } else if (lower.endsWith('.js') || lower.endsWith('.mjs')) {
      indexJs = await file.readAsBytes();
    } else if (lower.endsWith('.json')) {
      indexJs = await file.readAsBytes();
      entryName = 'config.json';
    } else if (lower.endsWith('.md5')) {
      throw const FormatException(
        '.md5 只是校验清单不是本体，请选择同目录的 index.js 或包含它的 zip 本地包',
      );
    } else {
      throw const FormatException('不支持的文件类型，请选择 zip / index.js / json 本地包');
    }

    if (indexJs.isEmpty) throw const FormatException('本地包本体为空');
    final head = utf8
        .decode(indexJs.take(256).toList(), allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    if (head.startsWith('<!doctype html') || head.startsWith('<html')) {
      throw const FormatException('本地包内容是网页不是猫源代码，已拒绝导入');
    }
    final md5 = host_md5.md5Hex(indexJs);
    if (declaredMd5 != null && declaredMd5 != md5) {
      throw FormatException('本地包 MD5 校验失败，已拒绝安装（声明 $declaredMd5，实际 $md5）');
    }

    final id = replaceId ?? packageIdFor(name, md5);
    final root = await packagesRoot();
    final dir = Directory('${root.path}${Platform.pathSeparator}$id');
    // Atomic-ish update: write to staging, then swap.
    final staging = Directory('${dir.path}.staging');
    if (await staging.exists()) await staging.delete(recursive: true);
    await staging.create(recursive: true);
    await File('${staging.path}${Platform.pathSeparator}$entryName')
        .writeAsBytes(indexJs, flush: true);
    if (configJs != null && configJs.isNotEmpty) {
      await File('${staging.path}${Platform.pathSeparator}index.config.js')
          .writeAsBytes(configJs, flush: true);
    }
    await File('${staging.path}${Platform.pathSeparator}package.json')
        .writeAsString(
          jsonEncode({
            'id': id,
            'name': name,
            'md5': md5,
            'sizeBytes': indexJs.length,
            'entry': entryName,
            'installedAt': DateTime.now().toIso8601String(),
          }),
        );
    // Keep the previous install as .prev until the caller confirms
    // the new package actually boots (commit) — a failed update
    // must restore the working package, not leave a broken one.
    final prev = Directory('${dir.path}.prev');
    if (await prev.exists()) await prev.delete(recursive: true);
    if (await dir.exists()) await dir.rename(prev.path);
    await staging.rename(dir.path);

    return LocalPackageInstall(
      id: id,
      name: name,
      entryUrl: Uri.file('${dir.path}${Platform.pathSeparator}$entryName')
          .toString(),
      md5: md5,
      sizeBytes: indexJs.length,
    );
  }

  /// New package booted and imported: drop the previous install.
  static Future<void> commitInstall(String id) async {
    final root = await packagesRoot();
    final prev = Directory(
      '${root.path}${Platform.pathSeparator}$id.prev',
    );
    if (await prev.exists()) await prev.delete(recursive: true);
  }

  /// Import/boot failed: restore the previous install when updating,
  /// or remove the half-imported package so no orphan remains.
  static Future<void> rollbackInstall(String id) async {
    final root = await packagesRoot();
    final dir = Directory('${root.path}${Platform.pathSeparator}$id');
    final prev = Directory('${dir.path}.prev');
    if (await prev.exists()) {
      if (await dir.exists()) await dir.delete(recursive: true);
      await prev.rename(dir.path);
    } else if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  static Future<void> deleteByEntryUrl(String entryUrl) async {
    final uri = Uri.tryParse(entryUrl);
    if (uri == null || uri.scheme != 'file') return;
    final dir = File(uri.toFilePath()).parent;
    final root = await packagesRoot();
    if (!dir.path.startsWith(root.path)) return;
    if (await dir.exists()) await dir.delete(recursive: true);
    for (final suffix in const ['.prev', '.staging']) {
      final extra = Directory('${dir.path}$suffix');
      if (await extra.exists()) await extra.delete(recursive: true);
    }
  }

  static String? idFromEntryUrl(String entryUrl) {
    final uri = Uri.tryParse(entryUrl);
    if (uri == null || uri.scheme != 'file') return null;
    final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (parts.length < 2) return null;
    return parts[parts.length - 2];
  }
}
