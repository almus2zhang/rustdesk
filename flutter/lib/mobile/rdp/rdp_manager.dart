import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

bool get isRdpSupported =>
    !kIsWeb && (Platform.isAndroid || Platform.isWindows || Platform.isMacOS);

class RdpScanCode {
  final int code;
  final bool extended;
  const RdpScanCode(this.code, [this.extended = false]);
}

class RdpProfile {
  final String id;
  final String name;
  final String host;
  final int port;
  final String username;
  final String password;
  final String domain;
  final bool useDnsTxt;
  final bool useAviTunnel;
  final int rdpInnerPort;
  // auto, 1080p, 1440p, 4k, custom
  final String resolutionMode;
  final int customWidth;
  final int customHeight;
  final int dpiScale;
  // 0=HYBRID(AVC444), 1=OFFICE_SHARP_RFX, 2=VIDEO_AVC444, 3=LEGACY_GDI
  final int graphicsMode;
  final bool ignoreCert;
  final bool nlaEnabled;
  final bool enableMic;
  final bool isFavorite;

  const RdpProfile({
    required this.id,
    this.name = '',
    required this.host,
    this.port = 3389,
    this.username = '',
    this.password = '',
    this.domain = '',
    this.useDnsTxt = false,
    this.useAviTunnel = false,
    this.rdpInnerPort = 3389,
    this.resolutionMode = 'auto',
    this.customWidth = 1920,
    this.customHeight = 1080,
    this.dpiScale = 200,
    this.graphicsMode = 0,
    this.ignoreCert = true,
    this.nlaEnabled = true,
    this.enableMic = false,
    this.isFavorite = false,
  });

  String get displayTitle => name.isNotEmpty
      ? name
      : (useDnsTxt
          ? '$host (TXT)'
          : (RdpManager.is302Address(host) ? host : '$host:$port'));

  String get addressDisplay {
    if (useDnsTxt) return 'rdptxt://$host';
    if (RdpManager.is302Address(host)) {
      return useAviTunnel ? 'avi:$host' : host;
    }
    if (useAviTunnel) return 'rdpavi://$host:$port';
    return port == 3389 ? host : '$host:$port';
  }

  bool get hasCredentials =>
      host.trim().isNotEmpty &&
      username.trim().isNotEmpty &&
      password.isNotEmpty;

  String get syntheticPeerId => '${RdpManager.pureRdpPeerPrefix}$id';

  Peer toPeer() => Peer(
        id: syntheticPeerId,
        username: username,
        hostname: useDnsTxt
            ? 'DNS TXT: $host'
            : (RdpManager.is302Address(host)
                ? host
                : (port == 3389 ? host : '$host:$port')),
        alias: displayTitle,
        platform: kPeerPlatformWindows,
        tags: const [],
        hash: '',
        password: '',
        forceAlwaysRelay: false,
        rdpPort: '$port',
        rdpUsername: username,
        loginName: '',
        device_group_name: '',
        note: useAviTunnel ? 'AVI' : '',
      );

  RdpProfile copyWith({
    String? id,
    String? name,
    String? host,
    int? port,
    String? username,
    String? password,
    String? domain,
    bool? useDnsTxt,
    bool? useAviTunnel,
    int? rdpInnerPort,
    String? resolutionMode,
    int? customWidth,
    int? customHeight,
    int? dpiScale,
    int? graphicsMode,
    bool? ignoreCert,
    bool? nlaEnabled,
    bool? enableMic,
    bool? isFavorite,
  }) {
    return RdpProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      host: host ?? this.host,
      port: port ?? this.port,
      username: username ?? this.username,
      password: password ?? this.password,
      domain: domain ?? this.domain,
      useDnsTxt: useDnsTxt ?? this.useDnsTxt,
      useAviTunnel: useAviTunnel ?? this.useAviTunnel,
      rdpInnerPort: rdpInnerPort ?? this.rdpInnerPort,
      resolutionMode: resolutionMode ?? this.resolutionMode,
      customWidth: customWidth ?? this.customWidth,
      customHeight: customHeight ?? this.customHeight,
      dpiScale: dpiScale ?? this.dpiScale,
      graphicsMode: graphicsMode ?? this.graphicsMode,
      ignoreCert: ignoreCert ?? this.ignoreCert,
      nlaEnabled: nlaEnabled ?? this.nlaEnabled,
      enableMic: enableMic ?? this.enableMic,
      isFavorite: isFavorite ?? this.isFavorite,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'username': username,
        'password': password,
        'domain': domain,
        'useDnsTxt': useDnsTxt,
        'useAviTunnel': useAviTunnel,
        'rdpInnerPort': rdpInnerPort,
        'resolutionMode': resolutionMode,
        'customWidth': customWidth,
        'customHeight': customHeight,
        'dpiScale': dpiScale,
        'graphicsMode': graphicsMode,
        'ignoreCert': ignoreCert,
        'nlaEnabled': nlaEnabled,
        'enableMic': enableMic,
        'isFavorite': isFavorite,
      };

  factory RdpProfile.fromJson(Map<String, dynamic> json) => RdpProfile(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        host: (json['host'] ?? '').toString(),
        port: (json['port'] is int)
            ? json['port'] as int
            : int.tryParse('${json['port']}') ?? 3389,
        username: (json['username'] ?? '').toString(),
        password: (json['password'] ?? '').toString(),
        domain: (json['domain'] ?? '').toString(),
        useDnsTxt: json['useDnsTxt'] == true,
        useAviTunnel: json['useAviTunnel'] == true,
        rdpInnerPort: (json['rdpInnerPort'] is int)
            ? json['rdpInnerPort'] as int
            : int.tryParse('${json['rdpInnerPort']}') ?? 3389,
        resolutionMode: (json['resolutionMode'] ?? 'auto').toString(),
        customWidth: (json['customWidth'] is int)
            ? json['customWidth'] as int
            : int.tryParse('${json['customWidth']}') ?? 1920,
        customHeight: (json['customHeight'] is int)
            ? json['customHeight'] as int
            : int.tryParse('${json['customHeight']}') ?? 1080,
        dpiScale: (json['dpiScale'] is int)
            ? json['dpiScale'] as int
            : int.tryParse('${json['dpiScale']}') ?? 200,
        graphicsMode: (json['graphicsMode'] is int)
            ? json['graphicsMode'] as int
            : int.tryParse('${json['graphicsMode']}') ?? 0,
        ignoreCert: json['ignoreCert'] != false,
        nlaEnabled: json['nlaEnabled'] != false,
        enableMic: json['enableMic'] == true,
        isFavorite: json['isFavorite'] == true,
      );

  (int, int) resolveTargetSize(int screenPhysW, int screenPhysH) {
    int w;
    int h;
    switch (resolutionMode) {
      case '1080p':
        w = 1920;
        h = 1080;
        break;
      case '1440p':
        w = 2560;
        h = 1440;
        break;
      case '4k':
        w = 3840;
        h = 2160;
        break;
      case 'custom':
        w = customWidth;
        h = customHeight;
        break;
      case 'auto':
      default:
        w = screenPhysW;
        h = screenPhysH;
        break;
    }
    if (h > 2560) {
      final ratio = 2560.0 / h;
      w = (w * ratio).round();
      h = 2560;
    }
    w = (w.clamp(640, 4096) ~/ 4) * 4;
    h = (h.clamp(480, 2560) ~/ 4) * 4;
    return (w < 640 ? 640 : w, h < 480 ? 480 : h);
  }
}

class RdpManager {
  RdpManager._() {
    if (!kIsWeb && Platform.isAndroid) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  static final RdpManager instance = RdpManager._();

  static const MethodChannel _channel = MethodChannel('rdp_channel');
  static const String _profilesLocalOptionKey = 'android_rdp_profiles_v1';
  static const String _lastConnectMetaKey = 'android_last_connect_meta_v1';
  static const String pureRdpPeerPrefix = 'rdp_profile:';

  static bool isPureRdpPeerId(String id) => id.startsWith(pureRdpPeerPrefix);

  final RxInt peerRdpRevision = 0.obs;
  final RxInt lastConnectRevision = 0.obs;

  static const int stateDisconnected = 0;
  static const int stateConnecting = 1;
  static const int stateConnected = 2;
  static const int stateError = 3;

  // RDP mouse flags
  static const int ptrFlagsMove = 0x0800;
  static const int ptrFlagsDown = 0x8000;
  static const int ptrFlagsButton1 = 0x1000; // left
  static const int ptrFlagsButton2 = 0x2000; // right
  static const int ptrFlagsButton3 = 0x4000; // middle

  final RxBool isActive = false.obs;
  final RxnInt textureId = RxnInt();
  final RxInt connectionState = stateDisconnected.obs;
  final RxString statusMessage = ''.obs;
  final RxInt desktopWidth = 1920.obs;
  final RxInt desktopHeight = 1080.obs;
  final Rxn<RdpProfile> activeProfile = Rxn<RdpProfile>();
  final RxString viewStyle = 'adaptive'.obs;
  final RxList<RdpProfile> savedProfiles = <RdpProfile>[].obs;

  // Cursor state pushed from native FreeRDP
  final RxDouble cursorX = 0.0.obs;
  final RxDouble cursorY = 0.0.obs;
  final RxBool cursorVisible = true.obs;
  void Function(int width, int height)? onDesktopResizedCallback;
  void Function(int mode, int w, int h, int hotX, int hotY, Uint8List? rgba)?
      onPointerUpdatedCallback;
  void Function(int x, int y)? onPointerPositionCallback;

  Future<void> loadProfiles() async {
    try {
      final raw = await bind.mainGetLocalOption(key: _profilesLocalOptionKey);
      if (raw.isEmpty) {
        savedProfiles.clear();
        return;
      }
      final list = jsonDecode(raw) as List<dynamic>;
      savedProfiles.assignAll(
        list
            .whereType<Map>()
            .map((m) => RdpProfile.fromJson(Map<String, dynamic>.from(m))),
      );
    } catch (e) {
      debugPrint('RdpManager.loadProfiles error: $e');
    }
  }

  Future<void> saveProfile(RdpProfile profile) async {
    final idx = savedProfiles.indexWhere((p) => p.id == profile.id);
    if (idx >= 0) {
      savedProfiles.removeAt(idx);
    }
    savedProfiles.insert(0, profile);
    await _persistProfiles();
    peerRdpRevision.value++;
  }

  Future<void> deleteProfile(String id) async {
    savedProfiles.removeWhere((p) => p.id == id);
    await _persistProfiles();
    peerRdpRevision.value++;
  }

  Future<void> toggleFavorite(String id) async {
    final idx = savedProfiles.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final p = savedProfiles[idx];
    savedProfiles[idx] = p.copyWith(isFavorite: !p.isFavorite);
    await _persistProfiles();
    peerRdpRevision.value++;
  }

  RdpProfile? findSavedProfileByPeerId(String peerId) {
    if (!isPureRdpPeerId(peerId)) return null;
    final rawId = peerId.substring(pureRdpPeerPrefix.length);
    for (final p in savedProfiles) {
      if (p.id == rawId) return p;
    }
    return null;
  }

  RdpProfile? findSavedProfileByInput(String rawInput) {
    final q = rawInput.trim().toLowerCase();
    if (q.isEmpty) return null;
    for (final p in savedProfiles) {
      if (p.addressDisplay.toLowerCase() == q ||
          p.host.toLowerCase() == q ||
          '${p.host}:${p.port}'.toLowerCase() == q ||
          (p.useDnsTxt && 'txt:${p.host}'.toLowerCase() == q) ||
          (p.useDnsTxt && 'rdptxt://${p.host}'.toLowerCase() == q) ||
          p.displayTitle.toLowerCase() == q) {
        return p;
      }
    }
    return null;
  }

  /// True when [s] uses an HTTP 302/301 redirect or HTTP(S) endpoint resolver.
  static bool is302Address(String s) {
    final lower = s.trim().toLowerCase();
    return lower.startsWith('302:') ||
        lower.startsWith('302：') ||
        lower.startsWith('302/') ||
        lower.startsWith('301:') ||
        lower.startsWith('301：') ||
        lower.startsWith('301/') ||
        lower.startsWith('rdp302://') ||
        lower.startsWith('http://') ||
        lower.startsWith('https://');
  }

  static (String, int)? _parseHostPortFromText(String raw, int defaultPort) {
    var s = raw.trim().replaceAll('"', '').replaceAll("'", '').trim();
    if (s.isEmpty) return null;
    if (s.contains('://')) {
      final uri = Uri.tryParse(s);
      if (uri != null && uri.host.isNotEmpty && uri.host != '0.0.0.0') {
        return (uri.host, uri.hasPort && uri.port > 0 ? uri.port : defaultPort);
      }
      return null;
    }
    // Strip any path/query suffix (e.g. 1.2.3.4:3389/foo)
    final slashIdx = s.indexOf('/');
    if (slashIdx > 0) {
      s = s.substring(0, slashIdx).trim();
    }
    if (s.startsWith('[')) {
      final end = s.indexOf(']');
      if (end > 1) {
        final host = s.substring(1, end);
        int port = defaultPort;
        if (end + 2 < s.length && s[end + 1] == ':') {
          final p = int.tryParse(s.substring(end + 2));
          if (p != null && p > 0 && p <= 65535) port = p;
        }
        return (host, port);
      }
      return null;
    }
    final colonIdx = s.lastIndexOf(':');
    if (colonIdx > 0 && colonIdx + 1 < s.length) {
      final h = s.substring(0, colonIdx).trim();
      final p = int.tryParse(s.substring(colonIdx + 1).trim());
      if (h.isNotEmpty && h != '0.0.0.0' && p != null && p > 0 && p <= 65535) {
        return (h, p);
      }
    }
    if (s.contains('.') && !s.contains(' ') && s != '0.0.0.0') {
      return (s, defaultPort);
    }
    return null;
  }

  static Future<(String, int)?> _tryResolve302Uri(
    Uri uri, {
    String? hostHeader,
    required int defaultPort,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..badCertificateCallback = (_, __, ___) => true;
    try {
      final req = await client.getUrl(uri);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, 'RustDesk-RDP/1.4');
      if (hostHeader != null && hostHeader.isNotEmpty) {
        req.headers.set(HttpHeaders.hostHeader, hostHeader);
      }
      final resp = await req.close().timeout(const Duration(seconds: 8));

      // Detect ISP DPI interception (3xx -> 0.0.0.0 or 403 Forbidden)
      if (resp.statusCode == 403) {
        return null;
      }
      if (resp.statusCode >= 300 && resp.statusCode < 400) {
        final loc = resp.headers.value(HttpHeaders.locationHeader);
        if (loc != null && loc.trim().isNotEmpty) {
          if (loc.contains('0.0.0.0')) {
            return null;
          }
          final parsed = _parseHostPortFromText(loc, defaultPort);
          if (parsed != null) return parsed;
        }
      }

      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 5));
      final trimmed = body.trim();
      if (trimmed.isNotEmpty) {
        if (trimmed.startsWith('{')) {
          try {
            final obj = jsonDecode(trimmed);
            if (obj is Map) {
              for (final key in [
                'address',
                'addr',
                'endpoint',
                'data',
                'url',
                'target',
              ]) {
                final v = obj[key];
                if (v is String && v.trim().isNotEmpty) {
                  final parsed = _parseHostPortFromText(v, defaultPort);
                  if (parsed != null) return parsed;
                }
              }
              final h = (obj['ip'] ?? obj['host'])?.toString().trim() ?? '';
              if (h.isNotEmpty && h != '0.0.0.0') {
                final p = int.tryParse('${obj['port'] ?? ''}') ?? defaultPort;
                return (h, p > 0 && p <= 65535 ? p : defaultPort);
              }
            }
          } catch (_) {}
        }
        for (final line in trimmed.split(RegExp(r'\r?\n'))) {
          final parsed = _parseHostPortFromText(line, defaultPort);
          if (parsed != null) return parsed;
        }
      }
    } catch (e) {
      debugPrint('_tryResolve302Uri($uri, host=$hostHeader) failed: $e');
    } finally {
      client.close(force: true);
    }
    return null;
  }

  /// Try direct request first; if blocked by ISP SNI/Host DPI, resolve DNS and
  /// connect directly to the IP with a `Host:` header (no TLS SNI extension),
  /// matching RustDesk's `send_302_request` anti-SNI bypass.
  static Future<(String, int)?> _tryResolve302WithAntiSni(
    Uri uri, {
    required int defaultPort,
  }) async {
    final direct = await _tryResolve302Uri(uri, defaultPort: defaultPort);
    if (direct != null) return direct;

    final host = uri.host;
    if (host.isEmpty || InternetAddress.tryParse(host) != null) {
      return null;
    }
    try {
      final addrs = await InternetAddress.lookup(host)
          .timeout(const Duration(seconds: 5));
      final hostHeader = uri.hasPort ? '$host:${uri.port}' : host;
      for (final ip in addrs) {
        final ipUri = uri.replace(host: ip.address);
        final res = await _tryResolve302Uri(
          ipUri,
          hostHeader: hostHeader,
          defaultPort: defaultPort,
        );
        if (res != null) return res;
      }
    } catch (e) {
      debugPrint('_tryResolve302WithAntiSni lookup($host) failed: $e');
    }
    return null;
  }

  /// Resolve a `302:` / `301:` / `http://` / `https://` address to `(host, port)`,
  /// matching RustDesk's `fetch_302_address` behavior (HTTP 3xx `Location` header,
  /// JSON/plain-text body, anti-SNI direct-IP bypass, and https/http scheme fallback).
  static Future<(String, int)?> resolve302HostPort(
    String raw, {
    int defaultPort = 3389,
  }) async {
    // 1. Prefer RustDesk's native Rust `fetch_302_address` via FFI (exact same
    //    reqwest + anti-SNI direct-IP bypass + multi-hop 302 logic used by Rdesk).
    try {
      var rustInput = raw.trim();
      if (rustInput.toLowerCase().startsWith('rdp302://')) {
        rustInput = '302:${rustInput.substring(9).trim()}';
      }
      final rustAddr = (await bind.mainResolve302Address(url: rustInput)).trim();
      if (rustAddr.isNotEmpty) {
        final parsed = _parseHostPortFromText(rustAddr, defaultPort);
        if (parsed != null) return parsed;
      }
    } catch (e) {
      debugPrint('mainResolve302Address($raw) error: $e');
    }

    var s = raw.trim();
    final lower = s.toLowerCase();
    for (final prefix in [
      'rdp302://',
      '302:',
      '302：',
      '302/',
      '301:',
      '301：',
      '301/',
    ]) {
      if (lower.startsWith(prefix)) {
        s = s.substring(prefix.length).trim();
        break;
      }
    }
    if (s.isEmpty) return null;

    final candidates = <String>[];
    if (s.toLowerCase().startsWith('https://')) {
      candidates.add(s);
      candidates.add('http://${s.substring(8)}');
    } else if (s.toLowerCase().startsWith('http://')) {
      candidates.add(s);
      candidates.add('https://${s.substring(7)}');
    } else {
      candidates.add('https://$s');
      candidates.add('http://$s');
    }

    for (final urlStr in candidates) {
      final uri = Uri.tryParse(urlStr);
      if (uri == null) continue;
      final res =
          await _tryResolve302WithAntiSni(uri, defaultPort: defaultPort);
      if (res != null) return res;
    }
    return null;
  }

  /// True when [peerId] is a RustDesk ID (9-digit, 10-digit, or custom ID)
  /// rather than a direct IP/domain/txt:/302:/avi: address.
  static bool isRustDeskIdPeer(String peerId) {
    final s = peerId.trim();
    if (s.isEmpty || isPureRdpPeerId(s)) return false;
    final lower = s.toLowerCase();
    if (lower.startsWith('txt:') ||
        lower.startsWith('txt：') ||
        lower.startsWith('dns:') ||
        lower.startsWith('avi:') ||
        lower.startsWith('302:') ||
        lower.startsWith('302：') ||
        lower.startsWith('301:') ||
        lower.startsWith('rdp://') ||
        lower.startsWith('rdptxt://') ||
        lower.startsWith('rdpavi://') ||
        lower.startsWith('rdp302://') ||
        lower.startsWith('http://') ||
        lower.startsWith('https://')) {
      return false;
    }
    if (s.contains('.') || s.contains(':')) return false;
    return true;
  }

  /// Derive default (host, port, useDnsTxt, useAviTunnel) directly from a peerId
  /// so RDK and RDP share a single address/port without duplicate config.
  static ({String host, int port, bool useDnsTxt, bool useAviTunnel})
      deriveEndpointFromPeerId(String peerId) {
    final raw = peerId.trim();
    if (isRustDeskIdPeer(raw)) {
      return (host: '', port: 3389, useDnsTxt: false, useAviTunnel: false);
    }
    var work = raw;
    bool useAvi = false;
    bool useTxt = false;
    final lower0 = work.toLowerCase();
    if (lower0.startsWith('avi:')) {
      useAvi = true;
      work = work.substring(4).trim();
    }
    final lower1 = work.toLowerCase();
    if (lower1.startsWith('txt:') || lower1.startsWith('txt：')) {
      useTxt = true;
      work = work.substring(4).trim();
    } else if (lower1.startsWith('dns:')) {
      useTxt = true;
      work = work.substring(4).trim();
    }
    String host = work;
    int port = useAvi ? 21120 : 21118;
    if (!useTxt && !is302Address(work)) {
      if (work.startsWith('[')) {
        final end = work.indexOf(']');
        if (end > 1 && end + 2 < work.length && work[end + 1] == ':') {
          final p = int.tryParse(work.substring(end + 2));
          if (p != null && p > 0 && p <= 65535) {
            host = work.substring(1, end);
            port = p;
          }
        }
      } else {
        final idx = work.lastIndexOf(':');
        if (idx > 0 && idx + 1 < work.length) {
          final p = int.tryParse(work.substring(idx + 1));
          if (p != null && p > 0 && p <= 65535) {
            host = work.substring(0, idx);
            port = p;
          }
        }
      }
    }
    return (host: host, port: port, useDnsTxt: useTxt, useAviTunnel: useAvi);
  }

  bool hasCustomPeerRdpAddress(String peerId) {
    if (peerId.trim().isEmpty || isPureRdpPeerId(peerId)) return false;
    return bind.mainGetPeerOptionSync(id: peerId, key: 'rdp_host').trim().isNotEmpty;
  }

  bool hasPeerRdpConfig(String peerId) {
    if (peerId.trim().isEmpty || isPureRdpPeerId(peerId)) return false;
    final host = bind.mainGetPeerOptionSync(id: peerId, key: 'rdp_host').trim();
    if (host.isNotEmpty) return true;
    final user = bind.mainGetPeerOptionSync(id: peerId, key: 'rdp_username').trim();
    return user.isNotEmpty;
  }

  /// Remembered default connection mode for a dual-config peer:
  /// `'rdk'` | `'rdp'` | `''` (ask every time).
  String getPeerPreferredMode(String peerId) {
    if (peerId.trim().isEmpty || isPureRdpPeerId(peerId)) return '';
    final v = bind
        .mainGetPeerOptionSync(id: peerId, key: 'preferred_connect_mode')
        .trim()
        .toLowerCase();
    return (v == 'rdk' || v == 'rdp') ? v : '';
  }

  Future<void> setPeerPreferredMode(String peerId, String mode) async {
    if (peerId.trim().isEmpty || isPureRdpPeerId(peerId)) return;
    final normalized = (mode == 'rdk' || mode == 'rdp') ? mode : '';
    await bind.mainSetPeerOption(
        id: peerId, key: 'preferred_connect_mode', value: normalized);
    peerRdpRevision.value++;
  }

  Future<void> saveLastConnectMeta({
    required String mode, // 'rdp' | 'rustdesk' | 'dual'
    required String targetId,
    required String displayAddress,
  }) async {
    final raw = jsonEncode({
      'mode': mode,
      'targetId': targetId,
      'displayAddress': displayAddress,
    });
    await bind.mainSetLocalOption(key: _lastConnectMetaKey, value: raw);
    lastConnectRevision.value++;
  }

  Future<Map<String, String>?> loadLastConnectMeta() async {
    try {
      final raw = await bind.mainGetLocalOption(key: _lastConnectMetaKey);
      if (raw.isEmpty) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return {
        'mode': (map['mode'] ?? '').toString(),
        'targetId': (map['targetId'] ?? '').toString(),
        'displayAddress': (map['displayAddress'] ?? '').toString(),
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> _persistProfiles() async {
    final raw = jsonEncode(savedProfiles.map((e) => e.toJson()).toList());
    await bind.mainSetLocalOption(key: _profilesLocalOptionKey, value: raw);
  }

  Future<RdpProfile> loadPeerRdpProfile(String peerId, {String defaultName = ''}) async {
    final portStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_port');
    final username = await bind.mainGetPeerOption(id: peerId, key: 'rdp_username');
    final password = await bind.mainGetPeerOption(id: peerId, key: 'rdp_password');
    final domain = await bind.mainGetPeerOption(id: peerId, key: 'rdp_domain');
    final useDnsTxtStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_use_dns_txt');
    final useAviStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_use_avi');
    final innerPortStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_inner_port');
    final resMode = await bind.mainGetPeerOption(id: peerId, key: 'rdp_res_mode');
    final customW = await bind.mainGetPeerOption(id: peerId, key: 'rdp_custom_w');
    final customH = await bind.mainGetPeerOption(id: peerId, key: 'rdp_custom_h');
    final dpiStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_dpi_scale');
    final gfxStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_graphics_mode');
    final ignoreCertStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_ignore_cert');
    final enableMicStr = await bind.mainGetPeerOption(id: peerId, key: 'rdp_enable_mic');

    final savedHost =
        (await bind.mainGetPeerOption(id: peerId, key: 'rdp_host')).trim();
    final derived = deriveEndpointFromPeerId(peerId);
    final useCustomAddr = savedHost.isNotEmpty;

    final host = useCustomAddr ? savedHost : derived.host;
    final port = useCustomAddr
        ? (int.tryParse(portStr) ?? 3389)
        : derived.port;
    final useDnsTxt = useCustomAddr ? (useDnsTxtStr == 'Y') : derived.useDnsTxt;
    final useAviTunnel =
        useCustomAddr ? (useAviStr == 'Y') : derived.useAviTunnel;

    return RdpProfile(
      id: 'peer:$peerId',
      name: defaultName.isNotEmpty ? defaultName : peerId,
      host: host,
      port: port,
      username: username,
      password: password,
      domain: domain,
      useDnsTxt: useDnsTxt,
      useAviTunnel: useAviTunnel,
      rdpInnerPort: int.tryParse(innerPortStr) ?? 3389,
      resolutionMode: resMode.isNotEmpty ? resMode : 'auto',
      customWidth: int.tryParse(customW) ?? 1920,
      customHeight: int.tryParse(customH) ?? 1080,
      dpiScale: int.tryParse(dpiStr) ?? 200,
      graphicsMode: int.tryParse(gfxStr) ?? 0,
      ignoreCert: ignoreCertStr != 'N',
      enableMic: enableMicStr == 'Y',
    );
  }

  Future<void> savePeerRdpProfile(
    String peerId,
    RdpProfile p, {
    bool customAddress = false,
  }) async {
    await bind.mainSetPeerOption(
        id: peerId, key: 'rdp_host', value: customAddress ? p.host : '');
    await bind.mainSetPeerOption(
        id: peerId, key: 'rdp_port', value: customAddress ? '${p.port}' : '');
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_username', value: p.username);
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_password', value: p.password);
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_domain', value: p.domain);
    await bind.mainSetPeerOption(
        id: peerId,
        key: 'rdp_use_dns_txt',
        value: (customAddress && p.useDnsTxt) ? 'Y' : 'N');
    await bind.mainSetPeerOption(
        id: peerId,
        key: 'rdp_use_avi',
        value: (customAddress && p.useAviTunnel) ? 'Y' : 'N');
    await bind.mainSetPeerOption(
        id: peerId, key: 'rdp_inner_port', value: '${p.rdpInnerPort}');
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_res_mode', value: p.resolutionMode);
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_custom_w', value: '${p.customWidth}');
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_custom_h', value: '${p.customHeight}');
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_dpi_scale', value: '${p.dpiScale}');
    await bind.mainSetPeerOption(id: peerId, key: 'rdp_graphics_mode', value: '${p.graphicsMode}');
    await bind.mainSetPeerOption(
        id: peerId, key: 'rdp_ignore_cert', value: p.ignoreCert ? 'Y' : 'N');
    await bind.mainSetPeerOption(
        id: peerId, key: 'rdp_enable_mic', value: p.enableMic ? 'Y' : 'N');
    peerRdpRevision.value++;
  }

  Future<bool> requestMicPermission() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('requestMicPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> connect(
    RdpProfile profile, {
    required int screenPhysW,
    required int screenPhysH,
    bool isRetry = false,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    final (w, h) = profile.resolveTargetSize(screenPhysW, screenPhysH);
    activeProfile.value = profile;
    desktopWidth.value = w;
    desktopHeight.value = h;
    cursorX.value = w / 2.0;
    cursorY.value = h / 2.0;
    connectionState.value = stateConnecting;
    statusMessage.value =
        profile.useDnsTxt ? '正在解析 ${profile.host}...' : '正在连接 ${profile.host}:${profile.port}...';
    isActive.value = true;

    try {
      final sw = Stopwatch()..start();
      debugPrint(
          '[RDP_PERF] stage=METHOD_CHANNEL_CONNECT_START host=${profile.host} port=${profile.port} size=${w}x$h dpi=${profile.dpiScale} gfx=${profile.graphicsMode} nla=${profile.nlaEnabled} isRetry=$isRetry');
      final res = await _channel.invokeMethod<Map>('connect', {
        'host': profile.host,
        'port': profile.port,
        'username': profile.username,
        'password': profile.password,
        'domain': profile.domain,
        'useDnsTxt': profile.useDnsTxt,
        'useAviTunnel': profile.useAviTunnel,
        'rdpInnerPort': profile.rdpInnerPort,
        'width': w,
        'height': h,
        'dpiScale': profile.dpiScale,
        'graphicsMode': profile.graphicsMode,
        'bandwidthProfile': 0,
        'clipboardSync': true,
        'audioCapture': profile.enableMic,
        'nlaEnabled': profile.nlaEnabled,
        'ignoreCert': profile.ignoreCert,
        'isRetry': isRetry,
      });
      debugPrint(
          '[RDP_PERF] stage=METHOD_CHANNEL_CONNECT_RETURNED dt_ms=${sw.elapsedMilliseconds} ok=${res != null && res['textureId'] != null}');
      if (res != null && res['textureId'] != null) {
        textureId.value = (res['textureId'] as num).toInt();
        return true;
      }
      return false;
    } catch (e) {
      statusMessage.value = '连接初始化失败: $e';
      connectionState.value = stateError;
      return false;
    }
  }

  final RxBool showQualityMonitor = false.obs;
  Timer? _statsTimer;
  QualityMonitorModel? _boundQualityMonitor;

  final Map<int, Completer<void>> _portForwardReadyCompleters = {};

  Completer<void> registerPortForwardWaiter(int localPort) {
    final c = Completer<void>();
    _portForwardReadyCompleters[localPort] = c;
    return c;
  }

  void unregisterPortForwardWaiter(int localPort) {
    _portForwardReadyCompleters.remove(localPort);
  }

  void notifyPortForwardReady(int localPort) {
    final c = _portForwardReadyCompleters.remove(localPort);
    if (c != null && !c.isCompleted) {
      c.complete();
    }
  }

  void setShowQualityMonitor(bool show, QualityMonitorModel qm) {
    showQualityMonitor.value = show;
    _boundQualityMonitor = qm;
    qm.setShow(show);
    _statsTimer?.cancel();
    _statsTimer = null;
    if (!show || !isActive.value) return;

    Future<void> poll() async {
      if (!isActive.value || !showQualityMonitor.value) return;
      try {
        final raw = await _channel.invokeMethod<Map>('getStats');
        if (raw == null || !isActive.value || !showQualityMonitor.value) return;
        final fps = (raw['fps'] as num?)?.toInt() ?? 0;
        final rxBps = (raw['rxBytesPerSec'] as num?)?.toInt() ?? 0;
        final rttMs = (raw['rttMs'] as num?)?.toInt() ?? -1;

        final String speedStr;
        if (rxBps >= 1048576) {
          speedStr = '${(rxBps / 1048576.0).toStringAsFixed(2)}MB/s';
        } else {
          speedStr = '${(rxBps / 1024.0).toStringAsFixed(0)}KB/s';
        }
        final bitrateKbps = (rxBps * 8 ~/ 1000).toString();
        final delayStr = rttMs >= 0 ? '$rttMs' : null;

        final p = activeProfile.value;
        final gfx = p?.graphicsMode ?? 0;
        final codecStr = gfx == 0
            ? 'AVC444'
            : (gfx == 1 ? 'AVC420' : 'RFX/GFX');
        final chromaStr = gfx == 0 ? '4:4:4' : (gfx == 1 ? '4:2:0' : 'RGB');
        final transportStr = (p?.useAviTunnel ?? false)
            ? 'RDP AVI (${desktopWidth.value}x${desktopHeight.value})'
            : 'RDP Direct (${desktopWidth.value}x${desktopHeight.value})';

        qm.updateRdpStatus(
          speed: speedStr,
          fps: '$fps',
          delay: delayStr,
          bitrate: bitrateKbps,
          codec: codecStr,
          chroma: chromaStr,
          transport: transportStr,
        );
      } catch (_) {}
    }

    poll();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) => poll());
  }

  Future<void> disconnect() async {
    _statsTimer?.cancel();
    _statsTimer = null;
    showQualityMonitor.value = false;
    _boundQualityMonitor?.setShow(false);
    _boundQualityMonitor = null;
    isActive.value = false;
    textureId.value = null;
    connectionState.value = stateDisconnected;
    statusMessage.value = '';
    activeProfile.value = null;
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _channel.invokeMethod('disconnect');
      } catch (_) {}
    }
  }

  Future<void> updateResolution(
    int width,
    int height, {
    int? dpiScale,
    bool manual = false,
  }) async {
    if (!isActive.value || kIsWeb || !Platform.isAndroid) return;
    var tw = width;
    var th = height;
    if (th > 2560) {
      final ratio = 2560.0 / th;
      tw = (tw * ratio).round();
      th = 2560;
    }
    final w = (tw.clamp(640, 4096) ~/ 4) * 4;
    final h = (th.clamp(480, 2560) ~/ 4) * 4;
    final dpi = (dpiScale ?? activeProfile.value?.dpiScale ?? 200).clamp(100, 500);
    if (activeProfile.value != null) {
      activeProfile.value = activeProfile.value!.copyWith(
        dpiScale: dpi,
        resolutionMode: manual ? 'custom' : null,
        customWidth: manual ? w : null,
        customHeight: manual ? h : null,
      );
    }
    desktopWidth.value = w;
    desktopHeight.value = h;
    onDesktopResizedCallback?.call(w, h);
    try {
      await _channel.invokeMethod('updateResolution', {
        'width': w,
        'height': h,
        'dpiScale': dpi,
      });
    } catch (_) {}
  }

  void sendMouseEvent(int flags, int x, int y) {
    if (!isActive.value || kIsWeb || !Platform.isAndroid) return;
    final cx = x.clamp(0, (desktopWidth.value - 1).clamp(0, 4096));
    final cy = y.clamp(0, (desktopHeight.value - 1).clamp(0, 2560));
    cursorX.value = cx.toDouble();
    cursorY.value = cy.toDouble();
    _channel.invokeMethod('sendMouseEvent', {
      'flags': flags,
      'x': cx,
      'y': cy,
    });
  }

  void sendWheelEvent(bool horizontal, int steps, int x, int y) {
    if (!isActive.value || steps == 0 || kIsWeb || !Platform.isAndroid) return;
    final cx = x.clamp(0, (desktopWidth.value - 1).clamp(0, 4096));
    final cy = y.clamp(0, (desktopHeight.value - 1).clamp(0, 2560));
    _channel.invokeMethod('sendWheelEvent', {
      'horizontal': horizontal,
      'steps': steps,
      'x': cx,
      'y': cy,
    });
  }

  void sendKeyEvent(bool down, int scanCode, {bool extended = false}) {
    if (!isActive.value || kIsWeb || !Platform.isAndroid) return;
    _channel.invokeMethod('sendKeyEvent', {
      'down': down,
      'scanCode': scanCode,
      'extended': extended,
    });
  }

  void sendUnicodeEvent(bool down, int unicodeChar) {
    if (!isActive.value || kIsWeb || !Platform.isAndroid) return;
    _channel.invokeMethod('sendUnicodeEvent', {
      'down': down,
      'unicodeChar': unicodeChar,
    });
  }

  void sendUnicodeText(String text) {
    if (!isActive.value || text.isEmpty) return;
    for (final rune in text.runes) {
      if (rune <= 0xFFFF) {
        sendUnicodeEvent(true, rune);
        sendUnicodeEvent(false, rune);
      }
    }
  }

  void sendClipboardText(String text) {
    if (!isActive.value || kIsWeb || !Platform.isAndroid) return;
    _channel.invokeMethod('sendClipboardText', {'text': text});
  }

  void sendVkKey(String name, {bool? down, bool? press}) {
    if (!isActive.value) return;
    final sc = vkToScanCode(name);
    if (sc != null) {
      if (press == true || down == null) {
        sendKeyEvent(true, sc.code, extended: sc.extended);
        sendKeyEvent(false, sc.code, extended: sc.extended);
      } else {
        sendKeyEvent(down, sc.code, extended: sc.extended);
      }
    } else if (name.length == 1) {
      final codeUnit = name.codeUnitAt(0);
      if (press == true || down == null) {
        sendUnicodeEvent(true, codeUnit);
        sendUnicodeEvent(false, codeUnit);
      } else {
        sendUnicodeEvent(down, codeUnit);
      }
    }
  }

  void sendPhysicalKeyEvent(KeyEvent e) {
    if (!isActive.value) return;
    final isDown = e is KeyDownEvent || e is KeyRepeatEvent;
    final sc = logicalKeyToScanCode(e.logicalKey);
    if (sc != null) {
      sendKeyEvent(isDown, sc.code, extended: sc.extended);
      return;
    }
    final ch = e.character;
    if (isDown && ch != null && ch.isNotEmpty) {
      sendUnicodeText(ch);
    }
  }

  void sendRawPhysicalKeyEvent(RawKeyEvent e) {
    if (!isActive.value) return;
    final isDown = e is RawKeyDownEvent;
    final sc = logicalKeyToScanCode(e.logicalKey);
    if (sc != null) {
      sendKeyEvent(isDown, sc.code, extended: sc.extended);
      return;
    }
    final ch = e.character;
    if (isDown && ch != null && ch.isNotEmpty) {
      sendUnicodeText(ch);
    }
  }

  static RdpScanCode? logicalKeyToScanCode(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.escape) return const RdpScanCode(0x01);
    if (key == LogicalKeyboardKey.digit1) return const RdpScanCode(0x02);
    if (key == LogicalKeyboardKey.digit2) return const RdpScanCode(0x03);
    if (key == LogicalKeyboardKey.digit3) return const RdpScanCode(0x04);
    if (key == LogicalKeyboardKey.digit4) return const RdpScanCode(0x05);
    if (key == LogicalKeyboardKey.digit5) return const RdpScanCode(0x06);
    if (key == LogicalKeyboardKey.digit6) return const RdpScanCode(0x07);
    if (key == LogicalKeyboardKey.digit7) return const RdpScanCode(0x08);
    if (key == LogicalKeyboardKey.digit8) return const RdpScanCode(0x09);
    if (key == LogicalKeyboardKey.digit9) return const RdpScanCode(0x0A);
    if (key == LogicalKeyboardKey.digit0) return const RdpScanCode(0x0B);
    if (key == LogicalKeyboardKey.minus) return const RdpScanCode(0x0C);
    if (key == LogicalKeyboardKey.equal) return const RdpScanCode(0x0D);
    if (key == LogicalKeyboardKey.backspace) return const RdpScanCode(0x0E);
    if (key == LogicalKeyboardKey.tab) return const RdpScanCode(0x0F);
    if (key == LogicalKeyboardKey.keyQ) return const RdpScanCode(0x10);
    if (key == LogicalKeyboardKey.keyW) return const RdpScanCode(0x11);
    if (key == LogicalKeyboardKey.keyE) return const RdpScanCode(0x12);
    if (key == LogicalKeyboardKey.keyR) return const RdpScanCode(0x13);
    if (key == LogicalKeyboardKey.keyT) return const RdpScanCode(0x14);
    if (key == LogicalKeyboardKey.keyY) return const RdpScanCode(0x15);
    if (key == LogicalKeyboardKey.keyU) return const RdpScanCode(0x16);
    if (key == LogicalKeyboardKey.keyI) return const RdpScanCode(0x17);
    if (key == LogicalKeyboardKey.keyO) return const RdpScanCode(0x18);
    if (key == LogicalKeyboardKey.keyP) return const RdpScanCode(0x19);
    if (key == LogicalKeyboardKey.bracketLeft) return const RdpScanCode(0x1A);
    if (key == LogicalKeyboardKey.bracketRight) return const RdpScanCode(0x1B);
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      return RdpScanCode(0x1C, key == LogicalKeyboardKey.numpadEnter);
    }
    if (key == LogicalKeyboardKey.controlLeft) return const RdpScanCode(0x1D);
    if (key == LogicalKeyboardKey.controlRight) return const RdpScanCode(0x1D, true);
    if (key == LogicalKeyboardKey.keyA) return const RdpScanCode(0x1E);
    if (key == LogicalKeyboardKey.keyS) return const RdpScanCode(0x1F);
    if (key == LogicalKeyboardKey.keyD) return const RdpScanCode(0x20);
    if (key == LogicalKeyboardKey.keyF) return const RdpScanCode(0x21);
    if (key == LogicalKeyboardKey.keyG) return const RdpScanCode(0x22);
    if (key == LogicalKeyboardKey.keyH) return const RdpScanCode(0x23);
    if (key == LogicalKeyboardKey.keyJ) return const RdpScanCode(0x24);
    if (key == LogicalKeyboardKey.keyK) return const RdpScanCode(0x25);
    if (key == LogicalKeyboardKey.keyL) return const RdpScanCode(0x26);
    if (key == LogicalKeyboardKey.semicolon) return const RdpScanCode(0x27);
    if (key == LogicalKeyboardKey.quoteSingle) return const RdpScanCode(0x28);
    if (key == LogicalKeyboardKey.backquote) return const RdpScanCode(0x29);
    if (key == LogicalKeyboardKey.shiftLeft) return const RdpScanCode(0x2A);
    if (key == LogicalKeyboardKey.backslash) return const RdpScanCode(0x2B);
    if (key == LogicalKeyboardKey.keyZ) return const RdpScanCode(0x2C);
    if (key == LogicalKeyboardKey.keyX) return const RdpScanCode(0x2D);
    if (key == LogicalKeyboardKey.keyC) return const RdpScanCode(0x2E);
    if (key == LogicalKeyboardKey.keyV) return const RdpScanCode(0x2F);
    if (key == LogicalKeyboardKey.keyB) return const RdpScanCode(0x30);
    if (key == LogicalKeyboardKey.keyN) return const RdpScanCode(0x31);
    if (key == LogicalKeyboardKey.keyM) return const RdpScanCode(0x32);
    if (key == LogicalKeyboardKey.comma) return const RdpScanCode(0x33);
    if (key == LogicalKeyboardKey.period) return const RdpScanCode(0x34);
    if (key == LogicalKeyboardKey.slash) return const RdpScanCode(0x35);
    if (key == LogicalKeyboardKey.shiftRight) return const RdpScanCode(0x36);
    if (key == LogicalKeyboardKey.altLeft) return const RdpScanCode(0x38);
    if (key == LogicalKeyboardKey.altRight) return const RdpScanCode(0x38, true);
    if (key == LogicalKeyboardKey.space) return const RdpScanCode(0x39);
    if (key == LogicalKeyboardKey.capsLock) return const RdpScanCode(0x3A);
    if (key == LogicalKeyboardKey.f1) return const RdpScanCode(0x3B);
    if (key == LogicalKeyboardKey.f2) return const RdpScanCode(0x3C);
    if (key == LogicalKeyboardKey.f3) return const RdpScanCode(0x3D);
    if (key == LogicalKeyboardKey.f4) return const RdpScanCode(0x3E);
    if (key == LogicalKeyboardKey.f5) return const RdpScanCode(0x3F);
    if (key == LogicalKeyboardKey.f6) return const RdpScanCode(0x40);
    if (key == LogicalKeyboardKey.f7) return const RdpScanCode(0x41);
    if (key == LogicalKeyboardKey.f8) return const RdpScanCode(0x42);
    if (key == LogicalKeyboardKey.f9) return const RdpScanCode(0x43);
    if (key == LogicalKeyboardKey.f10) return const RdpScanCode(0x44);
    if (key == LogicalKeyboardKey.f11) return const RdpScanCode(0x57);
    if (key == LogicalKeyboardKey.f12) return const RdpScanCode(0x58);
    if (key == LogicalKeyboardKey.home) return const RdpScanCode(0x47, true);
    if (key == LogicalKeyboardKey.arrowUp) return const RdpScanCode(0x48, true);
    if (key == LogicalKeyboardKey.pageUp) return const RdpScanCode(0x49, true);
    if (key == LogicalKeyboardKey.arrowLeft) return const RdpScanCode(0x4B, true);
    if (key == LogicalKeyboardKey.arrowRight) return const RdpScanCode(0x4D, true);
    if (key == LogicalKeyboardKey.end) return const RdpScanCode(0x4F, true);
    if (key == LogicalKeyboardKey.arrowDown) return const RdpScanCode(0x50, true);
    if (key == LogicalKeyboardKey.pageDown) return const RdpScanCode(0x51, true);
    if (key == LogicalKeyboardKey.insert) return const RdpScanCode(0x52, true);
    if (key == LogicalKeyboardKey.delete) return const RdpScanCode(0x53, true);
    if (key == LogicalKeyboardKey.metaLeft || key == LogicalKeyboardKey.superKey) {
      return const RdpScanCode(0x5B, true);
    }
    if (key == LogicalKeyboardKey.metaRight) return const RdpScanCode(0x5C, true);
    if (key == LogicalKeyboardKey.contextMenu) return const RdpScanCode(0x5D, true);
    // Fallback by keyLabel for single ASCII letters/digits
    final label = key.keyLabel.toUpperCase();
    if (label.length == 1) {
      return _vkScanMap['VK_$label'];
    }
    return null;
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onStateChanged':
        final args = call.arguments as Map?;
        final state = (args?['state'] as num?)?.toInt() ?? stateDisconnected;
        final msg = (args?['message'] as String?) ?? '';
        // Update statusMessage BEFORE connectionState so GetX `ever(connectionState)`
        // listeners (e.g. FIRST_FRAME_TIMEOUT auto-retry) see the new error message.
        statusMessage.value = msg;
        connectionState.value = state;
        break;
      case 'onDesktopResized':
        final args = call.arguments as Map?;
        final w = (args?['width'] as num?)?.toInt() ?? 0;
        final h = (args?['height'] as num?)?.toInt() ?? 0;
        if (w > 0 && h > 0) {
          desktopWidth.value = w;
          desktopHeight.value = h;
          onDesktopResizedCallback?.call(w, h);
        }
        break;
      case 'onPointerUpdated':
        final args = call.arguments as Map?;
        final mode = (args?['mode'] as num?)?.toInt() ?? 1;
        final w = (args?['width'] as num?)?.toInt() ?? 0;
        final h = (args?['height'] as num?)?.toInt() ?? 0;
        final hotX = (args?['hotX'] as num?)?.toInt() ?? 0;
        final hotY = (args?['hotY'] as num?)?.toInt() ?? 0;
        final rgba = args?['rgba'] as Uint8List?;
        cursorVisible.value = mode != 2;
        onPointerUpdatedCallback?.call(mode, w, h, hotX, hotY, rgba);
        break;
      case 'onPointerPosition':
        final args = call.arguments as Map?;
        final x = (args?['x'] as num?)?.toInt() ?? 0;
        final y = (args?['y'] as num?)?.toInt() ?? 0;
        cursorX.value = x.toDouble();
        cursorY.value = y.toDouble();
        onPointerPositionCallback?.call(x, y);
        break;
      case 'onRemoteClipboardText':
        final args = call.arguments as Map?;
        final text = (args?['text'] as String?) ?? '';
        if (text.isNotEmpty) {
          Clipboard.setData(ClipboardData(text: text));
        }
        break;
    }
    return null;
  }

  static RdpScanCode? vkToScanCode(String name) {
    final k = name.toUpperCase();
    return _vkScanMap[k];
  }

  static const Map<String, RdpScanCode> _vkScanMap = {
    'VK_ESCAPE': RdpScanCode(0x01),
    'VK_1': RdpScanCode(0x02),
    'VK_2': RdpScanCode(0x03),
    'VK_3': RdpScanCode(0x04),
    'VK_4': RdpScanCode(0x05),
    'VK_5': RdpScanCode(0x06),
    'VK_6': RdpScanCode(0x07),
    'VK_7': RdpScanCode(0x08),
    'VK_8': RdpScanCode(0x09),
    'VK_9': RdpScanCode(0x0A),
    'VK_0': RdpScanCode(0x0B),
    'VK_OEM_MINUS': RdpScanCode(0x0C),
    'VK_OEM_PLUS': RdpScanCode(0x0D),
    'VK_BACK': RdpScanCode(0x0E),
    'VK_TAB': RdpScanCode(0x0F),
    'VK_Q': RdpScanCode(0x10),
    'VK_W': RdpScanCode(0x11),
    'VK_E': RdpScanCode(0x12),
    'VK_R': RdpScanCode(0x13),
    'VK_T': RdpScanCode(0x14),
    'VK_Y': RdpScanCode(0x15),
    'VK_U': RdpScanCode(0x16),
    'VK_I': RdpScanCode(0x17),
    'VK_O': RdpScanCode(0x18),
    'VK_P': RdpScanCode(0x19),
    'VK_OEM_4': RdpScanCode(0x1A),
    'VK_OEM_6': RdpScanCode(0x1B),
    'VK_RETURN': RdpScanCode(0x1C),
    'VK_ENTER': RdpScanCode(0x1C),
    'VK_CONTROL': RdpScanCode(0x1D),
    'VK_LCONTROL': RdpScanCode(0x1D),
    'VK_RCONTROL': RdpScanCode(0x1D, true),
    'VK_A': RdpScanCode(0x1E),
    'VK_S': RdpScanCode(0x1F),
    'VK_D': RdpScanCode(0x20),
    'VK_F': RdpScanCode(0x21),
    'VK_G': RdpScanCode(0x22),
    'VK_H': RdpScanCode(0x23),
    'VK_J': RdpScanCode(0x24),
    'VK_K': RdpScanCode(0x25),
    'VK_L': RdpScanCode(0x26),
    'VK_OEM_1': RdpScanCode(0x27),
    'VK_OEM_7': RdpScanCode(0x28),
    'VK_OEM_3': RdpScanCode(0x29),
    'VK_SHIFT': RdpScanCode(0x2A),
    'VK_LSHIFT': RdpScanCode(0x2A),
    'VK_RSHIFT': RdpScanCode(0x36),
    'VK_OEM_5': RdpScanCode(0x2B),
    'VK_Z': RdpScanCode(0x2C),
    'VK_X': RdpScanCode(0x2D),
    'VK_C': RdpScanCode(0x2E),
    'VK_V': RdpScanCode(0x2F),
    'VK_B': RdpScanCode(0x30),
    'VK_N': RdpScanCode(0x31),
    'VK_M': RdpScanCode(0x32),
    'VK_OEM_COMMA': RdpScanCode(0x33),
    'VK_OEM_PERIOD': RdpScanCode(0x34),
    'VK_OEM_2': RdpScanCode(0x35),
    'VK_MENU': RdpScanCode(0x38),
    'VK_ALT': RdpScanCode(0x38),
    'VK_LMENU': RdpScanCode(0x38),
    'VK_RMENU': RdpScanCode(0x38, true),
    'VK_SPACE': RdpScanCode(0x39),
    'VK_CAPITAL': RdpScanCode(0x3A),
    'VK_F1': RdpScanCode(0x3B),
    'VK_F2': RdpScanCode(0x3C),
    'VK_F3': RdpScanCode(0x3D),
    'VK_F4': RdpScanCode(0x3E),
    'VK_F5': RdpScanCode(0x3F),
    'VK_F6': RdpScanCode(0x40),
    'VK_F7': RdpScanCode(0x41),
    'VK_F8': RdpScanCode(0x42),
    'VK_F9': RdpScanCode(0x43),
    'VK_F10': RdpScanCode(0x44),
    'VK_F11': RdpScanCode(0x57),
    'VK_F12': RdpScanCode(0x58),
    'VK_SNAPSHOT': RdpScanCode(0x37, true),
    'VK_HOME': RdpScanCode(0x47, true),
    'VK_UP': RdpScanCode(0x48, true),
    'VK_PRIOR': RdpScanCode(0x49, true),
    'VK_LEFT': RdpScanCode(0x4B, true),
    'VK_RIGHT': RdpScanCode(0x4D, true),
    'VK_END': RdpScanCode(0x4F, true),
    'VK_DOWN': RdpScanCode(0x50, true),
    'VK_NEXT': RdpScanCode(0x51, true),
    'VK_INSERT': RdpScanCode(0x52, true),
    'VK_DELETE': RdpScanCode(0x53, true),
    'VK_LWIN': RdpScanCode(0x5B, true),
    'VK_RWIN': RdpScanCode(0x5C, true),
    'VK_WIN': RdpScanCode(0x5B, true),
    'VK_APPS': RdpScanCode(0x5D, true),
  };
}
