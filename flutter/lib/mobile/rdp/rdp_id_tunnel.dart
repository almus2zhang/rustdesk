import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Opens a temporary RustDesk native PortForward tunnel for a 9-digit RustDesk ID
/// (`127.0.0.1:<localPort>` -> remote `localhost:<remoteRdpPort>`).
/// Works on both Android and Windows and is 100% compatible with older RustDesk hosts.
class RdpIdTunnel {
  final String peerId;
  final int localPort;
  final FFI _ffi;
  bool _closed = false;

  RdpIdTunnel._(this.peerId, this.localPort, this._ffi);

  static Future<RdpIdTunnel?> open(
    BuildContext context, {
    required String peerId,
    int remoteRdpPort = 3389,
  }) async {
    final tmp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final localPort = tmp.port;
    await tmp.close();

    final ffi = FFI(null);
    bool ready = false;
    final completer = Completer<bool>();

    // Show a lightweight non-blocking progress toast while establishing tunnel.
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text('正在通过 RustDesk ID ($peerId) 建立 RDP 隧道...'),
        duration: const Duration(seconds: 4),
      ),
    );

    ffi.start(
      peerId,
      isPortForward: true,
      isRdp: false,
    );

    // Poll until peer info is ready (session authenticated) or timeout/closed.
    Timer? pollTimer;
    int ticks = 0;
    pollTimer = Timer.periodic(const Duration(milliseconds: 250), (t) {
      ticks++;
      if (ffi.ffiModel.pi.isSet.isTrue) {
        ready = true;
        t.cancel();
        if (!completer.isCompleted) completer.complete(true);
      } else if (ticks >= 120) {
        // 30s timeout (allows time for user to enter password if prompted)
        t.cancel();
        if (!completer.isCompleted) completer.complete(false);
      }
    });

    final ok = await completer.future;
    pollTimer.cancel();

    if (!ok || !ready) {
      try {
        ffi.close();
        ffi.dialogManager.dismissAll();
      } catch (_) {}
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('建立 RustDesk ID ($peerId) RDP 隧道超时或已取消'),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
      return null;
    }

    try {
      await bind.sessionAddPortForward(
        sessionId: ffi.sessionId,
        localPort: localPort,
        remoteHost: 'localhost',
        remotePort: remoteRdpPort,
      );
      // Give the local TCP listener a brief moment to bind.
      await Future.delayed(const Duration(milliseconds: 300));
      return RdpIdTunnel._(peerId, localPort, ffi);
    } catch (e) {
      try {
        ffi.close();
        ffi.dialogManager.dismissAll();
      } catch (_) {}
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text('启动本地 RDP 转发端口失败: $e'),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
      return null;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await bind.sessionRemovePortForward(
        sessionId: _ffi.sessionId,
        localPort: localPort,
      );
    } catch (_) {}
    try {
      _ffi.close();
      _ffi.dialogManager.dismissAll();
    } catch (_) {}
  }
}
