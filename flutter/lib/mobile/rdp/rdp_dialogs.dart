import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/rdp/windows_rdp_launcher.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart';
import 'package:flutter_hbb/mobile/rdp/rdp_id_tunnel.dart';
import 'package:flutter_hbb/mobile/rdp/rdp_manager.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// Branded "Rdesk" button label using the Rust gear-R logo + "desk".
Widget buildRdeskLabel({
  required Color color,
  required double fontSize,
  double? iconSize,
}) {
  final sz = iconSize ?? (fontSize + 3.5);
  return Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      SvgPicture.asset(
        'assets/rust-logo-blk.svg',
        width: sz,
        height: sz,
        colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
      ),
      const SizedBox(width: 1),
      Text(
        'desk',
        style: TextStyle(
          color: color,
          fontSize: fontSize,
          fontWeight: FontWeight.bold,
          height: 1.0,
        ),
      ),
    ],
  );
}

Future<void> connectAndroidRdp(
  BuildContext context,
  RdpProfile profile, {
  String? peerId,
}) async {
  var target = profile;
  final isIdTunnel = peerId != null &&
      !RdpManager.instance.hasCustomPeerRdpAddress(peerId) &&
      RdpManager.isRustDeskIdPeer(peerId);

  final needsConfig = isIdTunnel
      ? (target.username.trim().isEmpty || target.password.isEmpty)
      : !target.hasCredentials;
  if (needsConfig) {
    final res = await showRdpConfigDialog(
      context,
      initial: target,
      peerId: peerId,
      initialCustomAddress:
          peerId != null && RdpManager.instance.hasCustomPeerRdpAddress(peerId),
      showNameField: peerId == null,
      title: peerId != null ? 'RDP 设置 ($peerId)' : 'RDP 设置',
    );
    if (res == null) return;
    if (peerId != null) {
      await RdpManager.instance.savePeerRdpProfile(
        peerId,
        res.profile,
        customAddress: res.useCustomAddress,
      );
    } else {
      await RdpManager.instance.saveProfile(res.profile);
    }
    if (!res.connectNow || !context.mounted) return;
    target = res.profile;
  }

  if (peerId == null) {
    await RdpManager.instance.saveProfile(target);
  }
  await RdpManager.instance.saveLastConnectMeta(
    mode: peerId != null ? 'dual' : 'rdp',
    targetId: peerId ?? target.syntheticPeerId,
    displayAddress: peerId ?? target.addressDisplay,
  );
  if (!context.mounted) return;

  // For RustDesk ID peers (9-digit, 10-digit, or custom ID) without a custom
  // override address, open a native RustDesk PortForward tunnel to remote 3389.
  RdpIdTunnel? idTunnel;
  final useIdTunnelNow = peerId != null &&
      !RdpManager.instance.hasCustomPeerRdpAddress(peerId) &&
      RdpManager.isRustDeskIdPeer(peerId);
  if (useIdTunnelNow || (isIdTunnel && target.host.isEmpty)) {
    idTunnel = await RdpIdTunnel.open(
      context,
      peerId: peerId!,
      remoteRdpPort: target.rdpInnerPort,
    );
    if (idTunnel == null || !context.mounted) return;
    target = target.copyWith(
      host: '127.0.0.1',
      port: idTunnel.localPort,
      useDnsTxt: false,
      useAviTunnel: false,
    );
  } else if (!target.useDnsTxt && RdpManager.is302Address(target.host)) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text('正在解析 302 地址: ${target.host} ...'),
        duration: const Duration(seconds: 3),
      ),
    );
    final resolved = await RdpManager.resolve302HostPort(
      target.host,
      defaultPort: target.useAviTunnel
          ? 21120
          : (peerId != null ? 21118 : target.port),
    );
    if (!context.mounted) return;
    if (resolved == null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('302 地址解析失败: ${target.host}'),
          backgroundColor: Colors.red.shade700,
        ),
      );
      return;
    }
    target = target.copyWith(host: resolved.$1, port: resolved.$2);
  }

  if (!kIsWeb && Platform.isWindows) {
    await WindowsRdpLauncher.launch(
      context,
      target,
      onExit: idTunnel != null ? () => idTunnel!.close() : null,
    );
    return;
  }
  try {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (BuildContext context) => RemotePage(
          id: target.displayTitle,
          rdpProfile: target,
        ),
      ),
    );
  } finally {
    await idTunnel?.close();
  }
}

class RdpDialogResult {
  final RdpProfile profile;
  final bool connectNow;
  final bool useCustomAddress;
  const RdpDialogResult(
    this.profile, {
    required this.connectNow,
    this.useCustomAddress = true,
  });
}

Future<RdpDialogResult?> showRdpConfigDialog(
  BuildContext context, {
  required RdpProfile initial,
  String? peerId,
  bool initialCustomAddress = true,
  bool showNameField = true,
  bool showConnectButton = true,
  String title = 'RDP 设置',
}) {
  final nameCtrl = TextEditingController(text: initial.name);
  final hostCtrl = TextEditingController(text: initial.host);
  final portCtrl = TextEditingController(text: '${initial.port}');
  final userCtrl = TextEditingController(text: initial.username);
  final passCtrl = TextEditingController(text: initial.password);
  final domainCtrl = TextEditingController(text: initial.domain);
  final customWCtrl = TextEditingController(text: '${initial.customWidth}');
  final customHCtrl = TextEditingController(text: '${initial.customHeight}');

  final hasPeerContext = peerId != null && peerId.trim().isNotEmpty;
  bool useCustomAddress = !hasPeerContext || initialCustomAddress;
  bool useDnsTxt = initial.useDnsTxt;
  bool useAviTunnel = initial.useAviTunnel;
  String resMode = initial.resolutionMode;
  int dpiScale = initial.dpiScale;
  int graphicsMode = initial.graphicsMode;
  bool ignoreCert = initial.ignoreCert;
  bool enableMic = initial.enableMic;
  bool obscurePass = true;

  const dpiOptions = [100, 125, 150, 175, 200, 225, 250, 300];
  if (!dpiOptions.contains(dpiScale)) dpiScale = 200;

  String inheritedDesc() {
    if (!hasPeerContext) return '';
    if (RdpManager.isRustDeskIdPeer(peerId)) {
      return '通过 RustDesk ID ($peerId) 加密隧道转发至 3389（兼容老版）';
    }
    final ep = RdpManager.deriveEndpointFromPeerId(peerId);
    if (ep.useAviTunnel) {
      final addrDesc = ep.useDnsTxt
          ? 'txt:${ep.host}'
          : (RdpManager.is302Address(ep.host) ? ep.host : '${ep.host}:${ep.port}');
      return '自动复用条目 AVI 通道：$addrDesc';
    }
    if (ep.useDnsTxt) {
      return '自动复用条目 STUN TXT 地址：txt:${ep.host}（同端口转 3389）';
    }
    if (RdpManager.is302Address(ep.host)) {
      return '自动复用条目 302 跳转地址：${ep.host}（同端口转 3389）';
    }
    return '自动复用条目直连地址：${ep.host}:${ep.port}（同端口转 3389）';
  }

  return showDialog<RdpDialogResult>(
    context: context,
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          RdpProfile buildProfile() {
            String host;
            int port;
            bool finalTxt;
            bool finalAvi;
            if (hasPeerContext && !useCustomAddress) {
              final ep = RdpManager.deriveEndpointFromPeerId(peerId);
              host = ep.host;
              port = ep.port;
              finalTxt = ep.useDnsTxt;
              finalAvi = ep.useAviTunnel;
            } else {
              host = hostCtrl.text.trim();
              port = int.tryParse(portCtrl.text.trim()) ?? 3389;
              finalTxt = useDnsTxt;
              finalAvi = useAviTunnel;
              // Support pasted host:port when not using DNS TXT or 302 URL
              if (!finalTxt &&
                  !RdpManager.is302Address(host) &&
                  host.contains(':') &&
                  !host.startsWith('[')) {
                final idx = host.lastIndexOf(':');
                final maybePort = int.tryParse(host.substring(idx + 1));
                if (maybePort != null && maybePort > 0 && maybePort <= 65535) {
                  host = host.substring(0, idx);
                  port = maybePort;
                }
              }
            }
            return initial.copyWith(
              name: nameCtrl.text.trim(),
              host: host,
              port: port,
              username: userCtrl.text.trim(),
              password: passCtrl.text,
              domain: domainCtrl.text.trim(),
              useDnsTxt: finalTxt,
              useAviTunnel: finalAvi,
              resolutionMode: resMode,
              customWidth: int.tryParse(customWCtrl.text.trim()) ?? 1920,
              customHeight: int.tryParse(customHCtrl.text.trim()) ?? 1080,
              dpiScale: dpiScale,
              graphicsMode: graphicsMode,
              ignoreCert: ignoreCert,
              enableMic: enableMic,
            );
          }

          bool canSave(RdpProfile p) {
            if (hasPeerContext && !useCustomAddress) {
              return p.username.isNotEmpty;
            }
            return p.host.isNotEmpty;
          }

          final dialogWidth =
              (MediaQuery.of(ctx).size.width - 80).clamp(280.0, 420.0);
          return AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: dialogWidth,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (showNameField)
                      TextField(
                        controller: nameCtrl,
                        decoration: const InputDecoration(
                          labelText: '备注名称（可选）',
                          isDense: true,
                        ),
                      ),
                    if (hasPeerContext)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: const Text('自定义独立 RDP 地址'),
                        subtitle: const Text('兼容老版无复用网关或独立 3389 端口'),
                        value: useCustomAddress,
                        onChanged: (v) => setState(() => useCustomAddress = v),
                      ),
                    if (hasPeerContext && !useCustomAddress)
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: Colors.blue.withOpacity(0.08),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                              color: Colors.blue.withOpacity(0.3), width: 0.8),
                        ),
                        child: Text(
                          inheritedDesc(),
                          style: TextStyle(
                              fontSize: 12, color: Colors.blue.shade800),
                        ),
                      ),
                  if (useCustomAddress) ...[
                    TextField(
                      controller: hostCtrl,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        labelText: useDnsTxt
                            ? 'DNS TXT 域名'
                            : (RdpManager.is302Address(hostCtrl.text)
                                ? '302 跳转 / 获取地址 URL'
                                : '主机地址 (IP、域名或 302:域名)'),
                        hintText: useDnsTxt
                            ? '例如: rdp.example.com'
                            : '例如: 192.168.1.10 或 302:rdp.example.com',
                        isDense: true,
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text('启用 DNS TXT 解析'),
                      subtitle: const Text('从域名 TXT 记录自动解析 IP:端口'),
                      value: useDnsTxt,
                      onChanged: (v) => setState(() => useDnsTxt = v),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text('启用伪装 AVI 加速通道'),
                      subtitle: const Text('经被控端 AVI 端口伪装流转发至本机 3389'),
                      value: useAviTunnel,
                      onChanged: (v) => setState(() => useAviTunnel = v),
                    ),
                    if (!useDnsTxt && !RdpManager.is302Address(hostCtrl.text))
                      TextField(
                        controller: portCtrl,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: useAviTunnel ? 'AVI 通道端口' : '端口',
                          hintText:
                              useAviTunnel ? '被控端 web-avi-port' : '3389',
                          isDense: true,
                        ),
                      ),
                  ],
                  TextField(
                    controller: userCtrl,
                    decoration: const InputDecoration(
                      labelText: '用户名',
                      isDense: true,
                    ),
                  ),
                  TextField(
                    controller: passCtrl,
                    obscureText: obscurePass,
                    decoration: InputDecoration(
                      labelText: '密码',
                      isDense: true,
                      suffixIcon: IconButton(
                        icon: Icon(obscurePass ? Icons.visibility_off : Icons.visibility),
                        onPressed: () => setState(() => obscurePass = !obscurePass),
                      ),
                    ),
                  ),
                  TextField(
                    controller: domainCtrl,
                    decoration: const InputDecoration(
                      labelText: '域 (可选)',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    value: resMode,
                    isDense: true,
                    decoration: const InputDecoration(labelText: '分辨率'),
                    items: const [
                      DropdownMenuItem(value: 'auto', child: Text('自动匹配屏幕 (1:1 推荐)')),
                      DropdownMenuItem(value: '1080p', child: Text('1920 × 1080 (FHD)')),
                      DropdownMenuItem(value: '1440p', child: Text('2560 × 1440 (QHD)')),
                      DropdownMenuItem(value: '4k', child: Text('3840 × 2160 (4K)')),
                      DropdownMenuItem(value: 'custom', child: Text('自定义分辨率')),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => resMode = v);
                    },
                  ),
                  if (resMode == 'custom') ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: customWCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: '宽',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: customHCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: '高',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                  DropdownButtonFormField<int>(
                    value: dpiScale,
                    isDense: true,
                    decoration: const InputDecoration(labelText: '放大倍率 (DPI)'),
                    items: dpiOptions
                        .map((d) => DropdownMenuItem(value: d, child: Text('$d%')))
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setState(() => dpiScale = v);
                    },
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<int>(
                    value: graphicsMode,
                    isDense: true,
                    decoration: const InputDecoration(labelText: '图像模式'),
                    items: const [
                      DropdownMenuItem(value: 0, child: Text('智能混合 (AVC444 + ClearCodec)')),
                      DropdownMenuItem(value: 1, child: Text('文字锐利优先 (RFX)')),
                      DropdownMenuItem(value: 2, child: Text('流畅视频优先 (H.264)')),
                      DropdownMenuItem(value: 3, child: Text('传统兼容 (GDI)')),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => graphicsMode = v);
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('启用本地麦克风 (录音到远端)'),
                    subtitle: const Text('仅在 RDP 会话内生效，不影响 RustDesk 语音'),
                    value: enableMic,
                    onChanged: (v) async {
                      setState(() => enableMic = v);
                      if (v) {
                        await RdpManager.instance.requestMicPermission();
                      }
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('忽略证书警告'),
                    value: ignoreCert,
                    onChanged: (v) => setState(() => ignoreCert = v),
                  ),
                ],
              ),
            ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () {
                  final p = buildProfile();
                  if (!canSave(p)) return;
                  Navigator.of(ctx).pop(RdpDialogResult(
                    p,
                    connectNow: false,
                    useCustomAddress: useCustomAddress,
                  ));
                },
                child: const Text('保存'),
              ),
              if (showConnectButton)
                ElevatedButton(
                  onPressed: () {
                    final p = buildProfile();
                    if (!canSave(p)) return;
                    Navigator.of(ctx).pop(RdpDialogResult(
                      p,
                      connectNow: true,
                      useCustomAddress: useCustomAddress,
                    ));
                  },
                  child: const Text('保存并连接'),
                ),
            ],
          );
        },
      );
    },
  );
}

/// Choice dialog when tapping a dual-mode (RDK + RDP) peer card directly.
/// Returns `'rdk'`, `'rdp'`, or `null` if cancelled.
Future<String?> showDualConnectChoiceDialog(
  BuildContext context, {
  required String title,
  required String peerId,
}) {
  bool remember = false;
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          Future<void> pick(String mode) async {
            if (remember) {
              await RdpManager.instance.setPeerPreferredMode(peerId, mode);
            }
            if (ctx.mounted) {
              Navigator.of(ctx).pop(mode);
            }
          }

          return AlertDialog(
            title: Text('选择连接方式 · $title',
                style: const TextStyle(fontSize: 16)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.teal.shade600,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        onPressed: () => pick('rdk'),
                        child: buildRdeskLabel(
                          color: Colors.white,
                          fontSize: 15,
                          iconSize: 19,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.blue.shade600,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        onPressed: () => pick('rdp'),
                        child: const Text('RDP',
                            style: TextStyle(
                                fontSize: 15, fontWeight: FontWeight.bold)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('记住此主机默认方式',
                      style: TextStyle(fontSize: 13)),
                  subtitle: const Text('下次点击卡片直接连接，仍可点卡片按钮切换',
                      style: TextStyle(fontSize: 11)),
                  value: remember,
                  onChanged: (v) => setState(() => remember = v ?? false),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('取消'),
              ),
            ],
          );
        },
      );
    },
  );
}
