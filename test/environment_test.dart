import 'dart:ffi' show Abi;

import 'package:test/test.dart';

import 'package:flutter_gpu_shaders/environment.dart';

void main() {
  test('findEngineArtifactsDir returns expected segments.', () {
    List<String> pathVariations = [
      '/path/to/flutter/bin/cache/dart-sdk/bin/dart',
      '/path/to/flutter/bin/cache/artifacts/engine/darwin-x64/flutter_tester',
      '/path/to/.puro/shared/caches/94cf8c8fad31206e440611e309757a5a9b3be712/dart-sdk/bin/dart',
    ];
    for (String path in pathVariations) {
      Uri result = findEngineArtifactsDir(dartPath: path);
      expect(result.pathSegments.sublist(result.pathSegments.length - 3), [
        'artifacts',
        'engine',
        '',
      ]);
    }
  });

  test('findImpellerC doesn\'t throw.', () async {
    Uri result = await findImpellerC();
    expect(result.pathSegments.last, 'impellerc');
  });

  test('host artifact directories follow the engine names', () {
    expect(hostArtifactsName(abi: Abi.macosArm64), 'darwin-arm64');
    expect(hostArtifactsName(abi: Abi.linuxX64), 'linux-x64');
    expect(hostArtifactsName(abi: Abi.windowsX64), 'windows-x64');
    expect(
      () => hostArtifactsName(abi: Abi.androidArm64),
      throwsUnsupportedError,
    );
  });

  test('a pinned compiler names its archive by revision and host', () {
    const pin = PinnedImpellerc(
      engineRevision: 'abc123',
      archiveSha256: {'linux-x64': 'feed'},
    );
    expect(
      pin.archiveUrl('linux-x64').toString(),
      'https://storage.googleapis.com/flutter_infra_release/flutter/abc123/'
      'linux-x64/artifacts.zip',
    );
  });

  test('nothing is downloaded unless a build opts in', () {
    expect(pinnedImpellerc, isNull);
  });
}
