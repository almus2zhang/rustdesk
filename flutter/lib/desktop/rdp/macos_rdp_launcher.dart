import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Pure launch parameters for macOS official Windows App (decoupled from FFI/bridge
/// so unit & widget smoke tests run standalone on any platform including macOS CI runners).
class MacOsRdpLaunchParams {
  final String host;
  final int port;
  final String username;
  final String domain;
  final bool useDnsTxt;
  final bool ignoreCert;
  final bool nlaEnabled;
  final bool enableMic;
  final bool fullscreen;
  final int desktopWidth;
  final int desktopHeight;

  const MacOsRdpLaunchParams({
    required this.host,
    this.port = 3389,
    this.username = '',
    this.domain = '',
    this.useDnsTxt = false,
    this.ignoreCert = true,
    this.nlaEnabled = true,
    this.enableMic = false,
    this.fullscreen = true,
    this.desktopWidth = 1920,
    this.desktopHeight = 1080,
  });
}

/// Result of scanning macOS for Microsoft Windows App (formerly Microsoft Remote Desktop).
class MacOsAppDetectionResult {
  final String? appPath;
  final String? appName;
  final List<String> checkedPaths;
  final String source; // 'path', 'mdfind:<bundleId>', or 'none'

  const MacOsAppDetectionResult({
    required this.appPath,
    required this.appName,
    required this.checkedPaths,
    required this.source,
  });

  bool get found => appPath != null && appPath!.isNotEmpty;
}

class _ActiveMacOsRdpSession {
  final String key;
  final int connectPort;
  final Future<void> Function()? onCleanup;
  final String rdpFilePath;
  Timer? rdpDeleteTimer;

  _ActiveMacOsRdpSession({
    required this.key,
    required this.connectPort,
    required this.onCleanup,
    required this.rdpFilePath,
  });

  Future<void> dispose() async {
    rdpDeleteTimer?.cancel();
    rdpDeleteTimer = null;
    try {
      final f = File(rdpFilePath);
      if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (_) {}
    if (onCleanup != null) {
      try {
        await onCleanup!();
      } catch (_) {}
    }
  }
}

/// Launches Microsoft's official macOS "Windows App" (formerly "Microsoft Remote Desktop")
/// by generating a temporary `.rdp` file pointing to the local loopback tunnel
/// (`127.0.0.1:<localPort>`) or direct target, then invoking macOS `open`.
class MacOsRdpLauncher {
  static const String windowsAppStoreUrl =
      'macappstore://apps.apple.com/app/id1295203466';
  static const String windowsAppWebStoreUrl =
      'https://apps.apple.com/app/windows-app/id1295203466';
  static const List<String> bundleIds = [
    'com.microsoft.rdc.macos',
    'com.microsoft.rdc.osx.beta',
  ];

  static final Map<String, _ActiveMacOsRdpSession> _activeSessions = {};

  /// Log file path for macOS blind-debugging:
  /// `~/Library/Logs/RustDesk/rdp_macos.log` (falls back to system temp).
  static String resolveLogFilePath({String? homeDir}) {
    final home = homeDir ?? Platform.environment['HOME'] ?? '';
    if (home.isNotEmpty) {
      return '$home/Library/Logs/RustDesk/rdp_macos.log';
    }
    return '${Directory.systemTemp.path}${Platform.pathSeparator}rustdesk_rdp_macos.log';
  }

  static void logLine(String message, {String? logFilePathOverride}) {
    final line = '[RDP_MACOS] ${DateTime.now().toIso8601String()} $message';
    debugPrint(line);
    try {
      final path = logFilePathOverride ?? resolveLogFilePath();
      final f = File(path);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
    } catch (_) {
      // Never fail RDP launch due to log file I/O.
    }
  }

  /// Standard install paths checked for official Microsoft Windows App / Remote Desktop.
  static List<String> candidateAppPaths({String? homeDir}) {
    final home = (homeDir ?? Platform.environment['HOME'] ?? '').trim();
    final paths = <String>[
      '/Applications/Windows App.app',
      '/Applications/Microsoft Remote Desktop.app',
      '/Applications/Windows App Beta.app',
    ];
    if (home.isNotEmpty) {
      paths.addAll([
        '$home/Applications/Windows App.app',
        '$home/Applications/Microsoft Remote Desktop.app',
        '$home/Applications/Windows App Beta.app',
      ]);
    }
    return paths;
  }

  /// Detects installed Microsoft Windows App (or legacy Microsoft Remote Desktop).
  static Future<MacOsAppDetectionResult> detectWindowsApp({
    Future<bool> Function(String path)? dirExists,
    Future<String?> Function(String bundleId)? mdfindLookup,
    String? homeDir,
  }) async {
    final checkDir = dirExists ?? (p) => Directory(p).exists();
    final checked = candidateAppPaths(homeDir: homeDir);
    for (final p in checked) {
      try {
        if (await checkDir(p)) {
          final name = p.split('/').last.replaceAll('.app', '');
          return MacOsAppDetectionResult(
            appPath: p,
            appName: name,
            checkedPaths: checked,
            source: 'path',
          );
        }
      } catch (_) {}
    }

    final lookup = mdfindLookup ?? _defaultMdfindLookup;
    for (final bid in bundleIds) {
      try {
        final found = await lookup(bid);
        if (found != null && found.trim().isNotEmpty) {
          final clean = found.trim();
          final name = clean.split('/').last.replaceAll('.app', '');
          return MacOsAppDetectionResult(
            appPath: clean,
            appName: name,
            checkedPaths: checked,
            source: 'mdfind:$bid',
          );
        }
      } catch (_) {}
    }

    return MacOsAppDetectionResult(
      appPath: null,
      appName: null,
      checkedPaths: checked,
      source: 'none',
    );
  }

  static Future<String?> _defaultMdfindLookup(String bundleId) async {
    if (!Platform.isMacOS) return null;
    try {
      final res = await Process.run(
        'mdfind',
        ["kMDItemCFBundleIdentifier == '$bundleId'"],
        runInShell: false,
      ).timeout(const Duration(seconds: 3));
      if (res.exitCode == 0) {
        for (final line in res.stdout.toString().split('\n')) {
          final t = line.trim();
          if (t.endsWith('.app') && await Directory(t).exists()) {
            return t;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Generates `.rdp` file content matching Windows `WindowsRdpLauncher` logic.
  /// Never writes plaintext passwords (macOS Windows App prompts/uses Keychain).
  static String buildRdpFileContent(
    MacOsRdpLaunchParams params, {
    required String connectHost,
    required int connectPort,
  }) {
    final fullUser = params.domain.trim().isNotEmpty
        ? '${params.domain.trim()}\\${params.username.trim()}'
        : params.username.trim();

    final lines = <String>[
      'full address:s:$connectHost:$connectPort',
      'prompt for credentials:i:1',
      'administrative session:i:0',
      'authentication level:i:${params.ignoreCert ? 0 : 2}',
      'enablecredsspsupport:i:${params.nlaEnabled ? 1 : 0}',
      'negotiate security layer:i:1',
      'redirectclipboard:i:1',
      'audiomode:i:0',
      'audiocapturemode:i:${params.enableMic ? 1 : 0}',
      'smart sizing:i:1',
      'dynamic resolution:i:1',
      'compression:i:1',
    ];

    if (fullUser.isNotEmpty) {
      lines.add('username:s:$fullUser');
    }

    if (params.fullscreen) {
      lines.add('screen mode id:i:2'); // Fullscreen
    } else {
      lines.add('screen mode id:i:1'); // Windowed
      lines.add('desktopwidth:i:${params.desktopWidth}');
      lines.add('desktopheight:i:${params.desktopHeight}');
    }

    return '${lines.join('\r\n')}\r\n';
  }

  /// Builds argument list for macOS `/usr/bin/open`.
  static List<String> buildOpenArgs({
    required String rdpFilePath,
    String? appPath,
  }) {
    if (appPath != null && appPath.trim().isNotEmpty) {
      return ['-a', appPath.trim(), rdpFilePath];
    }
    return [rdpFilePath];
  }

  /// Writes `.rdp` file to temp directory and returns the created File.
  static Future<File> writeRdpFile(
    MacOsRdpLaunchParams params, {
    required String connectHost,
    required int connectPort,
    Directory? tempDir,
  }) async {
    final dir = tempDir ?? Directory.systemTemp;
    final fileName =
        'rustdesk_rdp_${DateTime.now().millisecondsSinceEpoch}_$connectPort.rdp';
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    final content = buildRdpFileContent(
      params,
      connectHost: connectHost,
      connectPort: connectPort,
    );
    file.writeAsStringSync(content, encoding: utf8, flush: true);
    return file;
  }

  /// Closes all active macOS RDP loopback tunnels (e.g. on app exit or tests).
  static Future<void> closeAllActiveSessions() async {
    final list = _activeSessions.values.toList();
    _activeSessions.clear();
    for (final s in list) {
      await s.dispose();
    }
  }

  static Future<void> launch(
    BuildContext context,
    MacOsRdpLaunchParams params, {
    String? tunnelKey,
    Future<void> Function()? onCleanup,
    Future<(String, int)?> Function(String domain)? resolveTxtHostPort,
    Future<MacOsAppDetectionResult> Function()? appDetector,
    Future<ProcessResult> Function(String exe, List<String> args)? processRunner,
  }) async {
    String targetHost = params.host.trim();
    int targetPort = params.port;
    final sessionKey = tunnelKey ?? '$targetHost:$targetPort';

    logLine(
        'launch_start key=$sessionKey target=$targetHost:$targetPort useDnsTxt=${params.useDnsTxt} user=${params.username} domain=${params.domain}');

    if (targetHost.isEmpty) {
      logLine('launch_abort reason=empty_host');
      if (onCleanup != null) {
        try {
          await onCleanup();
        } catch (_) {}
      }
      if (context.mounted) {
        _showMsg(context, 'RDP 地址为空', isError: true);
      }
      return;
    }

    // 1. Detect Microsoft Windows App BEFORE keeping tunnel open.
    final detection = await (appDetector ?? () => detectWindowsApp())();
    logLine(
        'app_detect found=${detection.found} appPath=${detection.appPath} appName=${detection.appName} source=${detection.source} checked=${detection.checkedPaths}');

    if (!detection.found) {
      if (onCleanup != null) {
        try {
          await onCleanup();
        } catch (_) {}
      }
      if (context.mounted) {
        await _showInstallWindowsAppDialog(context, processRunner: processRunner);
      }
      return;
    }

    // 2. Resolve DNS TXT if direct TXT pure-RDP profile.
    if (params.useDnsTxt && resolveTxtHostPort != null) {
      if (context.mounted) {
        _showMsg(context, '正在解析 DNS TXT: $targetHost ...');
      }
      final resolved = await resolveTxtHostPort(targetHost);
      logLine('dns_txt_resolve host=$targetHost resolved=$resolved');
      if (resolved == null) {
        if (onCleanup != null) {
          try {
            await onCleanup();
          } catch (_) {}
        }
        if (context.mounted) {
          _showMsg(context, 'DNS TXT 解析失败: $targetHost', isError: true);
        }
        return;
      }
      targetHost = resolved.$1;
      targetPort = resolved.$2;
    }

    File? rdpFile;
    try {
      // Close any previous macOS tunnel for this same target key before storing new one.
      final prev = _activeSessions.remove(sessionKey);
      if (prev != null) {
        logLine(
            'replace_prev_session key=$sessionKey prevPort=${prev.connectPort}');
        await prev.dispose();
      }

      logLine(
          'tunnel_ready key=$sessionKey connect=$targetHost:$targetPort isLocalLoopback=${targetHost == '127.0.0.1' || targetHost.toLowerCase() == 'localhost'}');

      // 3. Write temporary .rdp file.
      rdpFile = await writeRdpFile(
        params,
        connectHost: targetHost,
        connectPort: targetPort,
      );
      final rdpContent = rdpFile.readAsStringSync();
      logLine(
          'rdp_file_written path=${rdpFile.path} bytes=${rdpContent.length}\n$rdpContent');

      // 4. Launch official Windows App via macOS `open`.
      final run = processRunner ??
          (exe, args) => Process.run(exe, args, runInShell: false);
      final primaryArgs = buildOpenArgs(
        rdpFilePath: rdpFile.path,
        appPath: detection.appPath,
      );
      logLine('launch_cmd exe=open args=$primaryArgs');
      ProcessResult res = await run('open', primaryArgs);
      logLine(
          'launch_result exitCode=${res.exitCode} stdout=${res.stdout.toString().trim()} stderr=${res.stderr.toString().trim()}');

      if (res.exitCode != 0) {
        final fallbackArgs = buildOpenArgs(rdpFilePath: rdpFile.path);
        logLine('launch_fallback_cmd exe=open args=$fallbackArgs');
        res = await run('open', fallbackArgs);
        logLine(
            'launch_fallback_result exitCode=${res.exitCode} stdout=${res.stdout.toString().trim()} stderr=${res.stderr.toString().trim()}');
      }

      if (res.exitCode != 0) {
        final errText = res.stderr.toString().trim().isNotEmpty
            ? res.stderr.toString().trim()
            : 'exitCode=${res.exitCode}';
        try {
          if (rdpFile.existsSync()) rdpFile.deleteSync();
        } catch (_) {}
        if (onCleanup != null) {
          try {
            await onCleanup();
          } catch (_) {}
        }
        if (context.mounted) {
          _showMsg(
            context,
            '启动 ${detection.appName ?? 'Windows App'} 失败: $errText',
            isError: true,
          );
        }
        return;
      }

      // 5. Keep tunnel alive after `open` returns (macOS `open` exits immediately!).
      // Delay deleting the temp `.rdp` file by 60s so Windows App finishes reading it.
      final session = _ActiveMacOsRdpSession(
        key: sessionKey,
        connectPort: targetPort,
        onCleanup: onCleanup,
        rdpFilePath: rdpFile.path,
      );
      final capturedPath = rdpFile.path;
      session.rdpDeleteTimer = Timer(const Duration(seconds: 60), () async {
        try {
          final f = File(capturedPath);
          if (await f.exists()) {
            await f.delete();
            logLine('rdp_file_cleaned path=$capturedPath');
          }
        } catch (_) {}
      });
      _activeSessions[sessionKey] = session;

      if (context.mounted) {
        final appLabel = detection.appName ?? 'Windows App';
        _showMsg(
          context,
          '已启动 $appLabel ($targetHost:$targetPort)',
        );
      }
    } catch (e, st) {
      logLine('launch_exception err=$e stack=$st');
      try {
        if (rdpFile != null && rdpFile.existsSync()) {
          rdpFile.deleteSync();
        }
      } catch (_) {}
      if (onCleanup != null) {
        try {
          await onCleanup();
        } catch (_) {}
      }
      if (context.mounted) {
        _showMsg(context, '启动 macOS RDP 失败: $e', isError: true);
      }
    }
  }

  static Future<void> _showInstallWindowsAppDialog(
    BuildContext context, {
    Future<ProcessResult> Function(String exe, List<String> args)? processRunner,
  }) async {
    final run = processRunner ??
        (exe, args) => Process.run(exe, args, runInShell: false);
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.info_outline, color: Colors.blue),
              SizedBox(width: 8),
              Text('未检测到 Windows App'),
            ],
          ),
          content: const Text(
            'macOS 端 RDP 需要使用微软官方客户端「Windows App」（原 Microsoft Remote Desktop）。\n\n'
            '请先从 Mac App Store 免费安装「Windows App」后，再点击 RDP 连接。',
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(
                    const ClipboardData(text: windowsAppWebStoreUrl));
                if (ctx.mounted) Navigator.of(ctx).pop();
                if (context.mounted) {
                  _showMsg(context, '已复制 Windows App 下载链接');
                }
              },
              child: const Text('复制链接'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.of(ctx).pop();
                logLine('open_app_store url=$windowsAppStoreUrl');
                try {
                  final res = await run('open', [windowsAppStoreUrl]);
                  logLine('open_app_store_result exitCode=${res.exitCode}');
                  if (res.exitCode != 0) {
                    await run('open', [windowsAppWebStoreUrl]);
                  }
                } catch (e) {
                  logLine('open_app_store_err err=$e');
                }
              },
              child: const Text('前往 App Store 安装'),
            ),
          ],
        ),
      );
    } catch (_) {
      if (context.mounted) {
        _showMsg(
          context,
          '未检测到微软官方 Windows App（原 Microsoft Remote Desktop），请先从 Mac App Store 安装',
          isError: true,
        );
      }
    }
  }

  static void _showMsg(
    BuildContext context,
    String msg, {
    bool isError = false,
  }) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: isError ? Colors.red.shade700 : null,
          duration: Duration(seconds: isError ? 5 : 3),
        ),
      );
    }
  }
}
