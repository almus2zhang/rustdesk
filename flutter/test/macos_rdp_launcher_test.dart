import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/rdp/macos_rdp_launcher.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() async {
    await MacOsRdpLauncher.closeAllActiveSessions();
  });

  group('MacOsRdpLauncher.buildRdpFileContent', () {
    test('generates standard .rdp with loopback address, domain\\user, and no plaintext password', () {
      const params = MacOsRdpLaunchParams(
        host: '192.168.10.80',
        port: 3389,
        username: 'ken',
        domain: 'PVE11',
        ignoreCert: true,
        nlaEnabled: true,
        enableMic: true,
        fullscreen: true,
      );

      final content = MacOsRdpLauncher.buildRdpFileContent(
        params,
        connectHost: '127.0.0.1',
        connectPort: 54321,
      );

      expect(content, contains('full address:s:127.0.0.1:54321\r\n'));
      expect(content, contains('username:s:PVE11\\ken\r\n'));
      expect(content, contains('prompt for credentials:i:1\r\n'));
      expect(content, contains('authentication level:i:0\r\n'));
      expect(content, contains('enablecredsspsupport:i:1\r\n'));
      expect(content, contains('audiocapturemode:i:1\r\n'));
      expect(content, contains('screen mode id:i:2\r\n'));
    });

    test('generates windowed resolution when fullscreen is false', () {
      const params = MacOsRdpLaunchParams(
        host: '10.0.0.2',
        port: 3389,
        username: 'alice',
        domain: '',
        ignoreCert: false,
        nlaEnabled: false,
        enableMic: false,
        fullscreen: false,
        desktopWidth: 1920,
        desktopHeight: 1080,
      );

      final content = MacOsRdpLauncher.buildRdpFileContent(
        params,
        connectHost: '127.0.0.1',
        connectPort: 41234,
      );

      expect(content, contains('full address:s:127.0.0.1:41234\r\n'));
      expect(content, contains('username:s:alice\r\n'));
      expect(content, contains('authentication level:i:2\r\n'));
      expect(content, contains('enablecredsspsupport:i:0\r\n'));
      expect(content, contains('audiocapturemode:i:0\r\n'));
      expect(content, contains('screen mode id:i:1\r\n'));
      expect(content, contains('desktopwidth:i:1920\r\n'));
      expect(content, contains('desktopheight:i:1080\r\n'));
    });
  });

  group('MacOsRdpLauncher.detectWindowsApp & buildOpenArgs', () {
    test('prefers /Applications/Windows App.app when present', () async {
      final res = await MacOsRdpLauncher.detectWindowsApp(
        homeDir: '/Users/tester',
        dirExists: (p) async => p == '/Applications/Windows App.app',
        mdfindLookup: (_) async => null,
      );
      expect(res.found, isTrue);
      expect(res.appPath, '/Applications/Windows App.app');
      expect(res.appName, 'Windows App');
      expect(res.source, 'path');
    });

    test('falls back to legacy Microsoft Remote Desktop.app', () async {
      final res = await MacOsRdpLauncher.detectWindowsApp(
        homeDir: '/Users/tester',
        dirExists: (p) async =>
            p == '/Applications/Microsoft Remote Desktop.app',
        mdfindLookup: (_) async => null,
      );
      expect(res.found, isTrue);
      expect(res.appPath, '/Applications/Microsoft Remote Desktop.app');
      expect(res.appName, 'Microsoft Remote Desktop');
    });

    test('falls back to mdfind bundle ID lookup', () async {
      final res = await MacOsRdpLauncher.detectWindowsApp(
        homeDir: '/Users/tester',
        dirExists: (_) async => false,
        mdfindLookup: (bid) async => bid == 'com.microsoft.rdc.macos'
            ? '/Volumes/Apps/Windows App.app'
            : null,
      );
      expect(res.found, isTrue);
      expect(res.appPath, '/Volumes/Apps/Windows App.app');
      expect(res.source, 'mdfind:com.microsoft.rdc.macos');
    });

    test('returns found=false when no app is installed', () async {
      final res = await MacOsRdpLauncher.detectWindowsApp(
        homeDir: '/Users/tester',
        dirExists: (_) async => false,
        mdfindLookup: (_) async => null,
      );
      expect(res.found, isFalse);
      expect(res.appPath, isNull);
      expect(res.source, 'none');
      expect(res.checkedPaths, contains('/Applications/Windows App.app'));
      expect(res.checkedPaths,
          contains('/Users/tester/Applications/Windows App.app'));
    });

    test('constructs open args with -a and fallback without -a', () {
      expect(
        MacOsRdpLauncher.buildOpenArgs(
          rdpFilePath: '/tmp/rustdesk_rdp_1.rdp',
          appPath: '/Applications/Windows App.app',
        ),
        ['-a', '/Applications/Windows App.app', '/tmp/rustdesk_rdp_1.rdp'],
      );
      expect(
        MacOsRdpLauncher.buildOpenArgs(rdpFilePath: '/tmp/rustdesk_rdp_1.rdp'),
        ['/tmp/rustdesk_rdp_1.rdp'],
      );
    });
  });

  group('MacOsRdpLauncher.launch widget smoke tests', () {
    const sampleParams = MacOsRdpLaunchParams(
      host: '127.0.0.1',
      port: 55123,
      username: 'ken',
    );

    testWidgets(
        'shows install guidance dialog and cleans up tunnel when Windows App is missing',
        (tester) async {
      bool cleanedUp = false;
      final calls = <(String, List<String>)>[];

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () {
                MacOsRdpLauncher.launch(
                  ctx,
                  sampleParams,
                  tunnelKey: 'peer-missing',
                  onCleanup: () async {
                    cleanedUp = true;
                  },
                  appDetector: () async => const MacOsAppDetectionResult(
                    appPath: null,
                    appName: null,
                    checkedPaths: ['/Applications/Windows App.app'],
                    source: 'none',
                  ),
                  processRunner: (exe, args) async {
                    calls.add((exe, args));
                    return ProcessResult(0, 0, '', '');
                  },
                );
              },
              child: const Text('Launch'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('Launch'));
      await tester.pumpAndSettle();

      expect(cleanedUp, isTrue);
      expect(calls, isEmpty);
      expect(find.text('未检测到 Windows App'), findsOneWidget);
      expect(find.text('前往 App Store 安装'), findsOneWidget);
    });

    testWidgets(
        'writes .rdp file, runs open -a, and keeps tunnel alive until session disposal',
        (tester) async {
      bool cleanedUp = false;
      final calls = <(String, List<String>)>[];
      String? capturedRdpPath;
      String? capturedRdpContent;

      Future<void>? launchFuture;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () {
                launchFuture = MacOsRdpLauncher.launch(
                  ctx,
                  sampleParams,
                  tunnelKey: 'peer-ok',
                  onCleanup: () async {
                    cleanedUp = true;
                  },
                  appDetector: () async => const MacOsAppDetectionResult(
                    appPath: '/Applications/Windows App.app',
                    appName: 'Windows App',
                    checkedPaths: ['/Applications/Windows App.app'],
                    source: 'path',
                  ),
                  processRunner: (exe, args) async {
                    calls.add((exe, args));
                    capturedRdpPath = args.last;
                    capturedRdpContent = File(args.last).readAsStringSync();
                    return ProcessResult(0, 0, '', '');
                  },
                );
              },
              child: const Text('Launch'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('Launch'));
      await tester.pumpAndSettle();

      expect(calls.length, 1);
      expect(calls.first.$1, 'open');
      expect(calls.first.$2.take(2).toList(),
          ['-a', '/Applications/Windows App.app']);
      expect(capturedRdpPath, endsWith('_55123.rdp'));
      expect(capturedRdpContent, contains('full address:s:127.0.0.1:55123'));
      expect(capturedRdpContent, contains('username:s:ken'));
      // Tunnel MUST remain alive after `open` returns!
      expect(cleanedUp, isFalse);

      await MacOsRdpLauncher.closeAllActiveSessions();
      expect(cleanedUp, isTrue);
      expect(File(capturedRdpPath!).existsSync(), isFalse);
    });

    testWidgets(
        'falls back to open <.rdp> when open -a fails, and cleans up if both fail',
        (tester) async {
      bool cleanedUp = false;
      final calls = <(String, List<String>)>[];

      Future<void>? launchFuture;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () {
                launchFuture = MacOsRdpLauncher.launch(
                  ctx,
                  sampleParams,
                  tunnelKey: 'peer-fail',
                  onCleanup: () async {
                    cleanedUp = true;
                  },
                  appDetector: () async => const MacOsAppDetectionResult(
                    appPath: '/Applications/Windows App.app',
                    appName: 'Windows App',
                    checkedPaths: ['/Applications/Windows App.app'],
                    source: 'path',
                  ),
                  processRunner: (exe, args) async {
                    calls.add((exe, args));
                    return ProcessResult(
                        0, 1, '', 'LSOpenURLsWithRole() failed');
                  },
                );
              },
              child: const Text('Launch'),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('Launch'));
      await tester.pumpAndSettle();

      expect(calls.length, 2);
      expect(calls[0].$2.first, '-a');
      expect(calls[1].$2.length, 1);
      expect(cleanedUp, isTrue);
      expect(find.textContaining('启动 Windows App 失败'), findsOneWidget);
    });
  });
}
