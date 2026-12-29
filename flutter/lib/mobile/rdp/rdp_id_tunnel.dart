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
    final sw = Stopwatch()..start();
    debugPrint('[RDP_PERF] stage=TUNNEL_OPEN_START peer=$peerId remoteRdpPort=$remoteRdpPort');
    final tmp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final localPort = tmp.port;
    await tmp.close();

    final ffi = FFI(null);

    // Show a lightweight non-blocking progress toast while starting tunnel.
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text('正在通过 RustDesk ID ($peerId) 建立 RDP 隧道...'),
        duration: const Duration(seconds: 3),
      ),
    );

    ffi.start(
      peerId,
      isPortForward: true,
      isRdp: false,
    );

    // Wait briefly for Rust io_loop to initialize its session command channel
    // before registering the local port-forward listener.
    // Note: RustDesk's PortForward mode connects & authenticates lazily when
    // the local TCP listener (127.0.0.1:localPort) accepts FreeRDP / mstsc.
    await Future.delayed(const Duration(milliseconds: 300));
    debugPrint('[RDP_PERF] stage=TUNNEL_AFTER_300MS_WAIT dt_ms=${sw.elapsedMilliseconds} localPort=$localPort');

    try {
      await bind.sessionAddPortForward(
        sessionId: ffi.sessionId,
        localPort: localPort,
        remoteHost: 'localhost',
        remotePort: remoteRdpPort,
      );
      // Give the local TCP listener a brief moment to bind.
      await Future.delayed(const Duration(milliseconds: 250));
      debugPrint('[RDP_PERF] stage=TUNNEL_LISTENER_READY dt_ms=${sw.elapsedMilliseconds} localPort=$localPort');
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
