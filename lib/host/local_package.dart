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
      ArchiveFile? index;
      ArchiveFile? config;
      ArchiveFile? manifest;
      for (final entry in archive.files) {
        if (!entry.isFile) continue;
        final path = entry.name.replaceAll('\\', '/');
        if (path.contains('..') || path.startsWith('/')) {
          throw const FormatException('压缩包包含不安全路径，已拒绝导入');
        }
        final base = path.split('/').last.toLowerCase();
        if (base == 'index.js' || base == 'index.mjs') {
          if (index == null || path.length < index.name.length) index = entry;
        } else if (base == 'index.config.js') {
          config = entry;
        } else if (base == 'index.js.md5' || base == 'index.mjs.md5') {
          manifest = entry;
        }
      }
      if (index == null) {
        throw const FormatException(
          '压缩包内未找到 index.js，这不是猫源本地包（整包应含 index.js，'
          '可选 index.config.js / index.js.md5）',
        );
      }
      indexJs = index.content as List<int>;
      configJs = config?.content as List<int>?;
      if (manifest != null) {
        declaredMd5 = utf8
            .decode(manifest.content as List<int>, allowMalformed: true)
            .trim()
            .toLowerCase();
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
    if (declaredMd5 != null &&
        RegExp(r'^[0-9a-f]{32}$').hasMatch(declaredMd5) &&
        declaredMd5 != md5) {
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
    if (await dir.exists()) await dir.delete(recursive: true);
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

  static Future<void> deleteByEntryUrl(String entryUrl) async {
    final uri = Uri.tryParse(entryUrl);
    if (uri == null || uri.scheme != 'file') return;
    final dir = File(uri.toFilePath()).parent;
    final root = await packagesRoot();
    if (!dir.path.startsWith(root.path)) return;
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  static String? idFromEntryUrl(String entryUrl) {
    final uri = Uri.tryParse(entryUrl);
    if (uri == null || uri.scheme != 'file') return null;
    final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (parts.length < 2) return null;
    return parts[parts.length - 2];
  }
}
