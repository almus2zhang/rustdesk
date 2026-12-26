import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher.dart';

/// Custom build version following GitHub Release tag (e.g. 1.4.6.15 -> 1.4.6.16).
const String kCustomAppVersion = '1.4.6.16';

/// Self-hosted OTA manifest URL (same hosting as myfile).
const String kCustomOtaVersionUrl =
    'https://chat.a66.nasnas.site/web/rustdesk/version.json';

class OtaPlatformInfo {
  final String version;
  final String url;
  final String exeUrl;
  final int size;
  final String changelog;
  final String releaseDate;

  const OtaPlatformInfo({
    required this.version,
    required this.url,
    this.exeUrl = '',
    this.size = 0,
    this.changelog = '',
    this.releaseDate = '',
  });
}

class OtaService {
  OtaService._();
  static final OtaService instance = OtaService._();

  final Rxn<OtaPlatformInfo> latestInfo = Rxn<OtaPlatformInfo>();
  final RxBool isDownloading = false.obs;
  final RxDouble downloadProgress = 0.0.obs;
  final RxString downloadStatus = ''.obs;
  final RxString downloadError = ''.obs;

  bool _cancelRequested = false;
  HttpClient? _activeClient;

  /// Compare dotted numeric versions (e.g. "1.4.6.15" vs "1.4.6.14").
  /// Returns > 0 if [a] > [b], < 0 if [a] < [b], 0 if equal.
  static int compareVersions(String a, String b) {
    final pa = a
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split('.')
        .map((e) => int.tryParse(e.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final pb = b
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split('.')
        .map((e) => int.tryParse(e.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final len = pa.length > pb.length ? pa.length : pb.length;
    for (int i = 0; i < len; i++) {
      final va = i < pa.length ? pa[i] : 0;
      final vb = i < pb.length ? pb[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }
    return 0;
  }

  static String? currentPlatformKey() {
    if (isWeb) return null;
    if (Platform.isAndroid) return 'android-arm64';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows-x64';
    if (Platform.isMacOS) {
      final ver = Platform.version.toLowerCase();
      if (ver.contains('arm64') || ver.contains('aarch64')) {
        return 'macos-arm64';
      }
      return 'macos-x64';
    }
    return null;
  }

  Future<OtaPlatformInfo?> checkUpdate({bool manual = false}) async {
    if (isWeb) return null;
    final platformKey = currentPlatformKey();
    if (platformKey == null) return null;

    if (!manual) {
      final enabled =
          await bind.mainGetLocalOption(key: kOptionEnableCheckUpdate);
      if (enabled == 'N') {
        return null;
      }
    }

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(Uri.parse(kCustomOtaVersionUrl));
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      req.headers.set(
          HttpHeaders.userAgentHeader, 'RustDesk-Custom/$kCustomAppVersion');
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        debugPrint('OTA check HTTP ${resp.statusCode}');
        return null;
      }
      final body = await resp.transform(utf8.decoder).join();
      final json = jsonDecode(body) as Map<String, dynamic>;

      final topVersion = (json['version'] ?? '').toString().trim();
      final topChangelog = (json['changelog'] ?? '').toString().trim();
      final topDate = (json['releaseDate'] ?? '').toString().trim();
      final platforms = json['platforms'];

      String remoteVersion = topVersion;
      String downloadUrl = '';
      String exeUrl = '';
      int size = 0;
      String changelog = topChangelog;

      if (platforms is Map<String, dynamic> &&
          platforms[platformKey] is Map<String, dynamic>) {
        final p = platforms[platformKey] as Map<String, dynamic>;
        final pv = (p['version'] ?? '').toString().trim();
        if (pv.isNotEmpty) remoteVersion = pv;
        downloadUrl = (p['url'] ?? '').toString().trim();
        exeUrl = (p['exeUrl'] ?? '').toString().trim();
        size = (p['size'] is int)
            ? p['size'] as int
            : int.tryParse('${p['size']}') ?? 0;
        final pc = (p['changelog'] ?? '').toString().trim();
        if (pc.isNotEmpty) changelog = pc;
      }

      if (remoteVersion.isEmpty || downloadUrl.isEmpty) {
        return null;
      }

      if (compareVersions(remoteVersion, kCustomAppVersion) > 0) {
        final info = OtaPlatformInfo(
          version: remoteVersion,
          url: downloadUrl,
          exeUrl: exeUrl,
          size: size,
          changelog: changelog,
          releaseDate: topDate,
        );
        latestInfo.value = info;
        stateGlobal.updateUrl.value = downloadUrl;
        debugPrint(
            'OTA update available for $platformKey: $kCustomAppVersion -> $remoteVersion');
        return info;
      } else {
        latestInfo.value = null;
        stateGlobal.updateUrl.value = '';
        return null;
      }
    } catch (e) {
      debugPrint('OTA check failed: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  void cancelDownload() {
    _cancelRequested = true;
    try {
      _activeClient?.close(force: true);
    } catch (_) {}
    _activeClient = null;
    isDownloading.value = false;
    downloadStatus.value = '';
  }

  static const MethodChannel _androidChannel = MethodChannel('mChannel');

  Future<void> startUpdate() async {
    final info = latestInfo.value;
    if (info == null || isDownloading.value) return;

    // iOS: open IPA / itms-services URL in Safari
    if (Platform.isIOS) {
      await launchUrl(Uri.parse(info.url),
          mode: LaunchMode.externalApplication);
      return;
    }

    // Determine target URL & file path
    String targetUrl = info.url;
    if (Platform.isWindows &&
        !bind.mainIsInstalled() &&
        info.exeUrl.isNotEmpty) {
      // Portable (not installed) Windows instance can use exe if preferred,
      // while installed instance uses MSI by default.
      targetUrl = info.url.isNotEmpty ? info.url : info.exeUrl;
    }

    String destPath;
    if (Platform.isAndroid) {
      final dir = await _androidChannel.invokeMethod<String>('get_ota_cache_dir');
      if (dir == null || dir.isEmpty) {
        await launchUrl(Uri.parse(targetUrl),
            mode: LaunchMode.externalApplication);
        return;
      }
      destPath = '$dir/rustdesk_ota_${info.version}.apk';
    } else {
      final uri = Uri.parse(targetUrl);
      final fileName = uri.pathSegments.isNotEmpty
          ? uri.pathSegments.last
          : (Platform.isWindows
              ? 'rustdesk-${info.version}-x86_64.msi'
              : 'rustdesk-${info.version}.dmg');
      destPath = '${Directory.systemTemp.path}${Platform.pathSeparator}$fileName';
    }

    isDownloading.value = true;
    downloadProgress.value = 0.0;
    downloadError.value = '';
    downloadStatus.value = '正在下载 ${info.version}...';
    _cancelRequested = false;

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    _activeClient = client;
    IOSink? sink;
    try {
      final req = await client.getUrl(Uri.parse(targetUrl));
      req.headers.set(
          HttpHeaders.userAgentHeader, 'RustDesk-Custom/$kCustomAppVersion');
      final resp = await req.close();
      if (resp.statusCode != 200) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final total = resp.contentLength > 0 ? resp.contentLength : info.size;
      final file = File(destPath);
      if (await file.exists()) {
        await file.delete();
      }
      final out = file.openWrite();
      sink = out;
      int received = 0;
      await for (final chunk in resp) {
        if (_cancelRequested) {
          await out.close();
          sink = null;
          if (await file.exists()) await file.delete();
          return;
        }
        out.add(chunk);
        received += chunk.length;
        if (total > 0) {
          final p = (received / total).clamp(0.0, 1.0);
          downloadProgress.value = p;
          downloadStatus.value =
              '下载中 ${(p * 100).toStringAsFixed(0)}% (${(received / 1048576).toStringAsFixed(1)}/${(total / 1048576).toStringAsFixed(1)} MB)';
        } else {
          downloadStatus.value =
              '下载中 ${(received / 1048576).toStringAsFixed(1)} MB';
        }
      }
      await out.flush();
      await out.close();
      sink = null;

      downloadProgress.value = 1.0;
      downloadStatus.value = '下载完成，正在拉起安装...';

      if (Platform.isAndroid) {
        final res = await _androidChannel
            .invokeMethod<String>('install_ota_apk', {'path': destPath});
        if (res == 'need_permission') {
          downloadStatus.value = '请允许“安装未知应用”后再次点击安装';
        } else if (res != null && res.startsWith('error:')) {
          downloadError.value = res.substring(6);
          downloadStatus.value = '';
        } else {
          downloadStatus.value = '已拉起安装器';
        }
      } else if (Platform.isWindows) {
        if (destPath.toLowerCase().endsWith('.msi')) {
          await Process.start('msiexec', ['/i', destPath],
              mode: ProcessStartMode.detached);
        } else {
          await Process.start(destPath, [], mode: ProcessStartMode.detached);
        }
        downloadStatus.value = '已启动安装程序';
      } else if (Platform.isMacOS) {
        await Process.start('open', [destPath],
            mode: ProcessStartMode.detached);
        downloadStatus.value = '已打开安装包';
      }
    } catch (e) {
      if (!_cancelRequested) {
        downloadError.value = '$e';
        downloadStatus.value = '';
      }
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        client.close(force: true);
      } catch (_) {}
      if (identical(_activeClient, client)) {
        _activeClient = null;
      }
      isDownloading.value = false;
    }
  }
}
