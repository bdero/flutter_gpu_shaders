import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_gpu_shaders/base.dart';

// The SDK cache keeps macOS host artifacts under darwin-x64 on every Mac
// (including arm64 hosts), but Linux arm64 hosts get their own directory.
const _macosHostArtifacts = 'darwin-x64';
const _linuxHostArtifacts = 'linux-x64';
const _linuxArm64HostArtifacts = 'linux-arm64';
const _windowsHostArtifacts = 'windows-x64';
const _windowsArm64HostArtifacts = 'windows-arm64';

const _impellercLocations = [
  '$_macosHostArtifacts/impellerc',
  '$_linuxHostArtifacts/impellerc',
  '$_linuxArm64HostArtifacts/impellerc',
  '$_windowsHostArtifacts/impellerc.exe',
  '$_windowsArm64HostArtifacts/impellerc.exe',
];

/// Locate the engine artifacts cache directory in the Flutter SDK.
Uri findEngineArtifactsDir({String? dartPath}) {
  // Could be:
  //   `/path/to/flutter/bin/cache/dart-sdk/bin/dart`
  //   `/path/to/flutter/bin/cache/artifacts/engine/darwin-x64/flutter_tester`
  //   `/path/to/.puro/shared/caches/94cf8c8fad31206e440611e309757a5a9b3be712/dart-sdk/bin/dart`
  final Uri dartExec = Uri.file(dartPath ?? Platform.resolvedExecutable);
  logger.info('Dart executable: `${dartExec.toFilePath()}`');

  Uri? cacheDir;
  // Search backwards through the segment list until finding `bin` and `cache` in sequence.
  for (var i = dartExec.pathSegments.length - 1; i >= 0; i--) {
    if (dartExec.pathSegments[i] == 'dart-sdk' ||
        dartExec.pathSegments[i] == 'artifacts') {
      // Note: The final empty string denotes that this is a directory path.
      cacheDir = dartExec.replace(
        pathSegments: dartExec.pathSegments.sublist(0, i) + [''],
      );
      break;
    }
  }
  if (cacheDir == null) {
    throw Exception(
      'Unable to find Flutter SDK cache directory! Dart executable: `${dartExec.toFilePath()}`',
    );
  }
  // We should now have a path of `/path/to/flutter/bin/cache/`.

  final engineArtifactsDir = cacheDir.resolve(
    './artifacts/engine/',
  ); // Note: The final slash is important.
  logger.info(
    'Flutter SDK cache directory: `${engineArtifactsDir.toFilePath()}`',
  );

  return engineArtifactsDir;
}

/// Locate the ImpellerC offline shader compiler in the engine artifacts cach
/// directory.
Future<Uri> findImpellerC() async {
  /////////////////////////////////////////////////////////////////////////////
  /// 1. If the `IMPELLERC` define is set at compile time, use it.
  ///

  const impellercDefine = String.fromEnvironment('IMPELLERC', defaultValue: '');
  if (impellercDefine != '') {
    logger.info('IMPELLERC compile-time define: `$impellercDefine`');
    if (!await File(impellercDefine).exists()) {
      throw Exception(
        'IMPELLERC compile-time define is set, but it doesn\'t point to a valid file!',
      );
    }
    return Uri.file(impellercDefine);
  }

  /////////////////////////////////////////////////////////////////////////////
  /// 2. If the `IMPELLERC` environment variable is set on the running
  ///    process, use it. flutter_tools populates this for build hook
  ///    subprocesses, including the `--local-engine` override case where
  ///    the locally built `impellerc` should be preferred over the SDK
  ///    cache. See https://github.com/flutter/flutter/pull/186300.
  ///

  final impellercEnvVar = Platform.environment['IMPELLERC'];
  if (impellercEnvVar != null && impellercEnvVar.isNotEmpty) {
    logger.info('IMPELLERC environment variable: `$impellercEnvVar`');
    if (!await File(impellercEnvVar).exists()) {
      throw Exception(
        'IMPELLERC environment variable is set, but it doesn\'t point to a valid file!',
      );
    }
    return Uri.file(impellercEnvVar);
  }

  /////////////////////////////////////////////////////////////////////////////
  /// 3. Search for the `impellerc` binary within the host-specific artifacts.
  ///

  Object? sdkFailure;
  try {
    Uri engineArtifactsDir = findEngineArtifactsDir();

    // No need to get fancy. Just search all the possible directories rather
    // than picking the correct one for the specific host type.
    List<Uri> tried = [];
    logger.info('Searching for impellerc in artifacts directories...');
    for (final variant in _impellercLocations) {
      logger.info('  Checking `$variant`...');
      final impellercPath = engineArtifactsDir.resolve(variant);
      if (await File(impellercPath.toFilePath()).exists()) {
        return impellercPath;
      }
      tried.add(impellercPath);
    }
    sdkFailure = Exception(
      'Unable to find impellerc! Tried the following locations: $tried',
    );
  } on Exception catch (error) {
    sdkFailure = error;
  }

  /////////////////////////////////////////////////////////////////////////////
  /// 4. With no Flutter SDK to take it from, download the pinned build, but
  ///    only when the build asked for that by setting [pinnedImpellerc].
  ///

  final pin = pinnedImpellerc;
  if (pin == null) {
    throw Exception(
      '$sdkFailure\nA build with no Flutter SDK can download a pinned '
      'impellerc instead. That is off by default; the package whose hook '
      'compiles the shaders documents the `hooks: user_defines:` key that '
      'turns it on.',
    );
  }
  return fetchPinnedImpellerC(pin);
}

/// A build of `impellerc` to download when no Flutter SDK provides one.
///
/// A shader bundle loaded by Flutter GPU has to come from the running
/// engine's own `impellerc`, which a Flutter build always has. This is for
/// builds with no Flutter at all, whose runtime reads the bundle itself, so
/// any one known-good compiler serves.
final class PinnedImpellerc {
  const PinnedImpellerc({
    required this.engineRevision,
    required this.archiveSha256,
    this.baseUrl =
        'https://storage.googleapis.com/flutter_infra_release/flutter',
  });

  /// The engine revision whose host artifacts hold the compiler.
  final String engineRevision;

  /// The sha256 of that revision's `artifacts.zip`, by host directory
  /// (`darwin-arm64`, `darwin-x64`, `linux-x64`, `linux-arm64`,
  /// `windows-x64`, `windows-arm64`). A host with no entry cannot fetch.
  final Map<String, String> archiveSha256;

  /// Where engine artifacts are served from.
  final String baseUrl;

  /// The archive for [host].
  Uri archiveUrl(String host) =>
      Uri.parse('$baseUrl/$engineRevision/$host/artifacts.zip');
}

/// The build [findImpellerC] downloads as its last resort. Null, the
/// default, never touches the network.
PinnedImpellerc? pinnedImpellerc;

/// The host artifact directory for this machine, as the engine names them.
String hostArtifactsName({Abi? abi}) => switch (abi ?? Abi.current()) {
  Abi.macosArm64 => 'darwin-arm64',
  Abi.macosX64 => 'darwin-x64',
  Abi.linuxX64 => 'linux-x64',
  Abi.linuxArm64 => 'linux-arm64',
  Abi.windowsX64 => 'windows-x64',
  Abi.windowsArm64 => 'windows-arm64',
  final other => throw UnsupportedError(
    'No impellerc is published for this host ($other).',
  ),
};

/// Where downloaded compilers are kept, per user.
Directory impellercCacheDirectory() {
  final environment = Platform.environment;
  final base = Platform.isWindows
      ? (environment['LOCALAPPDATA'] ?? environment['APPDATA'])
      : (environment['XDG_CACHE_HOME'] ??
            (environment['HOME'] == null
                ? null
                : '${environment['HOME']}/.cache'));
  if (base == null) {
    throw Exception(
      'Cannot place the impellerc cache: no home directory is set.',
    );
  }
  return Directory('$base/flutter_gpu_shaders/impellerc');
}

/// Downloads [pin]'s `impellerc` and its `shader_lib` for this host, checks
/// the archive against its pinned hash, and returns the compiler. A build
/// that already ran reuses its copy.
// TODO(pinned-impellerc): run this on Linux and Windows. It has run against
// the real archive on macOS arm64, and the other hosts' archives were only
// listed to confirm the same layout.
Future<Uri> fetchPinnedImpellerC(PinnedImpellerc pin) async {
  final host = hostArtifactsName();
  final expected = pin.archiveSha256[host];
  if (expected == null) {
    throw Exception(
      'No pinned impellerc hash for $host at engine ${pin.engineRevision}.',
    );
  }
  final directory = Directory(
    '${impellercCacheDirectory().path}/${pin.engineRevision}/$host',
  );
  final executable = File(
    '${directory.path}/impellerc${Platform.isWindows ? '.exe' : ''}',
  );
  final complete = File('${directory.path}/.complete');
  if (complete.existsSync() && executable.existsSync()) {
    return executable.uri;
  }

  final url = pin.archiveUrl(host);
  logger.info('Downloading impellerc from $url');
  stderr.writeln('flutter_gpu_shaders: downloading impellerc from $url');
  final client = HttpClient();
  final List<int> bytes;
  try {
    final request = await client.getUrl(url);
    final response = await request.close();
    if (response.statusCode != 200) {
      throw Exception('Fetching $url failed with HTTP ${response.statusCode}.');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    bytes = builder.takeBytes();
  } finally {
    client.close();
  }
  final actual = sha256.convert(bytes).toString();
  if (actual != expected) {
    throw Exception(
      'The impellerc archive at $url does not match its pinned hash '
      '(expected $expected, got $actual). Nothing was installed.',
    );
  }

  // Unpacked beside the final place and renamed in, so an interrupted build
  // never leaves half a compiler behind.
  final staging = Directory('${directory.path}.partial');
  if (staging.existsSync()) staging.deleteSync(recursive: true);
  staging.createSync(recursive: true);
  var foundCompiler = false;
  for (final entry in ZipDecoder().decodeBytes(bytes)) {
    if (!entry.isFile) continue;
    final name = entry.name;
    final isCompiler = name == 'impellerc' || name == 'impellerc.exe';
    if (!isCompiler && !name.startsWith('shader_lib/')) continue;
    if (name.contains('..')) continue;
    final out = File('${staging.path}/$name');
    out.parent.createSync(recursive: true);
    out.writeAsBytesSync(entry.content as List<int>);
    foundCompiler = foundCompiler || isCompiler;
  }
  if (!foundCompiler) {
    staging.deleteSync(recursive: true);
    throw Exception('The archive at $url holds no impellerc.');
  }
  if (!Platform.isWindows) {
    Process.runSync('chmod', ['+x', '${staging.path}/impellerc']);
  }
  File('${staging.path}/.complete').writeAsStringSync('$actual\n');
  if (directory.existsSync()) directory.deleteSync(recursive: true);
  directory.parent.createSync(recursive: true);
  staging.renameSync(directory.path);
  return executable.uri;
}
