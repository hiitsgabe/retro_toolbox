import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:retro_toolbox/services/apk_installer.dart';
import 'package:retro_toolbox/services/save_sync/privileged_shell.dart';

class _Shell implements PrivilegedShell {
  _Shell(this.result);
  final ShellResult result;
  List<String>? argv;

  @override
  Privilege get privilege => Privilege.shell;

  @override
  Future<ShellResult> run(List<String> a) async {
    argv = a;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('retrotoolbox/native');
  late Directory tmp;
  late File apk;
  final asked = <String?>[];
  Object? reply;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('apk_installer');
    apk = File('${tmp.path}/game.apk')..writeAsStringSync('not really an apk');
    asked.clear();
    reply = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      asked.add(call.method);
      if (reply is PlatformException) throw reply as PlatformException;
      return reply;
    });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    tmp.deleteSync(recursive: true);
  });

  ApkInstaller installer(PrivilegedShell? shell, {bool android = true}) =>
      ApkInstaller(shell: () async => shell, android: android);

  test('pm install saying Success is the only answer that counts as installed', () async {
    final shell = _Shell(const ShellResult(0, 'Success', ''));
    expect(await installer(shell).install(apk), InstallOutcome.installed);
    expect(shell.argv, ['pm', 'install', '-r', '-g', apk.path]);
    expect(asked, isEmpty, reason: 'the system installer is not needed');
  });

  test('an exit 0 that printed a failure is not an install', () async {
    // Some ROMs exit 0 and print the refusal, which is why the word decides.
    final shell = _Shell(const ShellResult(0, 'Failure [INSTALL_FAILED_INVALID_APK]', ''));
    expect(await installer(shell).install(apk), InstallOutcome.failed);
  });

  test('a refusal from pm is a failure, not a fallback to the system installer', () async {
    final shell = _Shell(const ShellResult(1, '', 'Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]'));
    expect(await installer(shell).install(apk), InstallOutcome.failed);
    expect(asked, isEmpty);
  });

  test('a shell that never answered falls back to the system installer', () async {
    final shell = _Shell(const ShellResult(ShellResult.unreachable, '', 'no reply'));
    expect(await installer(shell).install(apk), InstallOutcome.handedToSystem);
    expect(asked, ['installApkFile']);
  });

  test('with no privileged shell, Android installs it and we never learn the outcome', () async {
    expect(await installer(null).install(apk), InstallOutcome.handedToSystem);
    expect(asked, ['installApkFile']);
  });

  test('the system installer refusing to open is a failure', () async {
    reply = false; // permission to install from this source not granted yet
    expect(await installer(null).install(apk), InstallOutcome.failed);
  });

  test('a platform error is a failure, not a crash', () async {
    reply = PlatformException(code: 'INSTALL', message: 'broken');
    expect(await installer(null).install(apk), InstallOutcome.failed);
  });

  test('a file that is not there cannot be installed', () async {
    apk.deleteSync();
    expect(await installer(_Shell(const ShellResult(0, 'Success', ''))).install(apk), InstallOutcome.failed);
  });

  test('off Android there is nothing to install', () async {
    expect(await installer(null, android: false).install(apk), InstallOutcome.unsupported);
    expect(asked, isEmpty);
  });
}
