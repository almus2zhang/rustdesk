import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/rdp/rdp_manager.dart';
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
    BuildContext? context, {
    required String peerId,
    int remoteRdpPort = 3389,
    bool showToast = true,
  }) async {
    final sw = Stopwatch()..start();
    debugPrint('[RDP_PERF] stage=TUNNEL_OPEN_START peer=$peerId remoteRdpPort=$remoteRdpPort');
    final tmp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final localPort = tmp.port;
    await tmp.close();

    final ffi = FFI(null);

    // Show a lightweight non-blocking progress toast while starting tunnel.
    if (showToast && context != null && context.mounted) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        SnackBar(
          content: Text('正在通过 RustDesk ID ($peerId) 建立 RDP 隧道...'),
          duration: const Duration(seconds: 3),
        ),
      );
    }

    final readyCompleter =
        RdpManager.instance.registerPortForwardWaiter(localPort);

    ffi.start(
      peerId,
      isPortForward: true,
      isRdp: false,
    );

    // Event-driven readiness: invoke sessionAddPortForward with non-persisted
    // `rdp-ephemeral` marker until Rust port_forward::listen binds
    // 127.0.0.1:<localPort> and emits `port-forward-ready` (typically 1–15ms).
    try {
      const maxWaitMs = 1500;
      int attempts = 0;
      while (!readyCompleter.isCompleted && sw.elapsedMilliseconds < maxWaitMs) {
        attempts++;
        await bind.sessionAddPortForward(
          sessionId: ffi.sessionId,
          localPort: localPort,
          remoteHost: 'rdp-ephemeral',
          remotePort: remoteRdpPort,
        );
        if (readyCompleter.isCompleted) break;
        await Future.any([
          readyCompleter.future,
          Future.delayed(const Duration(milliseconds: 100)),
        ]);
      }
      final isReady = readyCompleter.isCompleted;
      RdpManager.instance.unregisterPortForwardWaiter(localPort);
      debugPrint(
          '[RDP_PERF] stage=TUNNEL_LISTENER_READY dt_ms=${sw.elapsedMilliseconds} localPort=$localPort eventReady=$isReady attempts=$attempts');
      if (!isReady) {
        try {
          ffi.close();
          ffi.dialogManager.dismissAll();
        } catch (_) {}
        if (showToast && context != null && context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(
              content: const Text('本地 RDP 隧道监听启动超时，请重试'),
              backgroundColor: Colors.red.shade700,
            ),
          );
        }
        return null;
      }
      return RdpIdTunnel._(peerId, localPort, ffi);
    } catch (e) {
      RdpManager.instance.unregisterPortForwardWaiter(localPort);
      try {
        ffi.close();
        ffi.dialogManager.dismissAll();
      } catch (_) {}
      if (showToast && context != null && context.mounted) {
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
