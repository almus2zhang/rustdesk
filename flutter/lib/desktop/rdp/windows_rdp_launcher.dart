import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/rdp/rdp_manager.dart';

/// Launches native Windows `mstsc.exe` with optional DNS TXT (STUN) resolution
/// and AVI-disguised HTTP tunnel (`/t/rdp-<id>/live.avi` -> local loopback proxy).
class WindowsRdpLauncher {
  static Future<void> launch(
    BuildContext context,
    RdpProfile profile, {
    Future<void> Function()? onExit,
  }) async {
    String targetHost = profile.host.trim();
    int targetPort = profile.port;

    if (targetHost.isEmpty) {
      _showMsg(context, 'RDP 地址为空');
      return;
    }

    if (profile.useDnsTxt) {
      _showMsg(context, '正在解析 DNS TXT: $targetHost ...');
      final resolved = await resolveTxtHostPort(targetHost);
      if (resolved == null) {
        if (context.mounted) {
          _showMsg(context, 'DNS TXT 解析失败: $targetHost', isError: true);
        }
        return;
      }
      targetHost = resolved.$1;
      targetPort = resolved.$2;
    }

    _WindowsAviRdpProxy? aviProxy;
    String connectHost = targetHost;
    int connectPort = targetPort;

    try {
      if (profile.useAviTunnel) {
        aviProxy = _WindowsAviRdpProxy(
          remoteHost: targetHost,
          remotePort: targetPort,
          remoteRdpPort: profile.rdpInnerPort,
        );
        connectPort = await aviProxy.start();
        connectHost = '127.0.0.1';
      }

      final fullUser = profile.domain.trim().isNotEmpty
          ? '${profile.domain.trim()}\\${profile.username.trim()}'
          : profile.username.trim();

      bool storedCred = false;
      if (fullUser.isNotEmpty && profile.password.isNotEmpty) {
        final res = await Process.run(
          'cmdkey',
          [
            '/generic:TERMSRV/$connectHost',
            '/user:$fullUser',
            '/pass:${profile.password}',
          ],
          runInShell: false,
        );
        storedCred = res.exitCode == 0;
      }

      final rdpFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}rustdesk_rdp_${DateTime.now().millisecondsSinceEpoch}.rdp',
      );
      final buf = StringBuffer()
        ..writeln('full address:s:$connectHost:$connectPort')
        ..writeln('prompt for credentials:i:${storedCred ? 0 : 1}')
        ..writeln('administrative session:i:0')
        ..writeln('authentication level:i:${profile.ignoreCert ? 0 : 2}')
        ..writeln('enablecredsspsupport:i:${profile.nlaEnabled ? 1 : 0}')
        ..writeln('negotiate security layer:i:1')
        ..writeln('redirectclipboard:i:1')
        ..writeln('audiomode:i:0')
        ..writeln('audiocapturemode:i:${profile.enableMic ? 1 : 0}')
        ..writeln('smart sizing:i:1')
        ..writeln('dynamic resolution:i:1')
        ..writeln('compression:i:1');

      if (fullUser.isNotEmpty) {
        buf.writeln('username:s:$fullUser');
      }

      if (profile.resolutionMode == 'auto') {
        buf.writeln('screen mode id:i:2'); // Fullscreen
      } else {
        final (w, h) = profile.resolveTargetSize(1920, 1080);
        buf.writeln('screen mode id:i:1'); // Windowed
        buf.writeln('desktopwidth:i:$w');
        buf.writeln('desktopheight:i:$h');
      }

      await rdpFile.writeAsString(buf.toString(), encoding: utf8);

      final proc = await Process.start('mstsc.exe', [rdpFile.path]);
      if (connectHost == '127.0.0.1' ||
          connectHost.toLowerCase() == 'localhost') {
        // mstsc writes MRU0 shortly after launch; clean it proactively so it
        // won't linger even if the user opens another mstsc before closing this one.
        Future.delayed(const Duration(seconds: 3), () async {
          await _cleanupMstscLoopbackHistory();
        });
      }
      // Clean up temporary file, credential, and AVI proxy when mstsc exits.
      proc.exitCode.then((_) async {
        await aviProxy?.stop();
        try {
          if (await rdpFile.exists()) await rdpFile.delete();
        } catch (_) {}
        if (storedCred) {
          try {
            await Process.run(
              'cmdkey',
              ['/delete:TERMSRV/$connectHost'],
              runInShell: false,
            );
          } catch (_) {}
        }
        if (connectHost == '127.0.0.1' ||
            connectHost.toLowerCase() == 'localhost') {
          await _cleanupMstscLoopbackHistory();
        }
        if (onExit != null) {
          try {
            await onExit();
          } catch (_) {}
        }
      });
    } catch (e) {
      await aviProxy?.stop();
      if (connectHost == '127.0.0.1' ||
          connectHost.toLowerCase() == 'localhost') {
        await _cleanupMstscLoopbackHistory();
      }
      if (onExit != null) {
        try {
          await onExit();
        } catch (_) {}
      }
      if (context.mounted) {
        _showMsg(context, '启动 RDP 失败: $e', isError: true);
      }
    }
  }

  /// Removes temporary `127.0.0.1:*` / `localhost:*` loopback tunnel entries
  /// from Windows `mstsc.exe` MRU dropdown and Servers cache while preserving
  /// all other user-saved RDP history entries (and keeping MRU0..N contiguous).
  static Future<void> _cleanupMstscLoopbackHistory() async {
    if (!Platform.isWindows) return;
    const defaultKey = r'HKCU\Software\Microsoft\Terminal Server Client\Default';
    const serversKey = r'HKCU\Software\Microsoft\Terminal Server Client\Servers';
    final loopbackRe =
        RegExp(r'^(127\.0\.0\.1|localhost)(:\d+)?$', caseSensitive: false);

    try {
      final q = await Process.run('reg', ['query', defaultKey], runInShell: false);
      if (q.exitCode == 0) {
        final mruRe = RegExp(r'^\s*(MRU(\d+))\s+REG_SZ\s+(.*)$');
        final entries = <(int, String, String)>[];
        for (final line in q.stdout.toString().split(RegExp(r'\r?\n'))) {
          final m = mruRe.firstMatch(line);
          if (m != null) {
            final idx = int.tryParse(m.group(2)!) ?? 0;
            final name = m.group(1)!;
            final val = m.group(3)!.trim();
            entries.add((idx, name, val));
          }
        }
        entries.sort((a, b) => a.$1.compareTo(b.$1));
        final kept = <String>[];
        bool changed = false;
        for (final e in entries) {
          if (loopbackRe.hasMatch(e.$3)) {
            changed = true;
          } else {
            kept.add(e.$3);
          }
        }
        if (changed) {
          for (final e in entries) {
            await Process.run(
              'reg',
              ['delete', defaultKey, '/v', e.$2, '/f'],
              runInShell: false,
            );
          }
          for (int i = 0; i < kept.length; i++) {
            await Process.run(
              'reg',
              ['add', defaultKey, '/v', 'MRU$i', '/t', 'REG_SZ', '/d', kept[i], '/f'],
              runInShell: false,
            );
          }
        }
      }
    } catch (_) {}

    try {
      final sq = await Process.run('reg', ['query', serversKey], runInShell: false);
      if (sq.exitCode == 0) {
        for (final line in sq.stdout.toString().split(RegExp(r'\r?\n'))) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          final idx = trimmed.lastIndexOf(r'\');
          if (idx <= 0 || idx + 1 >= trimmed.length) continue;
          final serverName = trimmed.substring(idx + 1).trim();
          if (loopbackRe.hasMatch(serverName)) {
            await Process.run(
              'reg',
              ['delete', '$serversKey\\$serverName', '/f'],
              runInShell: false,
            );
          }
        }
      }
    } catch (_) {}
  }

  static void _showMsg(BuildContext context, String msg,
      {bool isError = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: isError ? Colors.red.shade700 : null,
          duration: Duration(seconds: isError ? 4 : 2),
        ),
      );
    }
  }

  /// Resolve a DNS TXT record containing `ip:port` or `[ipv6]:port` via DoH.
  static Future<(String, int)?> resolveTxtHostPort(String domain) async {
    final cleanDomain = domain.trim().replaceFirst(RegExp(r'^txt:', caseSensitive: false), '');
    final endpoints = [
      'https://dns.alidns.com/resolve?name=$cleanDomain&type=16',
      'https://doh.pub/dns-query?name=$cleanDomain&type=TXT',
      'https://cloudflare-dns.com/dns-query?name=$cleanDomain&type=TXT',
    ];
    for (final url in endpoints) {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set('Accept', 'application/dns-json');
        final resp = await req.close().timeout(const Duration(seconds: 6));
        if (resp.statusCode != 200) continue;
        final body = await resp.transform(utf8.decoder).join();
        final json = jsonDecode(body) as Map<String, dynamic>;
        final answers = json['Answer'];
        if (answers is List) {
          for (final ans in answers) {
            if (ans is Map && ans['data'] != null) {
              final raw = ans['data']
                  .toString()
                  .replaceAll('"', '')
                  .trim();
              final parsed = _parseHostPort(raw);
              if (parsed != null) return parsed;
            }
          }
        }
      } catch (_) {
        // try next DoH resolver
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  static (String, int)? _parseHostPort(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('[')) {
      final end = s.indexOf(']');
      if (end > 1 && end + 2 < s.length && s[end + 1] == ':') {
        final host = s.substring(1, end);
        final port = int.tryParse(s.substring(end + 2));
        if (port != null && port > 0 && port <= 65535) return (host, port);
      }
      return null;
    }
    final idx = s.lastIndexOf(':');
    if (idx > 0 && idx + 1 < s.length) {
      final host = s.substring(0, idx).trim();
      final port = int.tryParse(s.substring(idx + 1).trim());
      if (host.isNotEmpty && port != null && port > 0 && port <= 65535) {
        return (host, port);
      }
    }
    return null;
  }
}

/// Local loopback TCP proxy that tunnels `mstsc.exe` over RustDesk's
/// AVI-disguised HTTP tunnel (`GET /t/rdp-<id>/live.avi` + `POST /api/t_up`).
class _WindowsAviRdpProxy {
  final String remoteHost;
  final int remotePort;
  final int remoteRdpPort;

  ServerSocket? _server;
  final List<Socket> _sockets = [];
  bool _stopped = false;
  final _rng = Random.secure();

  _WindowsAviRdpProxy({
    required this.remoteHost,
    required this.remotePort,
    required this.remoteRdpPort,
  });

  Future<int> start() async {
    final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server = srv;
    srv.listen((localSocket) {
      if (_stopped) {
        localSocket.destroy();
        return;
      }
      _sockets.add(localSocket);
      _handleLocal(localSocket);
    });
    return srv.port;
  }

  Future<void> stop() async {
    _stopped = true;
    try {
      await _server?.close();
    } catch (_) {}
    _server = null;
    for (final s in List<Socket>.from(_sockets)) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _sockets.clear();
  }

  String _generateSid() {
    final hex = List.generate(
      8,
      (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return 'rdp-$hex';
  }

  Future<void> _handleLocal(Socket localSocket) async {
    Socket? downSocket;
    Socket? upSocket;
    try {
      localSocket.setOption(SocketOption.tcpNoDelay, true);
      final sid = _generateSid();
      final hostHeader = '$remoteHost:$remotePort';

      // 1. Open downlink: pure `/t/rdp-<id>/live.avi` (no query string after .avi!)
      downSocket = await Socket.connect(
        remoteHost,
        remotePort,
        timeout: const Duration(seconds: 12),
      );
      downSocket.setOption(SocketOption.tcpNoDelay, true);
      _sockets.add(downSocket);

      downSocket.add(ascii.encode(
        'GET /t/$sid/live.avi HTTP/1.1\r\n'
        'Host: $hostHeader\r\n'
        'User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36\r\n'
        'Accept: */*\r\n'
        'Connection: close\r\n\r\n',
      ));
      await downSocket.flush();

      final downReader = _BufferedSocketReader(downSocket);
      final statusLine = await downReader.readHttpHeaders();
      if (!statusLine.contains('200')) {
        throw StateError('AVI live.avi rejected: $statusLine');
      }
      // Skip 24-byte AVI RIFF + LIST movi header
      await downReader.readExact(24);

      // 2. Open uplink: POST /api/t_up?sid={sid}&seq=0&target=rdp&rdp_port={remoteRdpPort}
      upSocket = await Socket.connect(
        remoteHost,
        remotePort,
        timeout: const Duration(seconds: 12),
      );
      upSocket.setOption(SocketOption.tcpNoDelay, true);
      _sockets.add(upSocket);
      final upReader = _BufferedSocketReader(upSocket);

      upSocket.add(ascii.encode(
        'POST /api/t_up?sid=$sid&seq=0&target=rdp&rdp_port=$remoteRdpPort HTTP/1.1\r\n'
        'Host: $hostHeader\r\n'
        'User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36\r\n'
        'Content-Type: application/octet-stream\r\n'
        'Content-Length: 0\r\n'
        'Connection: keep-alive\r\n\r\n',
      ));
      await upSocket.flush();
      final initStatus = await upReader.readHttpHeadersAndBody();
      if (!initStatus.contains('200')) {
        throw StateError('AVI t_up init rejected: $initStatus');
      }

      // 3. Pump downlink (AVI 00dc chunks -> localSocket)
      // NOTE: web_server.rs writes `00dc` + le32(len) + payload with NO odd-byte padding.
      final downDone = () async {
        try {
          while (!_stopped) {
            final hdr = await downReader.readExact(8);
            if (hdr[0] != 0x30 ||
                hdr[1] != 0x30 ||
                hdr[2] != 0x64 ||
                hdr[3] != 0x63) {
              throw FormatException('Invalid AVI chunk magic: $hdr');
            }
            final len = hdr[4] |
                (hdr[5] << 8) |
                (hdr[6] << 16) |
                (hdr[7] << 24);
            if (len < 0 || len > 16 * 1024 * 1024) break;
            if (len > 0) {
              final payload = await downReader.readExact(len);
              localSocket.add(payload);
            }
          }
        } catch (e) {
          debugPrint('Windows AVI RDP downlink closed (sid=$sid): $e');
        }
      }();

      // 4. Pump uplink (localSocket -> keep-alive POST /api/t_up)
      final upDone = () async {
        int seq = 1;
        try {
          await for (final chunk in localSocket) {
            if (_stopped || chunk.isEmpty) break;
            upSocket!.add(ascii.encode(
              'POST /api/t_up?sid=$sid&seq=$seq&target=rdp HTTP/1.1\r\n'
              'Host: $hostHeader\r\n'
              'Content-Type: application/octet-stream\r\n'
              'Content-Length: ${chunk.length}\r\n'
              'Connection: keep-alive\r\n\r\n',
            ));
            upSocket.add(chunk);
            await upSocket.flush();
            final st = await upReader.readHttpHeadersAndBody();
            if (!st.contains('200')) break;
            seq++;
          }
        } catch (_) {}
      }();

      await Future.any([downDone, upDone]);
    } catch (_) {
      // Connection closed or failed
    } finally {
      try {
        localSocket.destroy();
      } catch (_) {}
      try {
        downSocket?.destroy();
      } catch (_) {}
      try {
        upSocket?.destroy();
      } catch (_) {}
    }
  }
}

class _BufferedSocketReader {
  final StreamIterator<Uint8List> _it;
  final BytesBuilder _buf = BytesBuilder(copy: false);
  Uint8List _cur = Uint8List(0);
  int _off = 0;

  _BufferedSocketReader(Socket socket) : _it = StreamIterator<Uint8List>(socket);

  Future<bool> _fill() async {
    if (_off < _cur.length) return true;
    if (!await _it.moveNext()) return false;
    _cur = _it.current;
    _off = 0;
    return _cur.isNotEmpty || await _fill();
  }

  Future<int> readByte() async {
    if (!await _fill()) throw const SocketException('EOF');
    return _cur[_off++];
  }

  Future<Uint8List> readExact(int n) async {
    if (n == 0) return Uint8List(0);
    final out = Uint8List(n);
    int pos = 0;
    while (pos < n) {
      if (!await _fill()) throw const SocketException('Unexpected EOF');
      final avail = _cur.length - _off;
      final take = (n - pos) < avail ? (n - pos) : avail;
      out.setRange(pos, pos + take, _cur, _off);
      _off += take;
      pos += take;
    }
    return out;
  }

  Future<String> readHttpHeaders() async {
    _buf.clear();
    int state = 0;
    while (true) {
      final b = await readByte();
      _buf.addByte(b);
      if (state == 0 && b == 13) {
        state = 1;
      } else if (state == 1 && b == 10) {
        state = 2;
      } else if (state == 2 && b == 13) {
        state = 3;
      } else if (state == 3 && b == 10) {
        break;
      } else {
        state = (b == 13) ? 1 : 0;
      }
      if (_buf.length > 16384) throw const FormatException('HTTP header too large');
    }
    final raw = latin1.decode(_buf.takeBytes());
    return raw.split('\r\n').first;
  }

  Future<String> readHttpHeadersAndBody() async {
    _buf.clear();
    int state = 0;
    while (true) {
      final b = await readByte();
      _buf.addByte(b);
      if (state == 0 && b == 13) {
        state = 1;
      } else if (state == 1 && b == 10) {
        state = 2;
      } else if (state == 2 && b == 13) {
        state = 3;
      } else if (state == 3 && b == 10) {
        break;
      } else {
        state = (b == 13) ? 1 : 0;
      }
      if (_buf.length > 16384) throw const FormatException('HTTP header too large');
    }
    final raw = latin1.decode(_buf.takeBytes());
    final lines = raw.split('\r\n');
    int contentLength = 0;
    for (final line in lines.skip(1)) {
      final idx = line.indexOf(':');
      if (idx > 0 &&
          line.substring(0, idx).trim().toLowerCase() == 'content-length') {
        contentLength = int.tryParse(line.substring(idx + 1).trim()) ?? 0;
      }
    }
    if (contentLength > 0) {
      await readExact(contentLength);
    }
    return lines.first;
  }
}
