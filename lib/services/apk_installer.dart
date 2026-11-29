import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:retro_toolbox/services/save_sync/privileged_shell.dart';

/// How far an install got. Only [installed] is proof the package landed, so
/// only [installed] lets the caller throw the file away.
enum InstallOutcome {
  /// `pm install` said Success: the package is on the device.
  installed,

  /// No privileged shell, so Android's own installer was opened. The user
  /// decides there and we never learn the answer — the file stays.
  handedToSystem,

  /// Tried and refused: a bad APK, no space, a blocked install.
  failed,

  /// Not Android, or nothing here can install.
  unsupported,
}

/// Installs an APK the app downloaded.
///
/// With Shizuku (or root) this is `pm install`, which answers, so the caller
/// can delete the file knowing it is not needed. Without one, Android's own
/// installer is opened and the user confirms it by hand; that path reports no
/// outcome, so the file is kept.
class ApkInstaller {
  const ApkInstaller({
    Future<PrivilegedShell?> Function()? shell,
    MethodChannel channel = const MethodChannel('retrotoolbox/native'),
    bool? android,
  })  : _shell = shell ?? privilegedShell,
        _channel = channel,
        _android = android;

  final Future<PrivilegedShell?> Function() _shell;
  final MethodChannel _channel;

  /// Set in tests; the real thing asks the platform.
  final bool? _android;

  bool get _isAndroid => _android ?? Platform.isAndroid;

  /// The shell this device offers: Shizuku when it is granted, root when the
  /// device has it, otherwise none.
  static Future<PrivilegedShell?> privilegedShell() async {
    if (!Platform.isAndroid) return null;
    final shizuku = await ShizukuShell.status();
    if (shizuku.granted) return ShizukuShell(uid: shizuku.uid);
    return await ProcessShell.rootAvailable() ? ProcessShell(viaSu: true) : null;
  }

  Future<InstallOutcome> install(File apk) async {
    if (!_isAndroid) return InstallOutcome.unsupported;
    if (!apk.existsSync()) return InstallOutcome.failed;

    final shell = await _shell();
    if (shell != null) {
      // -r replaces an older build of the same package; -g grants the
      // manifest's permissions, which a game would otherwise ask for one by
      // one with no activity in front of the user.
      final result = await shell.run(['pm', 'install', '-r', '-g', apk.path]);
      // pm exits 0 on some ROMs even when it printed a failure, so the word
      // it prints decides.
      final said = '${result.out}\n${result.err}';
      if (result.ok && said.contains('Success')) return InstallOutcome.installed;
      debugPrint('pm install refused ${apk.path}: $result');
      if (result.ran) return InstallOutcome.failed;
    }

    try {
      final opened = await _channel.invokeMethod<bool>('installApkFile', {'path': apk.path}) ?? false;
      return opened ? InstallOutcome.handedToSystem : InstallOutcome.failed;
    } on MissingPluginException {
      return InstallOutcome.unsupported;
    } on PlatformException catch (e) {
      debugPrint('installApkFile failed for ${apk.path}: ${e.message}');
      return InstallOutcome.failed;
    }
  }
}
