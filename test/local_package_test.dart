import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/host/local_package.dart';
import 'package:only_yingshi/host/md5.dart' as host_md5;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('local_pkg_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
  });
  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('zip local package installs, verifies md5, updates, deletes', () async {
    const js = 'module.exports = { start: () => {} }; // bundle v1';
    final archive = Archive()
      ..addFile(ArchiveFile.string('pkg/index.js', js))
      ..addFile(ArchiveFile.string('pkg/index.config.js', 'module.exports={};'))
      ..addFile(
        ArchiveFile.string(
          'pkg/index.js.md5',
          host_md5.md5Hex(utf8.encode(js)),
        ),
      );
    final zip = File('${tmp.path}/mypkg.zip')
      ..writeAsBytesSync(ZipEncoder().encode(archive));
    final install = await LocalPackageService.install(zip.path);
    expect(install.entryUrl, startsWith('file://'));
    final entry = File(Uri.parse(install.entryUrl).toFilePath());
    expect(await entry.readAsString(), js);
    expect(
      await File('${entry.parent.path}/index.config.js').exists(),
      isTrue,
    );

    // Update replaces payload in the same package directory.
    const js2 = 'module.exports = { start: () => {} }; // bundle v2';
    final zip2 = File('${tmp.path}/mypkg2.zip')
      ..writeAsBytesSync(
        ZipEncoder().encode(
          Archive()..addFile(ArchiveFile.string('index.js', js2)),
        ),
      );
    final updated = await LocalPackageService.install(
      zip2.path,
      replaceId: install.id,
    );
    expect(updated.entryUrl, install.entryUrl);
    expect(await entry.readAsString(), js2);

    await LocalPackageService.deleteByEntryUrl(install.entryUrl);
    expect(await entry.parent.exists(), isFalse);
  });

  test('md5 mismatch and missing index.js are rejected', () async {
    final bad = File('${tmp.path}/bad.zip')
      ..writeAsBytesSync(
        ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile.string('index.js', 'x'))
            ..addFile(
              ArchiveFile.string('index.js.md5', '0' * 32),
            ),
        ),
      );
    await expectLater(
      LocalPackageService.install(bad.path),
      throwsA(isA<FormatException>()),
    );
    final empty = File('${tmp.path}/empty.zip')
      ..writeAsBytesSync(
        ZipEncoder().encode(
          Archive()..addFile(ArchiveFile.string('readme.txt', 'hi')),
        ),
      );
    await expectLater(
      LocalPackageService.install(empty.path),
      throwsA(isA<FormatException>()),
    );
  });
}
