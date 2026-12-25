import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/rdp/windows_rdp_launcher.dart';
import 'package:flutter_hbb/mobile/pages/remote_page.dart';
import 'package:flutter_hbb/mobile/rdp/rdp_manager.dart';

Future<void> connectAndroidRdp(
  BuildContext context,
  RdpProfile profile, {
  String? peerId,
}) async {
  var target = profile;
  if (!target.hasCredentials) {
    final res = await showRdpConfigDialog(
      context,
      initial: target,
      showNameField: peerId == null,
      title: peerId != null ? 'RDP 设置 ($peerId)' : 'RDP 设置',
    );
    if (res == null) return;
    if (peerId != null) {
      await RdpManager.instance.savePeerRdpProfile(peerId, res.profile);
    } else {
      await RdpManager.instance.saveProfile(res.profile);
    }
    if (!res.connectNow || !context.mounted) return;
    target = res.profile;
  }
  await RdpManager.instance.saveLastConnectMeta(
    mode: peerId != null ? 'dual' : 'rdp',
    targetId: peerId ?? target.syntheticPeerId,
    displayAddress: peerId ?? target.addressDisplay,
  );
  if (!context.mounted) return;
  if (!kIsWeb && Platform.isWindows) {
    await WindowsRdpLauncher.launch(context, target);
    return;
  }
  await Navigator.push(
    context,
    MaterialPageRoute(
      builder: (BuildContext context) => RemotePage(
        id: target.displayTitle,
        rdpProfile: target,
      ),
    ),
  );
}

class RdpDialogResult {
  final RdpProfile profile;
  final bool connectNow;
  const RdpDialogResult(this.profile, {required this.connectNow});
}

Future<RdpDialogResult?> showRdpConfigDialog(
  BuildContext context, {
  required RdpProfile initial,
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

  return showDialog<RdpDialogResult>(
    context: context,
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          RdpProfile buildProfile() {
            var host = hostCtrl.text.trim();
            var port = int.tryParse(portCtrl.text.trim()) ?? 3389;
            // Support pasted host:port when not using DNS TXT
            if (!useDnsTxt && host.contains(':') && !host.startsWith('[')) {
              final idx = host.lastIndexOf(':');
              final maybePort = int.tryParse(host.substring(idx + 1));
              if (maybePort != null && maybePort > 0 && maybePort <= 65535) {
                host = host.substring(0, idx);
                port = maybePort;
              }
            }
            return initial.copyWith(
              name: nameCtrl.text.trim(),
              host: host,
              port: port,
              username: userCtrl.text.trim(),
              password: passCtrl.text,
              domain: domainCtrl.text.trim(),
              useDnsTxt: useDnsTxt,
              useAviTunnel: useAviTunnel,
              resolutionMode: resMode,
              customWidth: int.tryParse(customWCtrl.text.trim()) ?? 1920,
              customHeight: int.tryParse(customHCtrl.text.trim()) ?? 1080,
              dpiScale: dpiScale,
              graphicsMode: graphicsMode,
              ignoreCert: ignoreCert,
              enableMic: enableMic,
            );
          }

          return AlertDialog(
            title: Text(title),
            content: SingleChildScrollView(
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
                  TextField(
                    controller: hostCtrl,
                    decoration: InputDecoration(
                      labelText: useDnsTxt ? 'DNS TXT 域名' : '主机地址 (IP 或域名)',
                      hintText: useDnsTxt ? '例如: rdp.example.com' : '例如: 192.168.1.10',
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
                  if (!useDnsTxt)
                    TextField(
                      controller: portCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: useAviTunnel ? 'AVI 通道端口' : '端口',
                        hintText: useAviTunnel ? '被控端 web-avi-port' : '3389',
                        isDense: true,
                      ),
                    ),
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
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () {
                  final p = buildProfile();
                  if (p.host.isEmpty) return;
                  Navigator.of(ctx).pop(RdpDialogResult(p, connectNow: false));
                },
                child: const Text('保存'),
              ),
              if (showConnectButton)
                ElevatedButton(
                  onPressed: () {
                    final p = buildProfile();
                    if (p.host.isEmpty) return;
                    Navigator.of(ctx).pop(RdpDialogResult(p, connectNow: true));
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
                        child: const Text('RDK',
                            style: TextStyle(
                                fontSize: 15, fontWeight: FontWeight.bold)),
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
