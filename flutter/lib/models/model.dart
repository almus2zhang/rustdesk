import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bot_toast/bot_toast.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/cm_file_model.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/group_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/printer_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/user_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/models/desktop_render_texture.dart';
import 'package:flutter_hbb/models/terminal_model.dart';
import 'package:flutter_hbb/plugin/event.dart';
import 'package:flutter_hbb/plugin/manager.dart';
import 'package:flutter_hbb/plugin/widgets/desc_ui.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/http_service.dart' as http;
import 'package:tuple/tuple.dart';
import 'package:image/image.dart' as img2;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';
import 'package:window_manager/window_manager.dart';
import 'package:file_picker/file_picker.dart';
import 'package:vector_math/vector_math.dart' show Vector2;

import '../common.dart';
import '../mobile/rdp/rdp_manager.dart';
import '../utils/image.dart' as img;
import '../common/widgets/dialog.dart';
import 'input_model.dart';
import 'platform_model.dart';
import 'package:flutter_hbb/utils/scale.dart';

import 'package:flutter_hbb/generated_bridge.dart'
    if (dart.library.html) 'package:flutter_hbb/web/bridge.dart';
import 'package:flutter_hbb/native/custom_cursor.dart'
    if (dart.library.html) 'package:flutter_hbb/web/custom_cursor.dart';

typedef HandleMsgBox = Function(Map<String, dynamic> evt, String id);
typedef ReconnectHandle = Function(OverlayDialogManager, SessionID, bool);
final _constSessionId = Uuid().v4obj();

class CachedPeerData {
  Map<String, dynamic> updatePrivacyMode = {};
  Map<String, dynamic> peerInfo = {};
  List<Map<String, dynamic>> cursorDataList = [];
  Map<String, dynamic> lastCursorId = {};
  Map<String, bool> permissions = {};

  bool secure = false;
  bool direct = false;
  String streamType = '';

  CachedPeerData();

  @override
  String toString() {
    return jsonEncode({
      'updatePrivacyMode': updatePrivacyMode,
      'peerInfo': peerInfo,
      'cursorDataList': cursorDataList,
      'lastCursorId': lastCursorId,
      'permissions': permissions,
      'secure': secure,
      'direct': direct,
      'streamType': streamType,
    });
  }

  static CachedPeerData? fromString(String s) {
    try {
      final map = jsonDecode(s);
      final data = CachedPeerData();
      data.updatePrivacyMode = map['updatePrivacyMode'];
      data.peerInfo = map['peerInfo'];
      for (final cursorData in map['cursorDataList']) {
        data.cursorDataList.add(cursorData);
      }
      data.lastCursorId = map['lastCursorId'];
      map['permissions'].forEach((key, value) {
        data.permissions[key] = value;
      });
      data.secure = map['secure'];
      data.direct = map['direct'];
      data.streamType = map['streamType'];
      return data;
    } catch (e) {
      debugPrint('Failed to parse CachedPeerData: $e');
      return null;
    }
  }
}

class FfiModel with ChangeNotifier {
  CachedPeerData cachedPeerData = CachedPeerData();
  PeerInfo _pi = PeerInfo();
  Rect? _rect;

  var _inputBlocked = false;
  final _permissions = <String, bool>{};
  bool? _secure;
  bool? _direct;
  bool _touchMode = false;
  late VirtualMouseMode virtualMouseMode;
  Timer? _timer;
  var _reconnects = 1;
  DateTime? _offlineReconnectStartTime;
  bool _viewOnly = false;
  bool _showMyCursor = false;
  WeakReference<FFI> parent;
  late final SessionID sessionId;

  RxBool waitForImageDialogShow = true.obs;
  Timer? waitForImageTimer;
  RxBool waitForFirstImage = true.obs;
  bool isRefreshing = false;
  RxBool isDirectSurface = false.obs;
  int? _pendingFollowDisplay;

  Timer? timerScreenshot;

  Rect? get rect => _rect;
  bool get isOriginalResolutionSet =>
      _pi.tryGetDisplayIfNotAllDisplay()?.isOriginalResolutionSet ?? false;
  bool get isVirtualDisplayResolution =>
      _pi.tryGetDisplayIfNotAllDisplay()?.isVirtualDisplayResolution ?? false;
  bool get isOriginalResolution =>
      _pi.tryGetDisplayIfNotAllDisplay()?.isOriginalResolution ?? false;

  Map<String, bool> get permissions => _permissions;
  setPermissions(Map<String, bool> permissions) {
    _permissions.clear();
    _permissions.addAll(permissions);
  }

  bool? get secure => _secure;

  bool? get direct => _direct;

  PeerInfo get pi => _pi;

  bool get inputBlocked => _inputBlocked;

  bool get touchMode => _touchMode;
  set touchMode(bool value) {
    _touchMode = value;
    bind.mainSetLocalOption(key: kOptionTouchMode, value: value ? 'Y' : '');
    notifyListeners();
  }

  bool get isPeerAndroid => _pi.platform == kPeerPlatformAndroid;
  bool get isPeerMobile => isPeerAndroid;

  bool get isPeerLinux => _pi.platform == kPeerPlatformLinux;

  bool get viewOnly => _viewOnly;
  bool get showMyCursor => _showMyCursor;

  set inputBlocked(v) {
    _inputBlocked = v;
  }

  FfiModel(this.parent) {
    clear();
    sessionId = parent.target!.sessionId;
    cachedPeerData.permissions = _permissions;
    virtualMouseMode = VirtualMouseMode(this);
  }

  Rect? globalDisplaysRect() => _getDisplaysRect(_pi.displays, true);
  Rect? displaysRect() => _getDisplaysRect(_pi.getCurDisplays(), false);
  Rect? _getDisplaysRect(List<Display> displays, bool useDisplayScale) {
    if (displays.isEmpty) {
      return null;
    }
    if (isPeerLinux) {
      useDisplayScale = true;
    }
    int scale(int len, double s) {
      if (useDisplayScale) {
        return len.toDouble() ~/ s;
      } else {
        return len;
      }
    }

    double l = displays[0].x;
    double t = displays[0].y;
    double r = displays[0].x + scale(displays[0].width, displays[0].scale);
    double b = displays[0].y + scale(displays[0].height, displays[0].scale);
    for (var display in displays.sublist(1)) {
      l = min(l, display.x);
      t = min(t, display.y);
      r = max(r, display.x + scale(display.width, display.scale));
      b = max(b, display.y + scale(display.height, display.scale));
    }
    return Rect.fromLTRB(l, t, r, b);
  }

  final RxString touchPanMode = 'scroll'.obs;
  final RxString touchZoomMode = 'canvas'.obs;
  final RxBool showTouchPanInToolbar = false.obs;
  final RxBool showTouchZoomInToolbar = false.obs;
  final RxBool leftAnchorZone = true.obs;
  final RxDouble anchorZoneBottom = 80.0.obs;
  final RxDouble anchorZoneHeight = 100.0.obs;
  final RxDouble anchorZoneWidth = 100.0.obs;
  final RxBool isAdjustingAnchorZone = false.obs;
  final RxBool rightQuickDotEnabled = true.obs;
  final RxDouble rightQuickDotRight = (-1.0).obs;
  final RxDouble rightQuickDotBottom = (-1.0).obs;
  final RxDouble anchorScrollSpeed = 0.7.obs;
  final RxBool showBottomAppDock = false.obs;
  final RxList<String> dockAppOrder = <String>[].obs;

  void loadAnchorZoneOptions() {
    final b = bind.mainGetLocalOption(key: 'anchor_zone_bottom');
    if (b.isNotEmpty) {
      anchorZoneBottom.value = double.tryParse(b) ?? 80.0;
    } else {
      anchorZoneBottom.value = 80.0;
    }

    final h = bind.mainGetLocalOption(key: 'anchor_zone_height');
    if (h.isNotEmpty) {
      anchorZoneHeight.value = double.tryParse(h) ?? 100.0;
    } else {
      anchorZoneHeight.value = 100.0;
    }

    final w = bind.mainGetLocalOption(key: 'anchor_zone_width');
    if (w.isNotEmpty) {
      anchorZoneWidth.value = double.tryParse(w) ?? 100.0;
    } else {
      anchorZoneWidth.value = 100.0;
    }

    final qd = bind.mainGetLocalOption(key: 'right_quick_dot_enabled');
    rightQuickDotEnabled.value = qd.isEmpty ? true : qd != 'N';
    final qdr = bind.mainGetLocalOption(key: 'right_quick_dot_right');
    rightQuickDotRight.value =
        qdr.isNotEmpty ? (double.tryParse(qdr) ?? -1.0) : -1.0;
    final qdb = bind.mainGetLocalOption(key: 'right_quick_dot_bottom');
    rightQuickDotBottom.value =
        qdb.isNotEmpty ? (double.tryParse(qdb) ?? -1.0) : -1.0;

    final sp = bind.mainGetLocalOption(key: 'anchor_scroll_speed');
    anchorScrollSpeed.value = sp.isNotEmpty
        ? (double.tryParse(sp) ?? 0.7).clamp(0.3, 2.0)
        : 0.7;

    final dock = bind.mainGetLocalOption(key: 'show_bottom_app_dock');
    showBottomAppDock.value = dock == 'Y';

    final dockOrderRaw = bind.mainGetLocalOption(key: 'dock_app_order');
    if (dockOrderRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(dockOrderRaw);
        if (decoded is List) {
          dockAppOrder.assignAll(decoded.map((e) => e.toString()));
        }
      } catch (_) {}
    }
  }

  void saveDockAppOrder(List<String> order) {
    dockAppOrder.assignAll(order);
    bind.mainSetLocalOption(
        key: 'dock_app_order', value: jsonEncode(order));
  }

  void toggleBottomAppDock() {
    showBottomAppDock.value = !showBottomAppDock.value;
    bind.mainSetLocalOption(
        key: 'show_bottom_app_dock',
        value: showBottomAppDock.value ? 'Y' : 'N');
    notifyListeners();
  }

  void setAnchorScrollSpeed(double v) {
    final clamped = double.parse(v.clamp(0.3, 2.0).toStringAsFixed(1));
    anchorScrollSpeed.value = clamped;
    bind.mainSetLocalOption(
        key: 'anchor_scroll_speed', value: clamped.toStringAsFixed(1));
  }

  void toggleRightQuickDot() {
    rightQuickDotEnabled.value = !rightQuickDotEnabled.value;
    bind.mainSetLocalOption(
        key: 'right_quick_dot_enabled',
        value: rightQuickDotEnabled.value ? 'Y' : 'N');
    notifyListeners();
  }

  void saveRightQuickDotPos(double rightOffset, double bottomOffset) {
    rightQuickDotRight.value = rightOffset;
    rightQuickDotBottom.value = bottomOffset;
    bind.mainSetLocalOption(
        key: 'right_quick_dot_right', value: rightOffset.toStringAsFixed(1));
    bind.mainSetLocalOption(
        key: 'right_quick_dot_bottom', value: bottomOffset.toStringAsFixed(1));
  }

  void resetRightQuickDotPos() {
    rightQuickDotRight.value = -1.0;
    rightQuickDotBottom.value = -1.0;
    bind.mainSetLocalOption(key: 'right_quick_dot_right', value: '-1.0');
    bind.mainSetLocalOption(key: 'right_quick_dot_bottom', value: '-1.0');
    notifyListeners();
  }

  void saveAnchorZoneOptions() {
    bind.mainSetLocalOption(
        key: 'anchor_zone_bottom',
        value: anchorZoneBottom.value.toStringAsFixed(1));
    bind.mainSetLocalOption(
        key: 'anchor_zone_height',
        value: anchorZoneHeight.value.toStringAsFixed(1));
    bind.mainSetLocalOption(
        key: 'anchor_zone_width',
        value: anchorZoneWidth.value.toStringAsFixed(1));
    notifyListeners();
  }

  void resetAnchorZoneOptions() {
    anchorZoneBottom.value = 80.0;
    anchorZoneHeight.value = 100.0;
    anchorZoneWidth.value = 100.0;
    saveAnchorZoneOptions();
  }

  void toggleLeftAnchorZone() {
    leftAnchorZone.value = !leftAnchorZone.value;
    bind.mainSetLocalOption(
        key: 'left_anchor_zone', value: leftAnchorZone.value ? 'Y' : 'N');
    notifyListeners();
  }

  void toggleShowTouchPanInToolbar() {
    showTouchPanInToolbar.value = !showTouchPanInToolbar.value;
    bind.mainSetLocalOption(
        key: 'show_touch_pan_in_toolbar',
        value: showTouchPanInToolbar.value ? 'Y' : 'N');
    notifyListeners();
  }

  void toggleShowTouchZoomInToolbar() {
    showTouchZoomInToolbar.value = !showTouchZoomInToolbar.value;
    bind.mainSetLocalOption(
        key: 'show_touch_zoom_in_toolbar',
        value: showTouchZoomInToolbar.value ? 'Y' : 'N');
    notifyListeners();
  }

  void toggleTouchPanMode() {
    touchPanMode.value = touchPanMode.value == 'scroll' ? 'select' : 'scroll';
    bind.mainSetLocalOption(key: 'touch_pan_mode', value: touchPanMode.value);
    notifyListeners();
  }

  void toggleTouchZoomMode() {
    touchZoomMode.value = touchZoomMode.value == 'canvas' ? 'remote' : 'canvas';
    bind.mainSetLocalOption(key: 'touch_zoom_mode', value: touchZoomMode.value);
    notifyListeners();
  }

  toggleTouchMode() {
    if (!isPeerAndroid) {
      _touchMode = !_touchMode;
      notifyListeners();
    }
  }

  updatePermission(Map<String, dynamic> evt, String id) {
    // Track previous keyboard permission to detect revocation.
    final hadKeyboardPerm = _permissions['keyboard'] != false;

    evt.forEach((k, v) {
      if (k == 'name' || k.isEmpty) return;
      _permissions[k] = v == 'true';
    });
    // Only inited at remote page
    if (parent.target?.connType == ConnType.defaultConn) {
      KeyboardEnabledState.find(id).value = _permissions['keyboard'] != false;
    }

    // If keyboard permission was revoked while relative mouse mode is active,
    // forcefully disable relative mouse mode to prevent the user from being trapped.
    final hasKeyboardPerm = _permissions['keyboard'] != false;
    if (hadKeyboardPerm && !hasKeyboardPerm) {
      final inputModel = parent.target?.inputModel;
      if (inputModel != null && inputModel.relativeMouseMode.value) {
        inputModel.setRelativeMouseMode(false);
        showToast(translate('rel-mouse-permission-lost-tip'));
      }
    }

    debugPrint('updatePermission: $_permissions');
    notifyListeners();
  }

  bool get keyboard => _permissions['keyboard'] != false;

  clear() {
    _pi = PeerInfo();
    _secure = null;
    _direct = null;
    _inputBlocked = false;
    _timer?.cancel();
    _timer = null;
    clearPermissions();
    waitForImageTimer?.cancel();
    timerScreenshot?.cancel();
    if (isDirectSurface.value) {
      isDirectSurface.value = false;
      parent.target?.invokeMethod("stop_direct_surface");
    }
  }

  setConnectionType(
      String peerId, bool secure, bool direct, String streamType) {
    cachedPeerData.secure = secure;
    cachedPeerData.direct = direct;
    cachedPeerData.streamType = streamType;
    _secure = secure;
    _direct = direct;
    try {
      var connectionType = ConnectionTypeState.find(peerId);
      connectionType.setSecure(secure);
      connectionType.setDirect(direct);
      connectionType.setStreamType(streamType);
    } catch (e) {
      //
    }
  }

  Widget? getConnectionImageText() {
    if (secure == null || direct == null) {
      return null;
    } else {
      final icon =
          '${secure == true ? 'secure' : 'insecure'}${direct == true ? '' : '_relay'}';
      final iconWidget =
          SvgPicture.asset('assets/$icon.svg', width: 48, height: 48);
      String connectionText =
          getConnectionText(secure!, direct!, cachedPeerData.streamType);
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          iconWidget,
          SizedBox(height: 4),
          Text(
            connectionText,
            style: TextStyle(fontSize: 12),
            textAlign: TextAlign.center,
          ),
        ],
      );
    }
  }

  clearPermissions() {
    _inputBlocked = false;
    _permissions.clear();
  }

  handleCachedPeerData(CachedPeerData data, String peerId) async {
    handleMsgBox({
      'type': 'success',
      'title': 'Successful',
      'text': kMsgboxTextWaitingForImage,
      'link': '',
    }, sessionId, peerId);
    updatePrivacyMode(data.updatePrivacyMode, sessionId, peerId);
    setConnectionType(peerId, data.secure, data.direct, data.streamType);
    await handlePeerInfo(data.peerInfo, peerId, true);
    for (final element in data.cursorDataList) {
      updateLastCursorId(element);
      await handleCursorData(element);
    }
    if (data.lastCursorId.isNotEmpty) {
      updateLastCursorId(data.lastCursorId);
      handleCursorId(data.lastCursorId);
    }
  }

  // todo: why called by two position
  StreamEventHandler startEventListener(SessionID sessionId, String peerId) {
    return (evt) async {
      var name = evt['name'];
      if (name == 'msgbox') {
        handleMsgBox(evt, sessionId, peerId);
      } else if (name == 'toast') {
        handleToast(evt, sessionId, peerId);
      } else if (name == 'set_multiple_windows_session') {
        handleMultipleWindowsSession(evt, sessionId, peerId);
      } else if (name == 'peer_info') {
        handlePeerInfo(evt, peerId, false);
      } else if (name == 'sync_peer_info') {
        handleSyncPeerInfo(evt, sessionId, peerId);
      } else if (name == 'sync_platform_additions') {
        handlePlatformAdditions(evt, sessionId, peerId);
      } else if (name == 'connection_ready') {
        setConnectionType(peerId, evt['secure'] == 'true',
            evt['direct'] == 'true', evt['stream_type'] ?? '');
      } else if (name == 'switch_display') {
        // switch display is kept for backward compatibility
        handleSwitchDisplay(evt, sessionId, peerId);
      } else if (name == 'cursor_data') {
        updateLastCursorId(evt);
        await handleCursorData(evt);
      } else if (name == 'cursor_id') {
        updateLastCursorId(evt);
        handleCursorId(evt);
      } else if (name == 'cursor_position') {
        await parent.target?.cursorModel.updateCursorPosition(evt, peerId);
      } else if (name == 'clipboard') {
        Clipboard.setData(ClipboardData(text: evt['content']));
      } else if (name == 'permission') {
        updatePermission(evt, peerId);
      } else if (name == 'chat_client_mode') {
        parent.target?.chatModel
            .receive(ChatModel.clientModeID, evt['text'] ?? '');
      } else if (name == 'chat_server_mode') {
        parent.target?.chatModel
            .receive(int.parse(evt['id'] as String), evt['text'] ?? '');
      } else if (name == 'terminal_response') {
        parent.target?.routeTerminalResponse(evt);
      } else if (name == 'file_dir') {
        parent.target?.fileModel.receiveFileDir(evt);
      } else if (name == 'empty_dirs') {
        parent.target?.fileModel.receiveEmptyDirs(evt);
      } else if (name == 'job_progress') {
        parent.target?.fileModel.jobController.tryUpdateJobProgress(evt);
      } else if (name == 'job_done') {
        bool? refresh =
            await parent.target?.fileModel.jobController.jobDone(evt);
            final pushedId = int.tryParse('${evt['id'] ?? ''}');
            if (pushedId != null) {
              final pushedName =
                  parent.target?.fileModel.pushedDownloadJobs.remove(pushedId);
              if (pushedName != null) {
                final destDir = isAndroid
                    ? '/storage/emulated/0/Download/RustDesk'
                    : ['${await bind.mainGetHomeDir()}', 'Download', 'RustDesk']
                        .join(Platform.pathSeparator);
                parent.target?.fileModel.lastPushedFilePath.value =
                    '$destDir${Platform.pathSeparator}$pushedName';
              }
            }
        if (refresh == true) {
          // many job done for delete directory
          // todo: refresh may not work when confirm delete local directory
          parent.target?.fileModel.refreshAll();
        }
      } else if (name == 'job_error') {
        parent.target?.fileModel.handleJobError(evt);
      } else if (name == 'override_file_confirm') {
        parent.target?.fileModel.postOverrideFileConfirm(evt);
      } else if (name == 'load_last_job') {
        parent.target?.fileModel.jobController.loadLastJob(evt);
      } else if (name == 'update_folder_files') {
        parent.target?.fileModel.jobController.updateFolderFiles(evt);
      } else if (name == 'add_connection') {
        parent.target?.serverModel.addConnection(evt);
      } else if (name == 'on_client_remove') {
        parent.target?.serverModel.onClientRemove(evt);
      } else if (name == 'update_quality_status') {
        parent.target?.qualityMonitorModel.updateQualityStatus(evt);
      } else if (name == 'update_block_input_state') {
        updateBlockInputState(evt, peerId);
      } else if (name == 'update_privacy_mode') {
        updatePrivacyMode(evt, sessionId, peerId);
      } else if (name == 'show_elevation') {
        final show = evt['show'].toString() == 'true';
        parent.target?.serverModel.setShowElevation(show);
      } else if (name == 'cancel_msgbox') {
        cancelMsgBox(evt, sessionId);
      } else if (name == 'switch_back') {
        final peer_id = evt['peer_id'].toString();
        await bind.sessionSwitchSides(sessionId: sessionId);
        closeConnection(id: peer_id);
      } else if (name == 'portable_service_running') {
        _handlePortableServiceRunning(peerId, evt);
      } else if (name == 'on_url_scheme_received') {
        // currently comes from "_url" ipc of mac and dbus of linux
        onUrlSchemeReceived(evt);
      } else if (name == 'on_voice_call_waiting') {
        // Waiting for the response from the peer.
        parent.target?.chatModel.onVoiceCallWaiting();
      } else if (name == 'on_voice_call_started') {
        // Voice call is connected.
        parent.target?.chatModel.onVoiceCallStarted();
      } else if (name == 'on_voice_call_closed') {
        // Voice call is closed with reason.
        final reason = evt['reason'].toString();
        parent.target?.chatModel.onVoiceCallClosed(reason);
      } else if (name == 'on_voice_call_incoming') {
        // Voice call is requested by the peer.
        parent.target?.chatModel.onVoiceCallIncoming();
      } else if (name == 'update_voice_call_state') {
        parent.target?.serverModel.updateVoiceCallState(evt);
      } else if (name == 'fingerprint') {
        FingerprintState.find(peerId).value = evt['fingerprint'] ?? '';
      } else if (name == 'plugin_manager') {
        pluginManager.handleEvent(evt);
      } else if (name == 'plugin_event') {
        handlePluginEvent(evt,
            (Map<String, dynamic> e) => handleMsgBox(e, sessionId, peerId));
      } else if (name == 'plugin_reload') {
        handleReloading(evt);
      } else if (name == 'plugin_option') {
        handleOption(evt);
      } else if (name == "sync_peer_hash_password_to_personal_ab") {
        if (desktopType == DesktopType.main || isWeb || isMobile) {
          final id = evt['id'];
          final hash = evt['hash'];
          if (id != null && hash != null) {
            gFFI.abModel
                .changePersonalHashPassword(id.toString(), hash.toString());
          }
        }
      } else if (name == "cm_file_transfer_log") {
        if (isDesktop) {
          gFFI.cmFileModel.onFileTransferLog(evt);
        }
      } else if (name == 'sync_peer_option') {
        _handleSyncPeerOption(evt, peerId);
      } else if (name == 'follow_current_display') {
        handleFollowCurrentDisplay(evt, sessionId, peerId);
      } else if (name == 'use_texture_render') {
        _handleUseTextureRender(evt, sessionId, peerId);
      } else if (name == "selected_files") {
        if (isWeb) {
          parent.target?.fileModel.onSelectedFiles(evt);
        }
      } else if (name == "send_emptry_dirs") {
        if (isWeb) {
          parent.target?.fileModel.sendEmptyDirs(evt);
        }
      } else if (name == "record_status") {
        if (desktopType == DesktopType.remote ||
            desktopType == DesktopType.viewCamera ||
            isMobile) {
          parent.target?.recordingModel.updateStatus(evt['start'] == 'true');
        }
      } else if (name == "printer_request") {
        _handlePrinterRequest(evt, sessionId, peerId);
      } else if (name == 'screenshot') {
        _handleScreenshot(evt, sessionId, peerId);
      } else if (name == 'window_list') {
        _handleWindowList(evt, sessionId, peerId);
      } else if (name == 'window_closed') {
        _handleWindowClosed(sessionId);
      } else if (name == 'exit_relative_mouse_mode') {
        // Handle exit shortcut from rdev grab loop (Ctrl+Alt on Win/Linux, Cmd+G on macOS)
        parent.target?.inputModel.exitRelativeMouseModeWithKeyRelease();
      } else {
        debugPrint('Event is not handled in the fixed branch: $name');
      }
    };
  }

  _handleScreenshot(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    timerScreenshot?.cancel();
    timerScreenshot = null;
    final msg = evt['msg'] ?? '';
    final msgBoxType = 'custom-nook-nocancel-hasclose';
    final msgBoxTitle = 'Take screenshot';
    final dialogManager = parent.target!.dialogManager;
    if (msg.isNotEmpty) {
      msgBox(sessionId, msgBoxType, msgBoxTitle, msg, '', dialogManager);
    } else {
      final msgBoxText = 'screenshot-action-tip';

      close() {
        dialogManager.dismissAll();
      }

      saveAs() {
        close();
        Future.delayed(Duration.zero, () async {
          final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          String? outputFile = await FilePicker.platform.saveFile(
            dialogTitle: '${translate('Save as')}...',
            fileName: 'screenshot_$ts.png',
            allowedExtensions: ['png'],
            type: FileType.custom,
          );
          if (outputFile == null) {
            bind.sessionHandleScreenshot(sessionId: sessionId, action: '2');
          } else {
            final res = await bind.sessionHandleScreenshot(
                sessionId: sessionId, action: '0:$outputFile');
            if (res.isNotEmpty) {
              msgBox(sessionId, 'custom-nook-nocancel-hasclose-error',
                  'Take screenshot', res, '', dialogManager);
            }
          }
        });
      }

      copyToClipboard() {
        bind.sessionHandleScreenshot(sessionId: sessionId, action: '1');
        close();
      }

      cancel() {
        bind.sessionHandleScreenshot(sessionId: sessionId, action: '2');
        close();
      }

      final List<Widget> buttons = [
        dialogButton('${translate('Save as')}...', onPressed: saveAs),
        dialogButton('Copy to clipboard', onPressed: copyToClipboard),
        dialogButton('Cancel', onPressed: cancel),
      ];
      dialogManager.dismissAll();
      dialogManager.show(
        (setState, close, context) => CustomAlertDialog(
          title: null,
          content: SelectionArea(
              child: msgboxContent(msgBoxType, msgBoxTitle, msgBoxText)),
          actions: buttons,
        ),
        tag: '$msgBoxType-$msgBoxTitle-$msgBoxTitle',
      );
    }
  }

  bool _singleAppResyncedOnFirstFrame = false;

  /// A session that starts already in single-app mode inherits the window size
  /// left by the previous session. The selection must be re-sent only after the
  /// first frame: sending it during login races with the host's display
  /// initialisation, which then overrides it (small image, sometimes even a
  /// "remote desktop closed" prompt).
  void _resyncSingleAppOnFirstFrame(SessionID sessionId) {
    void run() {
      if (_singleAppResyncedOnFirstFrame) return;
      final cm = parent.target?.canvasModel;
      if (cm == null || !cm.isSingleAppMode) return;
      final hwnd = cm.currentHwnd;
      if (hwnd == 0) return;
      _singleAppResyncedOnFirstFrame = true;
      // 走和用户手动切换程序完全相同的路径，那条路径是验证有效的。
      cm.switchToApp(hwnd, cm.currentSelectedAppName);
      // The host only reports the window handle, so pull the list to restore
      // this app's own scale and crop once its name is known.
      bind.sessionPeerOption(
        sessionId: sessionId,
        name: 'get_window_list_auto',
        value: '',
      );
      // 兜底：如果两秒后画面仍然明显比目标尺寸窄（"小窗口"），再补发一次，
      // 避免一次时序问题就让用户必须手动切程序。
      Future.delayed(const Duration(seconds: 2), () {
        final cm2 = parent.target?.canvasModel;
        final img = parent.target?.imageModel.image;
        if (cm2 == null || img == null || img.width <= 0) return;
        if (!cm2.isSingleAppMode || cm2.startMenuOpen || cm2.isSingleAppTempFullScreen) return;
        final targetW = cm2.calculateRemoteWindowTargetSize()['targetW'] ?? 0;
        if (targetW <= 0 || img.width >= targetW - 10) return;
        final hwnd2 = cm2.currentHwnd;
        if (hwnd2 != 0) cm2.switchToApp(hwnd2, cm2.currentSelectedAppName);
      });
    }

    final image = parent.target?.imageModel.image;
    if (image != null && image.width > 0) {
      run();
      return;
    }
    parent.target?.imageModel.addCallbackOnFirstImage((_) => run());
  }

  /// The host only reports the selected window handle, so a session that starts
  /// already in single-app mode does not know which app it shows: it falls back
  /// to the default scale and no crop. Once the window list arrives, look the
  /// handle up and apply that app's saved scale and crop.
  void _restoreSingleAppSelectionFromList(List<dynamic> list) {
    final cm = parent.target?.canvasModel;
    if (cm == null || !cm.isSingleAppMode) return;
    if (cm.currentSelectedAppName.isNotEmpty) return;
    final hwnd = cm.currentHwnd;
    if (hwnd == 0) return;
    for (final item in list) {
      if (item is! Map) continue;
      if ((int.tryParse('${item['hwnd']}') ?? 0) != hwnd) continue;
      final name = item['name']?.toString() ?? '';
      if (name.isEmpty) return;
      cm.switchToApp(hwnd, name);
      return;
    }
  }

  _handleWindowList(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    try {
      final String raw = evt['data'] ?? '[]';
      final List<dynamic> rawList = jsonDecode(raw);
      // 只按可执行文件名排除 RustDesk 自己的窗口。
      // 标题里经常合法地含 "rustdesk"（比如在编辑器里打开本项目目录时，
      // 标题是 "<文件> - rustdesk - <编辑器>"），按标题过滤会把这类程序丢掉。
      final List<dynamic> list = rawList.where((item) {
        final n = (item['name'] ?? '').toString().toLowerCase();
        return !n.startsWith('rustdesk');
      }).toList();

      final current = parent.target?.canvasModel.appWindowList.value ?? [];
      bool isIdentical = current.length == list.length;
      if (isIdentical) {
        for (int i = 0; i < list.length; i++) {
          if (current[i]['hwnd'] != list[i]['hwnd'] ||
              current[i]['title'] != list[i]['title'] ||
              current[i]['is_minimized'] != list[i]['is_minimized']) {
            isIdentical = false;
            break;
          }
        }
      }
      if (!isIdentical) {
        parent.target?.canvasModel.appWindowList.value = list;
      }
      _restoreSingleAppSelectionFromList(list);
      _handleClosedOrReopenedWindows(sessionId, list);
      _updateSelectedAppMinimized(list);
      if (parent.target?.canvasModel.showWindowPickerModal != true) {
        return;
      }
      parent.target?.canvasModel.showWindowPickerModal = false;
      final dialogManager = parent.target?.dialogManager;
      if (dialogManager == null) return;
      dialogManager.dismissByTag('app-window-picker');
      dialogManager.show(
        tag: 'app-window-picker',
        (setState, close, context) {
          return CustomAlertDialog(
            title: Text(translate('Select Remote Window (Single App)')),
            content: Container(
              constraints: const BoxConstraints(maxHeight: 400),
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    leading: const Icon(Icons.fullscreen, color: Colors.blue),
                    title: Text(
                      translate('Full Screen (Exit App Mode)'),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text(translate('Show full remote desktop')),
                    onTap: () async {
                      close();
                      await bind.sessionPeerOption(
                          sessionId: sessionId,
                          name: 'select_window',
                          value: '0');
                      parent.target?.ffiModel.pi
                          .platformAdditions['selected_window'] = 0;
                      parent.target?.canvasModel.isSingleAppMode = false;
                      await bind.sessionPeerOption(
                          sessionId: sessionId,
                          name: 'is_single_app_mode',
                          value: 'N');
                      await parent.target?.canvasModel.updateViewStyle();
                    },
                  ),
                  const Divider(),
                  StatefulBuilder(
                    builder: (context, setSwitchState) {
                      final directMode = bind.mainGetLocalOption(
                              key: 'direct_window_capture') !=
                          'N';
                      return SwitchListTile(
                        dense: true,
                        secondary: const Icon(Icons.crop_free, size: 22),
                        title: Text(
                          translate('Direct Window Capture'),
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          directMode
                              ? '直接捕获目标窗口（独立隔离，可能无法显示中文输入法候选词）'
                              : translate('Crop from desktop coordinates'),
                          style: const TextStyle(fontSize: 11),
                        ),
                        value: directMode,
                        onChanged: (val) async {
                          final newVal = val ? 'Y' : 'N';
                          await bind.mainSetLocalOption(
                              key: 'direct_window_capture', value: newVal);
                          setSwitchState(() {});
                        },
                      );
                    },
                  ),
                  const Divider(),
                  if (list.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(24.0),
                      child: Center(
                        child: Text(
                            translate('No open application windows found')),
                      ),
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: list.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final item = list[index];
                          final title = item['title']?.toString() ?? '';
                          final name = item['name']?.toString() ?? '';
                          final hwnd = item['hwnd']?.toString() ?? '0';
                          final w = item['width']?.toString() ?? '';
                          final h = item['height']?.toString() ?? '';
                          return ListTile(
                            leading: const Icon(Icons.laptop_chromebook),
                            title: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '$name ($w x $h)',
                              style: const TextStyle(fontSize: 12),
                            ),
                            onTap: () async {
                              close();
                              final directMode = parent.target?.canvasModel.isDirectModeEffective(name) ??
                                  (bind.mainGetLocalOption(key: 'direct_window_capture') != 'N');
                              final modeStr = directMode ? 'direct' : 'crop';
                              parent.target?.canvasModel.currentSelectedHwnd =
                                  int.tryParse(hwnd) ?? 0;
                              parent.target?.canvasModel
                                  .currentSelectedAppName = name;
                              parent.target?.canvasModel.loadAppCrop(name);
                              parent.target?.canvasModel
                                  .rememberApp(int.tryParse(hwnd) ?? 0, name);

                              final dims = parent.target?.canvasModel
                                  .calculateRemoteWindowTargetSize();
                              final targetW = dims?['targetW'] ?? 700;
                              final targetH = dims?['targetH'] ?? 1300;

                              await bind.sessionPeerOption(
                                  sessionId: sessionId,
                                  name: 'select_window',
                                  value: '$hwnd:$modeStr:$targetW:$targetH');
                              if (targetW > 0 && targetH > 0) {
                                await bind.sessionPeerOption(
                                    sessionId: sessionId,
                                    name: 'resize_app_window',
                                    value: '$hwnd:$targetW:$targetH');
                              }
                              parent.target?.ffiModel.pi
                                      .platformAdditions['selected_window'] =
                                  int.tryParse(hwnd) ?? hwnd;
                              parent.target?.canvasModel.isSingleAppMode =
                                  (hwnd != '0');
                              if (hwnd != '0') {
                                parent.target?.ffiModel.touchMode = true;
                              }
                              await bind.sessionPeerOption(
                                  sessionId: sessionId,
                                  name: 'is_single_app_mode',
                                  value: (hwnd != '0') ? 'Y' : 'N');
                              await parent.target?.canvasModel
                                  .updateViewStyle(force: true);
                              BotToast.showText(
                                text: localeName.startsWith('zh')
                                    ? '已切换程序: $name'
                                    : 'Switched app: $name',
                              );
                            },
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              dialogButton("Cancel", onPressed: close, isOutline: true),
            ],
          );
        },
      );
    } catch (e) {
      debugPrint('Failed to handle window_list: $e');
    }
  }

  _handleWindowClosed(SessionID sessionId) {
    final cm = parent.target?.canvasModel;
    if (cm == null) return;
    _showAppGridForClosedApp(cm);
  }

  /// 选中的程序退出后不再自动切走或退出单程序模式，而是停留在当前会话，
  /// 在主画面直接弹出大图标程序列表供用户选择。
  void _showAppGridForClosedApp(CanvasModel cm) {
    cm.startMenuOpen = false;
    cm.selectedAppMinimized.value = false;
    cm.selectedAppClosed.value = true;
  }

  /// 记录当前单程序窗口是否已最小化，客户端据此在主画面显示大图标程序列表。
  void _updateSelectedAppMinimized(List<dynamic> list) {
    final cm = parent.target?.canvasModel;
    if (cm == null) return;
    final hwnd = cm.currentHwnd;
    if (!cm.isSingleAppMode || cm.startMenuOpen || hwnd == 0) {
      cm.selectedAppMinimized.value = false;
      return;
    }
    var minimized = false;
    for (final item in list) {
      if (item is Map && (int.tryParse('${item['hwnd']}') ?? 0) == hwnd) {
        final v = item['is_minimized'];
        minimized = v == true || v == 1 || v == 'true';
        break;
      }
    }
    cm.selectedAppMinimized.value = minimized;
  }

  /// 主机没发（或来不及发）window_closed 时，用窗口列表兜底：当前选中的程序
  /// 不见了就显示程序列表。
  void _handleClosedOrReopenedWindows(
      SessionID sessionId, List<dynamic> list) {
    final cm = parent.target?.canvasModel;
    if (cm == null || cm.startMenuOpen || cm.isSingleAppTempFullScreen) return;
    if (cm.isSingleAppMode) {
      final hwnd = cm.currentHwnd;
      if (hwnd == 0) return;
      if (cm.recentlySwitchedApp) return;
      final stillThere = list.any((item) =>
          item is Map && (int.tryParse('${item['hwnd']}') ?? 0) == hwnd);
      if (!stillThere) {
        _showAppGridForClosedApp(cm);
      }
      return;
    }
    if (list.isNotEmpty) {
      cm.tryAutoReopen(list);
    }
  }

  _handlePrinterRequest(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    final id = evt['id'];
    final path = evt['path'];
    final dialogManager = parent.target!.dialogManager;
    dialogManager.show((setState, close, context) {
      PrinterOptions printerOptions = PrinterOptions.load();
      final saveSettings = mainGetLocalBoolOptionSync(kKeyPrinterSave).obs;
      final dontShowAgain = false.obs;
      final Rx<String> selectedPrinterName = printerOptions.printerName.obs;
      final printerNames = printerOptions.printerNames;
      final defaultOrSelectedGroupValue =
          (printerOptions.action == kValuePrinterIncomingJobDismiss
                  ? kValuePrinterIncomingJobDefault
                  : printerOptions.action)
              .obs;

      onRatioChanged(String? value) {
        defaultOrSelectedGroupValue.value =
            value ?? kValuePrinterIncomingJobDefault;
      }

      onSubmit() {
        final printerName = defaultOrSelectedGroupValue.isEmpty
            ? ''
            : selectedPrinterName.value;
        bind.sessionPrinterResponse(
            sessionId: sessionId, id: id, path: path, printerName: printerName);
        if (saveSettings.value || dontShowAgain.value) {
          bind.mainSetLocalOption(key: kKeyPrinterSelected, value: printerName);
          bind.mainSetLocalOption(
              key: kKeyPrinterIncomingJobAction,
              value: defaultOrSelectedGroupValue.value);
        }
        if (dontShowAgain.value) {
          mainSetLocalBoolOption(kKeyPrinterAllowAutoPrint, true);
        }
        close();
      }

      onCancel() {
        if (dontShowAgain.value) {
          bind.mainSetLocalOption(
              key: kKeyPrinterIncomingJobAction,
              value: kValuePrinterIncomingJobDismiss);
        }
        close();
      }

      final printerItemHeight = 30.0;
      final selectionAreaHeight =
          printerItemHeight * min(8.0, max(printerNames.length, 3.0));
      final content = Column(
        children: [
          Text(translate('print-incoming-job-confirm-tip')),
          Row(
            children: [
              Obx(() => Radio<String>(
                  value: kValuePrinterIncomingJobDefault,
                  groupValue: defaultOrSelectedGroupValue.value,
                  onChanged: onRatioChanged)),
              GestureDetector(
                  child: Text(translate('use-the-default-printer-tip')),
                  onTap: () => onRatioChanged(kValuePrinterIncomingJobDefault)),
            ],
          ),
          Column(
            children: [
              Row(children: [
                Obx(() => Radio<String>(
                    value: kValuePrinterIncomingJobSelected,
                    groupValue: defaultOrSelectedGroupValue.value,
                    onChanged: onRatioChanged)),
                GestureDetector(
                    child: Text(translate('use-the-selected-printer-tip')),
                    onTap: () =>
                        onRatioChanged(kValuePrinterIncomingJobSelected)),
              ]),
              SizedBox(
                height: selectionAreaHeight,
                width: 500,
                child: ListView.builder(
                    itemBuilder: (context, index) {
                      return Obx(() => GestureDetector(
                            child: Container(
                              decoration: BoxDecoration(
                                color: selectedPrinterName.value ==
                                        printerNames[index]
                                    ? (defaultOrSelectedGroupValue.value ==
                                            kValuePrinterIncomingJobSelected
                                        ? MyTheme.button
                                        : MyTheme.button.withOpacity(0.5))
                                    : Theme.of(context).cardColor,
                                borderRadius: BorderRadius.all(
                                  Radius.circular(5.0),
                                ),
                              ),
                              key: ValueKey(printerNames[index]),
                              height: printerItemHeight,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Padding(
                                  padding: const EdgeInsets.only(left: 10.0),
                                  child: Text(
                                    printerNames[index],
                                    style: TextStyle(fontSize: 14),
                                  ),
                                ),
                              ),
                            ),
                            onTap: defaultOrSelectedGroupValue.value ==
                                    kValuePrinterIncomingJobSelected
                                ? () {
                                    selectedPrinterName.value =
                                        printerNames[index];
                                  }
                                : null,
                          ));
                    },
                    itemCount: printerNames.length),
              ),
            ],
          ),
          Row(
            children: [
              Obx(() => Checkbox(
                  value: saveSettings.value,
                  onChanged: (value) {
                    if (value != null) {
                      saveSettings.value = value;
                      mainSetLocalBoolOption(kKeyPrinterSave, value);
                    }
                  })),
              GestureDetector(
                  child: Text(translate('save-settings-tip')),
                  onTap: () {
                    saveSettings.value = !saveSettings.value;
                    mainSetLocalBoolOption(kKeyPrinterSave, saveSettings.value);
                  }),
            ],
          ),
          Row(
            children: [
              Obx(() => Checkbox(
                  value: dontShowAgain.value,
                  onChanged: (value) {
                    if (value != null) {
                      dontShowAgain.value = value;
                    }
                  })),
              GestureDetector(
                  child: Text(translate('dont-show-again-tip')),
                  onTap: () {
                    dontShowAgain.value = !dontShowAgain.value;
                  }),
            ],
          ),
        ],
      );
      return CustomAlertDialog(
        title: Text(translate('Incoming Print Job')),
        content: content,
        actions: [
          dialogButton('OK', onPressed: onSubmit),
          dialogButton('Cancel', onPressed: onCancel),
        ],
        onSubmit: onSubmit,
        onCancel: onCancel,
      );
    });
  }

  _handleUseTextureRender(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    parent.target?.imageModel.setUseTextureRender(evt['v'] == 'Y');
    waitForFirstImage.value = true;
    isRefreshing = true;
    showConnectedWaitingForImage(parent.target!.dialogManager, sessionId,
        'success', 'Successful', kMsgboxTextWaitingForImage);
  }

  _handleSyncPeerOption(Map<String, dynamic> evt, String peer) {
    final k = evt['k'];
    final v = evt['v'];
    if (k == kOptionToggleViewOnly) {
      setViewOnly(peer, v as bool);
    } else if (k == 'keyboard_mode') {
      parent.target?.inputModel.updateKeyboardMode();
    } else if (k == 'input_source') {
      stateGlobal.getInputSource(force: true);
    }
  }

  onUrlSchemeReceived(Map<String, dynamic> evt) {
    final url = evt['url'].toString().trim();
    if (url.startsWith(bind.mainUriPrefixSync()) &&
        handleUriLink(uriString: url)) {
      return;
    }
    switch (url) {
      case kUrlActionClose:
        debugPrint("closing all instances");
        Future.microtask(() async {
          await rustDeskWinManager.closeAllSubWindows();
          windowManager.close();
        });
        break;
      default:
        windowOnTop(null);
        break;
    }
  }

  /// Bind the event listener to receive events from the Rust core.
  updateEventListener(SessionID sessionId, String peerId) {
    platformFFI.setEventCallback(startEventListener(sessionId, peerId));
  }

  _handlePortableServiceRunning(String peerId, Map<String, dynamic> evt) {
    final running = evt['running'] == 'true';
    parent.target?.elevationModel.onPortableServiceRunning(running);
  }

  handleAliasChanged(Map<String, dynamic> evt) {
    if (!(isDesktop || isWebDesktop)) return;
    final String peerId = evt['id'];
    final String alias = evt['alias'];
    String label = getDesktopTabLabel(peerId, alias);
    final rxTabLabel = PeerStringOption.find(evt['id'], 'tabLabel');
    if (rxTabLabel.value != label) {
      rxTabLabel.value = label;
    }
  }

  Future<void> updateCurDisplay(SessionID sessionId,
      {updateCursorPos = false}) async {
    final newRect = displaysRect();
    if (newRect == null) {
      return;
    }
    if (newRect != _rect) {
      if (newRect.left != _rect?.left || newRect.top != _rect?.top) {
        parent.target?.cursorModel.updateDisplayOrigin(
            newRect.left, newRect.top,
            updateCursorPos: updateCursorPos);
      }
      _rect = newRect;
      // Await updateViewStyle to ensure view geometry is fully updated before
      // updating pointer lock center. This prevents stale center calculations.
      await parent.target?.canvasModel
          .updateViewStyle(refreshMousePos: updateCursorPos);
      if (!RdpManager.instance.isActive.value) {
        _updateSessionWidthHeight(sessionId);
      }

      // Keep pointer lock center in sync when using relative mouse mode.
      // Note: updatePointerLockCenter is async-safe (handles errors internally),
      // so we fire-and-forget here.
      final inputModel = parent.target?.inputModel;
      if (inputModel != null && inputModel.relativeMouseMode.value) {
        inputModel.updatePointerLockCenter();
      }
    }
  }

  handleSwitchDisplay(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    final display = int.parse(evt['display']);

    if (_pi.currentDisplay != kAllDisplayValue) {
      if (bind.peerGetSessionsCount(
              id: peerId, connType: parent.target!.connType.index) >
          1) {
        if (display != _pi.currentDisplay) {
          return;
        }
      }
      if (!_pi.isSupportMultiUiSession) {
        _pi.currentDisplay = display;
      }
      // If `isSupportMultiUiSession` is true, the switch display message should not be used to update current display.
      // It is only used to update the display info.
    }

    var newDisplay = Display();
    newDisplay.x = double.tryParse(evt['x']) ?? newDisplay.x;
    newDisplay.y = double.tryParse(evt['y']) ?? newDisplay.y;
    newDisplay.width = int.tryParse(evt['width']) ?? newDisplay.width;
    newDisplay.height = int.tryParse(evt['height']) ?? newDisplay.height;
    newDisplay.cursorEmbedded = int.tryParse(evt['cursor_embedded']) == 1;
    newDisplay.originalWidth = int.tryParse(
            evt['original_width'] ?? kInvalidResolutionValue.toString()) ??
        kInvalidResolutionValue;
    newDisplay.originalHeight = int.tryParse(
            evt['original_height'] ?? kInvalidResolutionValue.toString()) ??
        kInvalidResolutionValue;
    newDisplay._scale = _pi.scaleOfDisplay(display);
    _pi.displays[display] = newDisplay;

    if (!_pi.isSupportMultiUiSession || _pi.currentDisplay == display) {
      updateCurDisplay(sessionId);
    }

    if (!_pi.isSupportMultiUiSession) {
      try {
        CurrentDisplayState.find(peerId).value = display;
      } catch (e) {
        //
      }
    }

    if (!_pi.isSupportMultiUiSession || _pi.currentDisplay == display) {
      handleResolutions(peerId, evt['resolutions']);
    }
    parent.target?.canvasModel.clearSwitchingApp();
    notifyListeners();
  }

  cancelMsgBox(Map<String, dynamic> evt, SessionID sessionId) {
    if (parent.target == null) return;
    final dialogManager = parent.target!.dialogManager;
    final tag = '$sessionId-${evt['tag']}';
    dialogManager.dismissByTag(tag);
  }

  handleMultipleWindowsSession(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    if (parent.target == null) return;
    final dialogManager = parent.target!.dialogManager;
    final sessions = evt['windows_sessions'];
    final title = translate('Multiple Windows sessions found');
    final text = translate('Please select the session you want to connect to');
    final type = "";

    showWindowsSessionsDialog(
        type, title, text, dialogManager, sessionId, peerId, sessions);
  }

  /// Handle the message box event based on [evt] and [id].
  handleMsgBox(Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    if (parent.target == null) return;
    final dialogManager = parent.target!.dialogManager;
    final type = evt['type'];
    final title = evt['title'];
    final text = evt['text'];
    final link = evt['link'];

    // Disable relative mouse mode on any error-type message to ensure cursor is released.
    // This includes connection errors, session-ending messages, elevation errors, etc.
    // Safety: releasing pointer lock on errors prevents the user from being stuck.
    if (title == 'Connection Error' ||
        type == 'error' ||
        type == 'restarting' ||
        (type is String && type.contains('error'))) {
      parent.target?.inputModel.setRelativeMouseMode(false);
    }

    if (type == 'port-forward-ready') {
      final port = int.tryParse(text?.toString().trim() ?? '') ?? 0;
      if (port > 0) {
        RdpManager.instance.notifyPortForwardReady(port);
      }
      return;
    }

    if (type == 'connecting-progress') {
      final rawMsg = text?.toString() ?? '';
      if (parent.target?.connType == ConnType.portForward) {
        if (RdpManager.instance.connectionState.value ==
                RdpManager.stateConnecting &&
            rawMsg.isNotEmpty) {
          String formatted = rawMsg;
          if (!rawMsg.startsWith('[')) {
            if (rawMsg.contains('解析')) {
              formatted = '[35%] $rawMsg';
            } else if (rawMsg.contains('竞速') || rawMsg.contains('AVI')) {
              formatted = '[45%] $rawMsg';
            } else {
              formatted = '[50%] $rawMsg';
            }
          }
          RdpManager.instance.statusMessage.value = formatted;
        }
      } else {
        final clean = rawMsg.replaceFirst(RegExp(r'^\[\d+%\]\s*'), '');
        dialogManager.showLoading(
            clean.isNotEmpty ? clean : translate('Connecting...'),
            onCancel: closeConnection);
      }
    } else if (type == 're-input-password') {
      wrongPasswordDialog(sessionId, dialogManager, type, title, text);
    } else if (type == 'input-2fa') {
      enter2FaDialog(sessionId, dialogManager);
    } else if (type == 'input-password') {
      enterPasswordDialog(sessionId, dialogManager);
    } else if (type == 'session-login' || type == 'session-re-login') {
      enterUserLoginDialog(sessionId, dialogManager, 'login_linux_tip', true);
    } else if (type == 'session-login-password') {
      enterUserLoginAndPasswordDialog(
          sessionId, dialogManager, 'login_linux_tip', true);
    } else if (type == 'terminal-admin-login') {
      enterUserLoginDialog(
          sessionId, dialogManager, 'terminal-admin-login-tip', false);
    } else if (type == 'terminal-admin-login-password') {
      enterUserLoginAndPasswordDialog(
          sessionId, dialogManager, 'terminal-admin-login-tip', false);
    } else if (type == 'restarting') {
      showMsgBox(sessionId, type, title, text, link, false, dialogManager,
          hasCancel: false);
    } else if (type == 'wait-remote-accept-nook') {
      showWaitAcceptDialog(sessionId, type, title, text, dialogManager);
    } else if (type == 'on-uac' || type == 'on-foreground-elevated') {
      showOnBlockDialog(sessionId, type, title, text, dialogManager);
    } else if (type == 'wait-uac') {
      showWaitUacDialog(sessionId, dialogManager, type);
    } else if (type == 'elevation-error') {
      showElevationError(sessionId, type, title, text, dialogManager);
    } else if (type == 'relay-hint' || type == 'relay-hint2') {
      showRelayHintDialog(sessionId, type, title, text, dialogManager, peerId);
    } else if (type == 'send_files_to_client') {
      parent.target?.fileModel.receivePushedFiles(text?.toString() ?? '[]');
    } else if (type == 'request_get_from_client') {
      parent.target?.fileModel.requestGetFromClient(text?.toString() ?? '');
    } else if (text == kMsgboxTextWaitingForImage) {
      showConnectedWaitingForImage(dialogManager, sessionId, type, title, text);
    } else if (title == 'Privacy mode') {
      final hasRetry = evt['hasRetry'] == 'true';
      showPrivacyFailedDialog(
          sessionId, type, title, text, link, hasRetry, dialogManager);
    } else {
      var hasRetry = evt['hasRetry'] == 'true';
      if (!hasRetry) {
        hasRetry = shouldAutoRetryOnOffline(type, title, text);
      }
      showMsgBox(sessionId, type, title, text, link, hasRetry, dialogManager);
    }
  }

  /// Auto-retry check for "Remote desktop is offline" error.
  /// returns true to auto-retry, false otherwise.
  bool shouldAutoRetryOnOffline(
    String type,
    String title,
    String text,
  ) {
    if (type == 'error' &&
        title == 'Connection Error' &&
        text == 'Remote desktop is offline' &&
        _pi.isSet.isTrue) {
      // Auto retry for ~30s (server's peer offline threshold) when controlled peer's account changes
      // (e.g., signout, switch user, login into OS) causes temporary offline via websocket/tcp connection.
      // The actual wait may exceed 30s (e.g., 20s elapsed + 16s next retry = 36s), which is acceptable
      // since the controlled side reconnects quickly after account changes.
      // Uses time-based check instead of _reconnects count because user can manually retry.
      // https://github.com/rustdesk/rustdesk/discussions/14048
      if (_offlineReconnectStartTime == null) {
        // First offline, record time and start retry
        _offlineReconnectStartTime = DateTime.now();
        return true;
      } else {
        final elapsed =
            DateTime.now().difference(_offlineReconnectStartTime!).inSeconds;
        if (elapsed < 30) {
          return true;
        }
      }
    }
    return false;
  }

  handleToast(Map<String, dynamic> evt, SessionID sessionId, String peerId) {
    final type = evt['type'] ?? 'info';
    final text = evt['text'] ?? '';
    final durMsc = evt['dur_msec'] ?? 2000;
    final duration = Duration(milliseconds: durMsc);
    if ((text).isEmpty) {
      BotToast.showLoading(
        duration: duration,
        clickClose: true,
        allowClick: true,
      );
    } else {
      if (type.contains('error')) {
        BotToast.showText(
          contentColor: Colors.red,
          text: translate(text),
          duration: duration,
          clickClose: true,
          onlyOne: true,
        );
      } else {
        BotToast.showText(
          text: translate(text),
          duration: duration,
          clickClose: true,
          onlyOne: true,
        );
      }
    }
  }

  /// Show a message box with [type], [title] and [text].
  showMsgBox(SessionID sessionId, String type, String title, String text,
      String link, bool hasRetry, OverlayDialogManager dialogManager,
      {bool? hasCancel}) async {
    final noteAllowed = parent.target != null &&
        allowAskForNoteAtEndOfConnection(parent.target, false) &&
        (title == "Connection Error" || type == "restarting");
    final showNoteEdit = noteAllowed && !hasRetry;
    if (showNoteEdit) {
      await showConnEndAuditDialogCloseCanceled(
          ffi: parent.target!, type: type, title: title, text: text);
      closeConnection();
    } else {
      VoidCallback? onSubmit;
      if (noteAllowed && hasRetry) {
        final ffi = parent.target!;
        onSubmit = () async {
          _timer?.cancel();
          _timer = null;
          await showConnEndAuditDialogCloseCanceled(
              ffi: ffi, type: type, title: title, text: text);
          closeConnection();
        };
      }
      msgBox(sessionId, type, title, text, link, dialogManager,
          hasCancel: hasCancel,
          reconnect: hasRetry ? reconnect : null,
          reconnectTimeout: hasRetry ? _reconnects : null,
          onSubmit: onSubmit);
    }
    _timer?.cancel();
    if (hasRetry) {
      _timer = Timer(Duration(seconds: _reconnects), () {
        reconnect(dialogManager, sessionId, false);
      });
      _reconnects *= 2;
    } else {
      _reconnects = 1;
      _offlineReconnectStartTime = null;
    }
  }

  void reconnect(OverlayDialogManager dialogManager, SessionID sessionId,
      bool forceRelay) {
    // Disable relative mouse mode before reconnecting to ensure cursor is released.
    parent.target?.inputModel.setRelativeMouseMode(false);
    bind.sessionReconnect(sessionId: sessionId, forceRelay: forceRelay);
    clearPermissions();
    dialogManager.dismissAll();
    dialogManager.showLoading(translate('Connecting...'),
        onCancel: closeConnection);
  }

  Future<void> showRelayHintDialog(
      SessionID sessionId,
      String type,
      String title,
      String text,
      OverlayDialogManager dialogManager,
      String peerId) async {
    var hint = "\n\n${translate('relay_hint_tip')}";
    if (text.contains("10054") || text.contains("104")) {
      hint = "";
    }
    final text2 = "${translate(text)}$hint";

    if (parent.target != null &&
        allowAskForNoteAtEndOfConnection(parent.target, false) &&
        pi.isSet.isTrue) {
      if (await showConnEndAuditDialogCloseCanceled(
          ffi: parent.target!, type: type, title: title, text: text2)) {
        return;
      }
      closeConnection();
      return;
    }

    dialogManager.show(tag: '$sessionId-$type', (setState, close, context) {
      onClose() {
        closeConnection();
        close();
      }

      final style =
          ElevatedButton.styleFrom(backgroundColor: Colors.green[700]);

      return CustomAlertDialog(
        title: null,
        content: msgboxContent(type, title, text2),
        actions: [
          dialogButton('Close', onPressed: onClose, isOutline: true),
          if (type == 'relay-hint')
            dialogButton('Connect via relay',
                onPressed: () => reconnect(dialogManager, sessionId, true),
                buttonStyle: style,
                isOutline: true),
          dialogButton('Retry',
              onPressed: () => reconnect(dialogManager, sessionId, false)),
          if (type == 'relay-hint2')
            dialogButton('Connect via relay',
                onPressed: () => reconnect(dialogManager, sessionId, true),
                buttonStyle: style),
        ],
        onCancel: onClose,
      );
    });
  }

  void showConnectedWaitingForImage(OverlayDialogManager dialogManager,
      SessionID sessionId, String type, String title, String text) {
    onClose() {
      closeConnection();
    }

    if (waitForFirstImage.isFalse) return;
    // A second show under the same tag would orphan the first overlay: no dismiss can reach it.
    clearWaitingForImage(dialogManager, sessionId);
    dialogManager.show(
      (setState, close, context) => CustomAlertDialog(
          title: null,
          content: SelectionArea(child: msgboxContent(type, title, text)),
          actions: [
            dialogButton("Cancel", onPressed: onClose, isOutline: true)
          ],
          onCancel: onClose),
      tag: '$sessionId-waiting-for-image',
    );
    waitForImageDialogShow.value = true;
    waitForImageTimer = Timer(Duration(milliseconds: 1500), () {
      if (waitForFirstImage.isTrue && !isRefreshing) {
        bind.sessionInputOsPassword(sessionId: sessionId, value: '');
      }
    });
    bind.sessionOnWaitingForImageDialogShow(sessionId: sessionId);
  }

  void showPrivacyFailedDialog(
      SessionID sessionId,
      String type,
      String title,
      String text,
      String link,
      bool hasRetry,
      OverlayDialogManager dialogManager) {
    // There are display changes on the remote side,
    // which will cause some messages to refresh the canvas and dismiss dialogs.
    // So we add a delay here to ensure the dialog is displayed.
    Future.delayed(Duration(milliseconds: 3000), () {
      showMsgBox(sessionId, type, title, text, link, hasRetry, dialogManager);
    });
  }

  _updateSessionWidthHeight(SessionID sessionId) {
    if (_rect == null) return;
    if (_rect!.width <= 0 || _rect!.height <= 0) {
      debugPrintStack(
          label: 'invalid display size (${_rect!.width},${_rect!.height})');
    } else {
      final displays = _pi.getCurDisplays();
      if (displays.length == 1) {
        bind.sessionSetSize(
          sessionId: sessionId,
          display:
              pi.currentDisplay == kAllDisplayValue ? 0 : pi.currentDisplay,
          width: displays[0].width,
          height: displays[0].height,
        );
      } else {
        for (int i = 0; i < displays.length; ++i) {
          bind.sessionSetSize(
            sessionId: sessionId,
            display: i,
            width: displays[i].width,
            height: displays[i].height,
          );
        }
      }
    }
  }

  void _queryAuditGuid(String peerId) async {
    try {
      if (bind.isDisableAccount()) {
        return;
      }
      if (bind
          .sessionGetAuditServerSync(sessionId: sessionId, typ: "conn/active")
          .isEmpty) {
        return;
      }
      if (!mainGetLocalBoolOptionSync(
          kOptionAllowAskForNoteAtEndOfConnection)) {
        return;
      }
      if (bind.sessionGetAuditGuid(sessionId: sessionId).isNotEmpty) {
        debugPrint('Get cached audit GUID');
        return;
      }
      final url = bind.sessionGetAuditServerSync(
          sessionId: sessionId, typ: "conn/active");
      if (url.isEmpty) {
        return;
      }
      final initialConnSessionId =
          bind.sessionGetConnSessionId(sessionId: sessionId);
      final connType = switch (parent.target?.connType) {
        ConnType.defaultConn => 0,
        ConnType.fileTransfer => 1,
        ConnType.portForward => 2,
        ConnType.rdp => 2,
        ConnType.viewCamera => 3,
        ConnType.terminal => 4,
        _ => 0,
      };

      const retryIntervals = [1, 1, 2, 2, 3, 3];

      for (int attempt = 1; attempt <= retryIntervals.length; attempt++) {
        final currentConnSessionId =
            bind.sessionGetConnSessionId(sessionId: sessionId);
        if (currentConnSessionId != initialConnSessionId) {
          debugPrint('connSessionId changed, stopping audit GUID query');
          return;
        }

        final fullUrl =
            '$url?id=$peerId&session_id=$currentConnSessionId&conn_type=$connType';

        debugPrint(
            'Querying audit GUID, attempt $attempt/${retryIntervals.length}');
        try {
          var headers = getHttpHeaders();
          headers['Content-Type'] = "application/json";

          final response = await http.get(
            Uri.parse(fullUrl),
            headers: headers,
          );

          if (response.statusCode == 200) {
            final guid = jsonDecode(response.body) as String?;
            if (guid != null && guid.isNotEmpty) {
              bind.sessionSetAuditGuid(sessionId: sessionId, guid: guid);
              debugPrint('Successfully retrieved audit GUID');
              return;
            }
          } else {
            debugPrint(
                'Failed to query audit GUID. Status: ${response.statusCode}, Body: ${response.body}');
            return;
          }
        } catch (e) {
          debugPrint('Error querying audit GUID (attempt $attempt): $e');
        }

        if (attempt < retryIntervals.length) {
          await Future.delayed(Duration(seconds: retryIntervals[attempt - 1]));
        }
      }

      debugPrint(
          'Failed to retrieve audit GUID after ${retryIntervals.length} attempts');
    } catch (e) {
      debugPrint('Error in _queryAuditGuid: $e');
    }
  }

  /// Handle the peer info event based on [evt].
  handlePeerInfo(Map<String, dynamic> evt, String peerId, bool isCache) async {
    parent.target?.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;

    _queryAuditGuid(peerId);

    // Map clone is required here, otherwise "evt" may be changed by other threads through the reference.
    // Because this function is asynchronous, there's an "await" in this function.
    cachedPeerData.peerInfo = {...evt};
    // Do not cache resolutions, because a new display connection have different resolutions.
    cachedPeerData.peerInfo.remove('resolutions');

    // Recent peer is updated by handle_peer_info(ui_session_interface.rs) --> handle_peer_info(client.rs) --> save_config(client.rs)
    bind.mainLoadRecentPeers();

    parent.target?.dialogManager.dismissAll();
    _pi.version = evt['version'];
    // Note: Relative mouse mode is NOT auto-enabled on connect.
    // Users must manually enable it via toolbar or keyboard shortcut (Ctrl+Alt+Shift+M).
    //
    // For desktop/webDesktop, keyboard mode initialization is handled later by
    // checkDesktopKeyboardMode() which may change the mode if not supported,
    // followed by updateKeyboardMode() to sync InputModel.keyboardMode.
    // For mobile, updateKeyboardMode() is currently a no-op (only executes on desktop/web),
    // but we call it here for consistency and future-proofing.
    if (isMobile) {
      parent.target?.inputModel.updateKeyboardMode();
    }
    _pi.isSupportMultiUiSession =
        bind.isSupportMultiUiSession(version: _pi.version);
    _pi.username = evt['username'];
    _pi.hostname = evt['hostname'];
    _pi.platform = evt['platform'];
    _pi.sasEnabled = evt['sas_enabled'] == 'true';
    final currentDisplay = int.parse(evt['current_display']);
    if (_pi.primaryDisplay == kInvalidDisplayIndex) {
      _pi.primaryDisplay = currentDisplay;
    }

    if (bind.peerGetSessionsCount(
            id: peerId, connType: parent.target!.connType.index) <=
        1) {
      _pi.currentDisplay = currentDisplay;
    }

    try {
      CurrentDisplayState.find(peerId).value = _pi.currentDisplay;
    } catch (e) {
      //
    }

    final connType = parent.target?.connType;
    if (isPeerAndroid) {
      _touchMode = true;
    } else {
      // `kOptionTouchMode` is originally peer option, but it is moved to local option later.
      // We check local option first, if not set, then check peer option.
      // Because if local option is not empty:
      // 1. User has set the touch mode explicitly.
      // 2. The advanced option (custom client) is set.
      //    Then we choose to use the local option.
      final optLocal = bind.mainGetLocalOption(key: kOptionTouchMode);
      if (optLocal != '') {
        _touchMode = optLocal == 'Y';
      } else {
        final optSession = await bind.sessionGetOption(
            sessionId: sessionId, arg: kOptionTouchMode);
        _touchMode = optSession != '';
      }
    }
    final savedPanMode = bind.mainGetLocalOption(key: 'touch_pan_mode');
    if (savedPanMode.isNotEmpty) {
      touchPanMode.value = savedPanMode;
    } else {
      touchPanMode.value = 'scroll';
      bind.mainSetLocalOption(key: 'touch_pan_mode', value: 'scroll');
    }
    final savedZoomMode = bind.mainGetLocalOption(key: 'touch_zoom_mode');
    if (savedZoomMode.isNotEmpty) {
      touchZoomMode.value = savedZoomMode;
    } else {
      touchZoomMode.value = 'canvas';
      bind.mainSetLocalOption(key: 'touch_zoom_mode', value: 'canvas');
    }
    showTouchPanInToolbar.value =
        bind.mainGetLocalOption(key: 'show_touch_pan_in_toolbar') == 'Y';
    showTouchZoomInToolbar.value =
        bind.mainGetLocalOption(key: 'show_touch_zoom_in_toolbar') == 'Y';
    final savedLeftAnchor = bind.mainGetLocalOption(key: 'left_anchor_zone');
    if (savedLeftAnchor.isNotEmpty) {
      leftAnchorZone.value = savedLeftAnchor != 'N';
    } else {
      leftAnchorZone.value = true;
      bind.mainSetLocalOption(key: 'left_anchor_zone', value: 'Y');
    }
    loadAnchorZoneOptions();
    if (isMobile) {
      virtualMouseMode.loadOptions();
    }
    if (connType == ConnType.fileTransfer) {
      parent.target?.fileModel.onReady();
    } else if (connType == ConnType.terminal) {
      // Call onReady on all registered terminal models
      final models = parent.target?._terminalModels.values ?? [];
      for (final model in models) {
        model.onReady();
      }
    } else if (connType == ConnType.defaultConn ||
        connType == ConnType.viewCamera) {
      List<Display> newDisplays = [];
      List<dynamic> displays = json.decode(evt['displays']);
      for (int i = 0; i < displays.length; ++i) {
        newDisplays.add(evtToDisplay(displays[i]));
      }
      _pi.displays.value = newDisplays;
      _pi.displaysCount.value = _pi.displays.length;
      if (_pi.currentDisplay < _pi.displays.length) {
        // now replaced to _updateCurDisplay
        updateCurDisplay(sessionId);
      }
      if (displays.isNotEmpty) {
        _reconnects = 1;
        _offlineReconnectStartTime = null;
        waitForFirstImage.value = true;
        isRefreshing = false;
      }
      Map<String, dynamic> features = json.decode(evt['features']);
      _pi.features.privacyMode = features['privacy_mode'] == true;
      if (!isCache) {
        handleResolutions(peerId, evt["resolutions"]);
      }
      parent.target?.elevationModel.onPeerInfo(_pi);
    }
    if (connType == ConnType.defaultConn) {
      setViewOnly(
          peerId,
          bind.sessionGetToggleOptionSync(
              sessionId: sessionId, arg: kOptionToggleViewOnly));
      setShowMyCursor(bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: kOptionToggleShowMyCursor));
    }
    if (connType == ConnType.defaultConn || connType == ConnType.viewCamera) {
      final platformAdditions = evt['platform_additions'];
      if (platformAdditions != null && platformAdditions != '') {
        try {
          _pi.platformAdditions = json.decode(platformAdditions);
        } catch (e) {
          debugPrint('Failed to decode platformAdditions $e');
        }
      }
      final selWin = _pi.platformAdditions['selected_window'];
      final isSecondary = bind.mainGetPeerOptionSync(id: peerId, key: 'is_secondary_display') == 'Y';
      if (isSecondary) {
        parent.target?.canvasModel.isSingleAppMode = false;
      } else if (selWin != null && selWin != 0) {
        parent.target?.canvasModel.isSingleAppMode = true;
      } else if (_pi.platformAdditions.containsKey('selected_window')) {
        parent.target?.canvasModel.isSingleAppMode = false;
      } else {
        final saved = await bind.sessionGetPeerOption(
            sessionId: sessionId, name: 'is_single_app_mode');
        if (saved == 'Y') {
          parent.target?.canvasModel.isSingleAppMode = true;
        }
      }
      if (parent.target?.canvasModel.isSingleAppMode == true) {
        await parent.target?.canvasModel.updateViewStyle();
        if (!isCache) {
          _resyncSingleAppOnFirstFrame(sessionId);
        }
      }
    }

    _pi.isSet.value = true;
    stateGlobal.resetLastResolutionGroupValues(peerId);

    if (isDesktop || isWebDesktop) {
      // checkDesktopKeyboardMode may change the keyboard mode if the current
      // mode is not supported. Re-sync InputModel.keyboardMode afterwards.
      // Note: updateKeyboardMode() is a no-op on mobile (early-returns).
      await checkDesktopKeyboardMode();
      await parent.target?.inputModel.updateKeyboardMode();
    }

    notifyListeners();

    if (!isCache) {
      tryUseAllMyDisplaysForTheRemoteSession(peerId);
    }
  }

  checkDesktopKeyboardMode() async {
    if (isInputSourceFlutter) {
      // Local side, flutter keyboard input source
      // Currently only map mode is supported, legacy mode is used for compatibility.
      for (final mode in [kKeyMapMode, kKeyLegacyMode]) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: sessionId, mode: mode)) {
          await bind.sessionSetKeyboardMode(sessionId: sessionId, value: mode);
          break;
        }
      }
    } else {
      final curMode = await bind.sessionGetKeyboardMode(sessionId: sessionId);
      if (curMode != null) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: sessionId, mode: curMode)) {
          return;
        }
      }

      // If current keyboard mode is not supported, change to another one.
      for (final mode in [kKeyMapMode, kKeyTranslateMode, kKeyLegacyMode]) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: sessionId, mode: mode)) {
          bind.sessionSetKeyboardMode(sessionId: sessionId, value: mode);
          break;
        }
      }
    }
  }

  tryUseAllMyDisplaysForTheRemoteSession(String peerId) async {
    if (bind.sessionGetUseAllMyDisplaysForTheRemoteSession(
            sessionId: sessionId) !=
        'Y') {
      return;
    }

    if (!_pi.isSupportMultiDisplay || _pi.displays.length <= 1) {
      return;
    }

    final screenRectList = await getScreenRectList();
    if (screenRectList.length <= 1) {
      return;
    }

    // to-do: peer currentDisplay is the primary display, but the primary display may not be the first display.
    // local primary display also may not be the first display.
    //
    // 0 is assumed to be the primary display here, for now.

    // move to the first display and set fullscreen
    bind.sessionSwitchDisplay(
      isDesktop: isDesktop,
      sessionId: sessionId,
      value: Int32List.fromList([0]),
    );
    _pi.currentDisplay = 0;
    try {
      CurrentDisplayState.find(peerId).value = _pi.currentDisplay;
    } catch (e) {
      //
    }
    await tryMoveToScreenAndSetFullscreen(screenRectList[0]);

    final length = _pi.displays.length < screenRectList.length
        ? _pi.displays.length
        : screenRectList.length;
    for (var i = 1; i < length; i++) {
      openMonitorInNewTabOrWindow(i, peerId, _pi,
          screenRect: screenRectList[i]);
    }
  }

  tryShowAndroidActionsOverlay({int delayMSecs = 10}) {
    if (isPeerAndroid) {
      if (parent.target?.connType == ConnType.defaultConn &&
          parent.target != null &&
          parent.target!.ffiModel.permissions['keyboard'] != false) {
        Timer(Duration(milliseconds: delayMSecs), () {
          if (parent.target!.dialogManager.mobileActionsOverlayVisible.isTrue) {
            parent.target!.dialogManager
                .showMobileActionsOverlay(ffi: parent.target!);
          }
        });
      }
    }
  }

  handleResolutions(String id, dynamic resolutions) {
    try {
      final resolutionsObj = json.decode(resolutions as String);
      late List<dynamic> dynamicArray;
      if (resolutionsObj is Map) {
        // The web version
        dynamicArray = (resolutionsObj as Map<String, dynamic>)['resolutions']
            as List<dynamic>;
      } else {
        // The rust version
        dynamicArray = resolutionsObj as List<dynamic>;
      }
      List<Resolution> arr = List.empty(growable: true);
      for (int i = 0; i < dynamicArray.length; i++) {
        var width = dynamicArray[i]["width"];
        var height = dynamicArray[i]["height"];
        if (width is int && width > 0 && height is int && height > 0) {
          arr.add(Resolution(width, height));
        }
      }
      arr.sort((a, b) {
        if (b.width != a.width) {
          return b.width - a.width;
        } else {
          return b.height - a.height;
        }
      });
      _pi.resolutions = arr;
    } catch (e) {
      debugPrint("Failed to parse resolutions:$e");
    }
  }

  Display evtToDisplay(Map<String, dynamic> evt) {
    var d = Display();
    d.x = evt['x']?.toDouble() ?? d.x;
    d.y = evt['y']?.toDouble() ?? d.y;
    d.width = evt['width'] ?? d.width;
    d.height = evt['height'] ?? d.height;
    d.cursorEmbedded = evt['cursor_embedded'] == 1;
    d.originalWidth = evt['original_width'] ?? kInvalidResolutionValue;
    d.originalHeight = evt['original_height'] ?? kInvalidResolutionValue;
    d._scale = 1.0;
    final scaledWidth = evt['scaled_width'];
    if (scaledWidth != null) {
      final sw = int.tryParse(scaledWidth.toString());
      if (sw != null && sw > 0 && d.width > 0) {
        d._scale = max(d.width.toDouble() / sw, 1.0);
      } else {
        debugPrint(
            "Invalid scaled_width ($scaledWidth) or width (${d.width}), using default scale 1.0");
      }
    }
    return d;
  }

  updateLastCursorId(Map<String, dynamic> evt) {
    // int.parse(evt['id']) may cause FormatException
    // Unhandled Exception: FormatException: Positive input exceeds the limit of integer 18446744071749110741
    parent.target?.cursorModel.id = evt['id'];
  }

  handleCursorId(Map<String, dynamic> evt) {
    cachedPeerData.lastCursorId = evt;
    parent.target?.cursorModel.updateCursorId(evt);
  }

  handleCursorData(Map<String, dynamic> evt) async {
    cachedPeerData.cursorDataList.add(evt);
    await parent.target?.cursorModel.updateCursorData(evt);
  }

  /// Handle the peer info synchronization event based on [evt].
  handleSyncPeerInfo(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    if (evt['displays'] != null) {
      cachedPeerData.peerInfo['displays'] = evt['displays'];
      List<dynamic> displays = json.decode(evt['displays']);
      List<Display> newDisplays = [];
      for (int i = 0; i < displays.length; ++i) {
        newDisplays.add(evtToDisplay(displays[i]));
      }
      _pi.displays.value = newDisplays;
      _pi.displaysCount.value = _pi.displays.length;

      if (_pendingFollowDisplay != null &&
          _pendingFollowDisplay! < _pi.displays.length) {
        final target = _pendingFollowDisplay!;
        _pendingFollowDisplay = null;
        final ffi = parent.target;
        if (ffi != null) {
          openMonitorInTheSameTab(target, ffi, _pi);
        } else {
          _pi.currentDisplay = target;
          try {
            CurrentDisplayState.find(peerId).value = target;
          } catch (e) {}
          bind.sessionSwitchDisplay(
            isDesktop: isDesktop,
            sessionId: sessionId,
            value: Int32List.fromList([target]),
          );
          updateCurDisplay(sessionId);
        }
      } else if (_pi.currentDisplay == kAllDisplayValue) {
        updateCurDisplay(sessionId);
        // to-do: What if the displays are changed?
      } else {
        if (_pi.currentDisplay >= 0 &&
            _pi.currentDisplay < _pi.displays.length) {
          updateCurDisplay(sessionId);
        } else {
          if (_pendingFollowDisplay != null) {
            return;
          }
          if (_pi.displays.isNotEmpty) {
            // Notify to switch display
            msgBox(sessionId, 'custom-nook-nocancel-hasclose-info', 'Prompt',
                'display_is_plugged_out_msg', '', parent.target!.dialogManager);
            final isPeerPrimaryDisplayValid =
                pi.primaryDisplay == kInvalidDisplayIndex ||
                    pi.primaryDisplay >= pi.displays.length;
            final newDisplay =
                isPeerPrimaryDisplayValid ? 0 : pi.primaryDisplay;
            bind.sessionSwitchDisplay(
              isDesktop: isDesktop,
              sessionId: sessionId,
              value: Int32List.fromList([newDisplay]),
            );

            if (_pi.isSupportMultiUiSession) {
              // If the peer supports multi-ui-session, no switch display message will be send back.
              // We need to update the display manually.
              switchToNewDisplay(newDisplay, sessionId, peerId);
            }
          } else {
            msgBox(sessionId, 'nocancel-error', 'Prompt', 'No Displays', '',
                parent.target!.dialogManager);
          }
        }
      }
    }
    parent.target!.canvasModel
        .tryUpdateScrollStyle(Duration(milliseconds: 300), null);
    notifyListeners();
  }

  handlePlatformAdditions(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    final updateData = evt['platform_additions'] as String?;
    if (updateData == null) {
      return;
    }

    if (updateData.isEmpty) {
      _pi.platformAdditions.remove(kPlatformAdditionsRustDeskVirtualDisplays);
      _pi.platformAdditions.remove(kPlatformAdditionsAmyuniVirtualDisplays);
    } else {
      try {
        final updateJson = json.decode(updateData) as Map<String, dynamic>;
        for (final key in updateJson.keys) {
          _pi.platformAdditions[key] = updateJson[key];
        }
        if (!updateJson
            .containsKey(kPlatformAdditionsRustDeskVirtualDisplays)) {
          _pi.platformAdditions
              .remove(kPlatformAdditionsRustDeskVirtualDisplays);
        }
        if (!updateJson.containsKey(kPlatformAdditionsAmyuniVirtualDisplays)) {
          _pi.platformAdditions.remove(kPlatformAdditionsAmyuniVirtualDisplays);
        }
        final selWin = _pi.platformAdditions['selected_window'];
        if (selWin != null && selWin != 0) {
          parent.target?.canvasModel.isSingleAppMode = true;
          parent.target?.canvasModel.updateViewStyle();
          // 有些连接是登录后才把 selected_window 同步过来的，这里补一次恢复。
          _resyncSingleAppOnFirstFrame(sessionId);
        } else if (_pi.platformAdditions.containsKey('selected_window')) {
          parent.target?.canvasModel.isSingleAppMode = false;
          parent.target?.canvasModel.updateViewStyle();
        }
      } catch (e) {
        debugPrint('Failed to decode platformAdditions $e');
      }
    }

    cachedPeerData.peerInfo['platform_additions'] =
        json.encode(_pi.platformAdditions);
  }

  handleFollowCurrentDisplay(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    if (evt['display_idx'] != null) {
      if (pi.currentDisplay == kAllDisplayValue) {
        return;
      }
      final targetIdx = int.parse(evt['display_idx']);
      if (targetIdx >= _pi.displays.length) {
        _pendingFollowDisplay = targetIdx;
        return;
      }
      if (_pi.currentDisplay == targetIdx) {
        return;
      }
      _pendingFollowDisplay = null;
      final ffi = parent.target;
      if (ffi != null) {
        openMonitorInTheSameTab(targetIdx, ffi, _pi);
      } else {
        _pi.currentDisplay = targetIdx;
        try {
          CurrentDisplayState.find(peerId).value = _pi.currentDisplay;
        } catch (e) {
          //
        }
      }
    }
    notifyListeners();
  }

  // Directly switch to the new display without waiting for the response.
  switchToNewDisplay(int display, SessionID sessionId, String peerId,
      {bool updateCursorPos = false}) {
    // no need to wait for the response
    pi.currentDisplay = display;
    updateCurDisplay(sessionId, updateCursorPos: updateCursorPos);
    try {
      CurrentDisplayState.find(peerId).value = display;
    } catch (e) {
      //
    }
  }

  updateBlockInputState(Map<String, dynamic> evt, String peerId) {
    _inputBlocked = evt['input_state'] == 'on';
    notifyListeners();
    try {
      BlockInputState.find(peerId).value = evt['input_state'] == 'on';
    } catch (e) {
      //
    }
  }

  updatePrivacyMode(
      Map<String, dynamic> evt, SessionID sessionId, String peerId) async {
    notifyListeners();
    try {
      final isOn = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'privacy-mode');
      if (isOn) {
        var privacyModeImpl = await bind.sessionGetOption(
            sessionId: sessionId, arg: 'privacy-mode-impl-key');
        // For compatibility, version < 1.2.4, the default value is 'privacy_mode_impl_mag'.
        final initDefaultPrivacyMode = 'privacy_mode_impl_mag';
        PrivacyModeState.find(peerId).value =
            privacyModeImpl ?? initDefaultPrivacyMode;
      } else {
        PrivacyModeState.find(peerId).value = '';
      }
    } catch (e) {
      //
    }
  }

  void setViewOnly(String id, bool value) {
    if (versionCmp(_pi.version, '1.2.0') < 0) return;
    // tmp fix for https://github.com/rustdesk/rustdesk/pull/3706#issuecomment-1481242389
    // because below rx not used in mobile version, so not initialized, below code will cause crash
    // current our flutter code quality is fucking shit now. !!!!!!!!!!!!!!!!
    try {
      if (value) {
        ShowRemoteCursorState.find(id).value = value;
      } else {
        ShowRemoteCursorState.find(id).value = bind.sessionGetToggleOptionSync(
            sessionId: sessionId, arg: 'show-remote-cursor');
      }
    } catch (e) {
      //
    }
    if (_viewOnly != value) {
      _viewOnly = value;
      notifyListeners();
    }
  }

  void setShowMyCursor(bool value) {
    if (_showMyCursor != value) {
      _showMyCursor = value;
      notifyListeners();
    }
  }
}

class VirtualMouseMode with ChangeNotifier {
  bool _showVirtualMouse = false;
  double _virtualMouseScale = 1.0;
  bool _showVirtualJoystick = false;

  bool get showVirtualMouse => _showVirtualMouse;
  double get virtualMouseScale => _virtualMouseScale;
  bool get showVirtualJoystick => _showVirtualJoystick;

  FfiModel ffiModel;

  VirtualMouseMode(this.ffiModel);

  bool _shouldShow() => !ffiModel.isPeerAndroid;

  setShowVirtualMouse(bool b) {
    if (b == _showVirtualMouse) return;
    if (_shouldShow()) {
      _showVirtualMouse = b;
      notifyListeners();
    }
  }

  setVirtualMouseScale(double s) {
    if (s <= 0) return;
    if (s == _virtualMouseScale) return;
    _virtualMouseScale = s;
    bind.mainSetLocalOption(key: kOptionVirtualMouseScale, value: s.toString());
    notifyListeners();
  }

  setShowVirtualJoystick(bool b) {
    if (b == _showVirtualJoystick) return;
    if (_shouldShow()) {
      _showVirtualJoystick = b;
      notifyListeners();
    }
  }

  void loadOptions() {
    _showVirtualMouse =
        bind.mainGetLocalOption(key: kOptionShowVirtualMouse) == 'Y';
    _virtualMouseScale = double.tryParse(
            bind.mainGetLocalOption(key: kOptionVirtualMouseScale)) ??
        1.0;
    _showVirtualJoystick =
        bind.mainGetLocalOption(key: kOptionShowVirtualJoystick) == 'Y';
    notifyListeners();
  }

  Future<void> toggleVirtualMouse() async {
    await bind.mainSetLocalOption(
        key: kOptionShowVirtualMouse, value: showVirtualMouse ? 'N' : 'Y');
    setShowVirtualMouse(
        bind.mainGetLocalOption(key: kOptionShowVirtualMouse) == 'Y');
  }

  Future<void> toggleVirtualJoystick() async {
    await bind.mainSetLocalOption(
        key: kOptionShowVirtualJoystick,
        value: showVirtualJoystick ? 'N' : 'Y');
    setShowVirtualJoystick(
        bind.mainGetLocalOption(key: kOptionShowVirtualJoystick) == 'Y');
  }
}

class ImageModel with ChangeNotifier {
  ui.Image? _image;

  ui.Image? get image => _image;

  String id = '';

  late final SessionID sessionId;

  bool _useTextureRender = false;

  WeakReference<FFI> parent;

  final List<Function(String)> callbacksOnFirstImage = [];

  ImageModel(this.parent) {
    sessionId = parent.target!.sessionId;
  }

  get useTextureRender => _useTextureRender;

  addCallbackOnFirstImage(Function(String) cb) => callbacksOnFirstImage.add(cb);

  clearImage() => _image = null;

  bool _webDecodingRgba = false;
  final List<Uint8List> _webRgbaList = List.empty(growable: true);
  webOnRgba(int display, Uint8List rgba) async {
    // deep copy needed, otherwise "instantiateCodec failed: TypeError: Cannot perform Construct on a detached ArrayBuffer"
    _webRgbaList.add(Uint8List.fromList(rgba));
    if (_webDecodingRgba) {
      return;
    }
    _webDecodingRgba = true;
    try {
      while (_webRgbaList.isNotEmpty) {
        final rgba2 = _webRgbaList.last;
        _webRgbaList.clear();
        await decodeAndUpdate(display, rgba2);
      }
    } catch (e) {
      debugPrint('onRgba error: $e');
    }
    _webDecodingRgba = false;
  }

  int _latestRgbaSeq = 0;
  bool _isDecodingRgba = false;
  onRgba(int display, Uint8List rgba) async {
    final seq = ++_latestRgbaSeq;
    bool nextCalled = false;
    void callNextRgba() {
      if (!nextCalled) {
        nextCalled = true;
        platformFFI.nextRgba(sessionId, display);
      }
    }

    // Do not arbitrarily drop RGBA frames here as it halves effective FPS.
    // Native backpressure is already maintained via onBufferCopied: callNextRgba.

    _isDecodingRgba = true;
    try {
      await decodeAndUpdate(display, rgba,
          onBufferCopied: callNextRgba, seq: seq);
    } catch (e) {
      debugPrint('onRgba error: $e');
    } finally {
      _isDecodingRgba = false;
      callNextRgba();
    }
  }

  decodeAndUpdate(int display, Uint8List rgba,
      {VoidCallback? onBufferCopied, int? seq}) async {
    final pid = parent.target?.id;
    final rect = parent.target?.ffiModel.pi.getDisplayRect(display);
    final image = await img.decodeImageFromPixels(
      rgba,
      rect?.width.toInt() ?? 0,
      rect?.height.toInt() ?? 0,
      isWeb | isWindows | isLinux
          ? ui.PixelFormat.rgba8888
          : ui.PixelFormat.bgra8888,
      onBufferCopied: onBufferCopied,
    );
    if (parent.target?.id != pid) {
      image?.dispose();
      return;
    }
    if (seq != null && seq < _latestRgbaSeq) {
      image?.dispose();
      return;
    }
    await update(image);
  }

  update(ui.Image? image) async {
    if (_image == null && image != null) {
      if (isDesktop || isWebDesktop) {
        await parent.target?.canvasModel.updateViewStyle();
        await parent.target?.canvasModel.updateScrollStyle();
        await parent.target?.canvasModel.initializeEdgeScrollEdgeThickness();
      }
      if (parent.target != null) {
        await initializeCursorAndCanvas(parent.target!);
      }
    }
    final oldW = _image?.width;
    final oldH = _image?.height;
    _image?.dispose();
    _image = image;
    if (image != null) {
      if (parent.target?.canvasModel.isSingleAppMode == true) {
        if (oldW != image.width || oldH != image.height) {
          parent.target?.canvasModel.updateViewStyle(force: true);
        }
        parent.target?.canvasModel
            .autoAdjustHeightIfUnderfilled(image.width, image.height);
      }
      notifyListeners();
    }
  }

  // mobile only
  double get maxScale {
    final imgW = _image?.width ??
        (RdpManager.instance.isActive.value
            ? RdpManager.instance.desktopWidth.value
            : 0);
    final imgH = _image?.height ??
        (RdpManager.instance.isActive.value
            ? RdpManager.instance.desktopHeight.value
            : 0);
    if (imgW <= 0 || imgH <= 0) return 1.5;
    final size = parent.target!.canvasModel.getSize();
    final xscale = size.width / imgW;
    final yscale = size.height / imgH;
    return max(1.5, max(xscale, yscale));
  }

  // mobile only
  double get minScale {
    final imgW = _image?.width ??
        (RdpManager.instance.isActive.value
            ? RdpManager.instance.desktopWidth.value
            : 0);
    final imgH = _image?.height ??
        (RdpManager.instance.isActive.value
            ? RdpManager.instance.desktopHeight.value
            : 0);
    if (imgW <= 0 || imgH <= 0) return 1.5;
    final size = parent.target!.canvasModel.getSize();
    final xscale = size.width / imgW;
    final yscale = size.height / imgH;
    return min(xscale, yscale) / 1.5;
  }

  updateUserTextureRender() {
    final preValue = _useTextureRender;
    _useTextureRender = isDesktop && bind.mainGetUseTextureRender();
    if (preValue != _useTextureRender) {
      notifyListeners();
    }
  }

  setUseTextureRender(bool value) {
    _useTextureRender = value;
    notifyListeners();
  }

  void disposeImage() {
    _image?.dispose();
    _image = null;
  }
}

enum ScrollStyle {
  scrollbar(kRemoteScrollStyleBar),
  scrollauto(kRemoteScrollStyleAuto),
  scrolledge(kRemoteScrollStyleEdge);

  const ScrollStyle(this.stringValue);

  final String stringValue;

  String toJson() {
    return name;
  }

  static ScrollStyle fromJson(String json, [ScrollStyle? fallbackValue]) {
    switch (json) {
      case 'scrollbar':
        return scrollbar;
      case 'scrollauto':
        return scrollauto;
      case 'scrolledge':
        return scrolledge;
    }

    if (fallbackValue != null) {
      return fallbackValue;
    }

    throw ArgumentError("Unknown ScrollStyle JSON value: '$json'");
  }

  @override
  String toString() {
    return stringValue;
  }

  static ScrollStyle fromString(String string, [ScrollStyle? fallbackValue]) {
    switch (string) {
      case kRemoteScrollStyleBar:
        return scrollbar;
      case kRemoteScrollStyleAuto:
        return scrollauto;
      case kRemoteScrollStyleEdge:
        return scrolledge;
    }

    if (fallbackValue != null) {
      return fallbackValue;
    }

    throw ArgumentError("Unknown ScrollStyle string value: '$string'");
  }
}

class ViewStyle {
  final String style;
  final double width;
  final double height;
  final int displayWidth;
  final int displayHeight;
  ViewStyle({
    required this.style,
    required this.width,
    required this.height,
    required this.displayWidth,
    required this.displayHeight,
  });

  static defaultViewStyle() {
    final desktop = (isDesktop || isWebDesktop);
    final w =
        desktop ? kDesktopDefaultDisplayWidth : kMobileDefaultDisplayWidth;
    final h =
        desktop ? kDesktopDefaultDisplayHeight : kMobileDefaultDisplayHeight;
    return ViewStyle(
      style: '',
      width: w.toDouble(),
      height: h.toDouble(),
      displayWidth: w,
      displayHeight: h,
    );
  }

  static int _double2Int(double v) => (v * 100).round().toInt();

  @override
  bool operator ==(Object other) =>
      other is ViewStyle &&
      other.runtimeType == runtimeType &&
      _innerEqual(other);

  bool _innerEqual(ViewStyle other) {
    return style == other.style &&
        ViewStyle._double2Int(other.width) == ViewStyle._double2Int(width) &&
        ViewStyle._double2Int(other.height) == ViewStyle._double2Int(height) &&
        other.displayWidth == displayWidth &&
        other.displayHeight == displayHeight;
  }

  @override
  int get hashCode => Object.hash(
        style,
        ViewStyle._double2Int(width),
        ViewStyle._double2Int(height),
        displayWidth,
        displayHeight,
      ).hashCode;

  double get scale {
    double s = 1.0;
    if (style == kRemoteViewStyleAdaptive) {
      if (width != 0 &&
          height != 0 &&
          displayWidth != 0 &&
          displayHeight != 0) {
        final s1 = width / displayWidth;
        final s2 = height / displayHeight;
        s = s1 < s2 ? s1 : s2;
      }
    } else if (style == kRemoteViewStyleCustom) {
      // Custom scale is session-scoped and applied in CanvasModel.updateViewStyle()
    }
    return s;
  }
}

enum EdgeScrollState {
  inactive,
  armed,
  active,
}

class EdgeScrollFallbackState {
  final CanvasModel _owner;

  late Ticker _ticker;

  Duration _lastTotalElapsed = Duration.zero;
  bool _nextEventIsFirst = true;
  Vector2 _encroachment = Vector2.zero();

  EdgeScrollFallbackState(this._owner, TickerProvider tickerProvider) {
    _ticker = tickerProvider.createTicker(emitTick);
  }

  void setEncroachment(Vector2 encroachment) {
    _encroachment = encroachment;
  }

  void emitTick(Duration totalElapsed) {
    if (_nextEventIsFirst) {
      _lastTotalElapsed = totalElapsed;
      _nextEventIsFirst = false;
    } else {
      final thisTickElapsed = totalElapsed - _lastTotalElapsed;

      const double kFrameTime = 1000.0 / 60.0;
      const double kSpeedFactor = 0.1;

      var delta = _encroachment *
          (kSpeedFactor * thisTickElapsed.inMilliseconds / kFrameTime);

      _owner.performEdgeScroll(delta);

      _lastTotalElapsed = totalElapsed;
    }
  }

  void start() {
    if (!_ticker.isActive) {
      _nextEventIsFirst = true;
      _ticker.start();
    }
  }

  void stop() {
    _ticker.stop();
  }
}

class CanvasModel with ChangeNotifier {
  // image offset of canvas
  double _x = 0;
  // image offset of canvas
  double _y = 0;
  // image scale
  double _scale = 1.0;
  double _devicePixelRatio = 1.0;
  Size _size = Size.zero;
  // the tabbar over the image
  // double tabBarHeight = 0.0;
  // the window border's width
  // double windowBorderWidth = 0.0;
  // remote id
  String id = '';
  late final SessionID sessionId;
  // scroll offset x percent
  double _scrollX = 0.0;
  // scroll offset y percent
  double _scrollY = 0.0;
  ScrollStyle _scrollStyle = ScrollStyle.scrollauto;
  // edge scroll mode: trigger scrolling when the cursor is close to the edge of the view
  int _edgeScrollEdgeThickness = 100;
  // tracks whether edge scroll should be active, prevents spurious
  // scrolling when the cursor enters the view from outside
  EdgeScrollState _edgeScrollState = EdgeScrollState.inactive;
  // fallback strategy for when Bump Mouse isn't available
  late EdgeScrollFallbackState _edgeScrollFallbackState;
  // to avoid hammering a non-functional Bump Mouse
  bool _bumpMouseIsWorking = true;
  ViewStyle _lastViewStyle = ViewStyle.defaultViewStyle();

  Timer? _timerMobileFocusCanvasCursor;
  Timer? _timerMobileRestoreCanvasOffset;
  Offset? _offsetBeforeMobileSoftKeyboard;
  double? _scaleBeforeMobileSoftKeyboard;

  // `isMobileCanvasChanged` is used to avoid canvas reset when changing the input method
  // after showing the soft keyboard.
  bool isMobileCanvasChanged = false;

  final ScrollController _horizontal = ScrollController();
  final ScrollController _vertical = ScrollController();

  final _imageOverflow = false.obs;
  final RxBool showEscKey =
      (bind.mainGetLocalOption(key: kOptionShowEscKey) == 'Y').obs;
  final RxBool showFloatingMinimizeBtn =
      (bind.mainGetLocalOption(key: kOptionShowFloatingMinimizeBtn) == 'Y').obs;

  WeakReference<FFI> parent;

  CanvasModel(this.parent) {
    sessionId = parent.target!.sessionId;
  }

  double get x => _x;
  double get y => _y;
  double get scale => _scale;
  double get devicePixelRatio => _devicePixelRatio;
  Size get size => _size;
  ScrollStyle get scrollStyle => _scrollStyle;
  ViewStyle get viewStyle => _lastViewStyle;
  RxBool get imageOverflow => _imageOverflow;

  _resetScroll() => setScrollPercent(0.0, 0.0);

  void setScrollPercent(double x, double y) {
    _scrollX = x.isFinite ? x : 0.0;
    _scrollY = y.isFinite ? y : 0.0;
  }

  void pushScrollPositionToUI(double scrollPixelX, double scrollPixelY) {
    if (_horizontal.hasClients) {
      _horizontal.jumpTo(scrollPixelX);
    }
    if (_vertical.hasClients) {
      _vertical.jumpTo(scrollPixelY);
    }
  }

  ScrollController get scrollHorizontal => _horizontal;
  ScrollController get scrollVertical => _vertical;
  double get scrollX => _scrollX;
  double get scrollY => _scrollY;

  static double get leftToEdge =>
      isDesktop ? windowBorderWidth + kDragToResizeAreaPadding.left : 0;
  static double get rightToEdge =>
      isDesktop ? windowBorderWidth + kDragToResizeAreaPadding.right : 0;
  static double get topToEdge => isDesktop
      ? tabBarHeight + windowBorderWidth + kDragToResizeAreaPadding.top
      : 0;
  static double get bottomToEdge =>
      isDesktop ? windowBorderWidth + kDragToResizeAreaPadding.bottom : 0;

  Size getSize() {
    final mediaData = MediaQueryData.fromView(ui.window);
    final size = mediaData.size;
    // If minimized, w or h may be negative here.
    double w = size.width - leftToEdge - rightToEdge;
    double h = size.height - topToEdge - bottomToEdge;
    if (isMobile) {
      // Account for horizontal safe area insets on both orientations.
      if (!isAndroid) {
        w = w - mediaData.padding.left - mediaData.padding.right;
      }
      // Vertically, subtract the bottom keyboard inset (viewInsets.bottom) and any
      // bottom overlay (e.g. key-help tools) so the canvas is not covered.
      // Android no longer relies on Scaffold resize to avoid the keyboard
      // (resizeToAvoidBottomInset is false), so it must not shrink the canvas by
      // the keyboard inset either. Shrinking the canvas while the body stays
      // full-screen used to leave a grey "mask" (the canvasColor background)
      // above the soft keyboard on phones; the canvas is panned instead to keep
      // the cursor visible.
      double keyboardInset = isAndroid ? 0 : mediaData.viewInsets.bottom;
      h = h -
          keyboardInset -
          (parent.target?.cursorModel.keyHelpToolsRectToAdjustCanvas?.bottom ??
              0);
      if (isSingleAppMode) {
        h = h - singleAppDockHeight;
      }
      // Orientation-specific handling:
      //  - Portrait: additionally subtract top padding (e.g. status bar / notch)
      //  - Landscape: does not subtract mediaData.padding.top/bottom (home indicator auto-hides)
      final isPortrait = size.height > size.width;
      if (isPortrait && !isAndroid) {
        h = h - mediaData.padding.top;
      }
    }
    return Size(w < 0 ? 0 : w, h < 0 ? 0 : h);
  }

  // mobile only
  double getAdjustY() {
    final bottom =
        parent.target?.cursorModel.keyHelpToolsRectToAdjustCanvas?.bottom ?? 0;
    return max(bottom - MediaQueryData.fromView(ui.window).padding.top, 0);
  }

  updateSize() => _size = getSize();

  updateViewStyle(
      {bool force = false, refreshMousePos = true, notify = true}) async {
    final style = RdpManager.instance.isActive.value
        ? RdpManager.instance.viewStyle.value
        : await bind.sessionGetViewStyle(sessionId: sessionId);
    if (style == null) {
      return;
    }

    updateSize();
    final displayWidth = getDisplayWidth();
    final displayHeight = getDisplayHeight();
    final viewStyle = ViewStyle(
      style: style,
      width: size.width,
      height: size.height,
      displayWidth: displayWidth,
      displayHeight: displayHeight,
    );
    // If only the Custom scale percent changed, proceed to update even if
    // the basic ViewStyle fields are equal.
    // In Custom scale mode, the scale percent can change independently of the other
    // ViewStyle fields and is not captured by the equality check. Therefore, we must
    // allow updates to proceed when style == kRemoteViewStyleCustom, even if the
    // rest of the ViewStyle fields are unchanged.
    if (!force &&
        _lastViewStyle == viewStyle &&
        style != kRemoteViewStyleCustom) {
      return;
    }
    if (_lastViewStyle.style != viewStyle.style || force) {
      _resetScroll();
    }
    _lastViewStyle = viewStyle;
    _scale = viewStyle.scale;

    // Apply custom scale percent when in Custom mode
    if (style == kRemoteViewStyleCustom) {
      try {
        _scale =
            await getSessionCustomScale(sessionId, peerId: parent.target?.id);
      } catch (e, stack) {
        debugPrint('Error in getSessionCustomScale: $e');
        debugPrintStack(stackTrace: stack);
        _scale = 1.0;
      }
    }

    _devicePixelRatio = ui.window.devicePixelRatio;
    if (kIgnoreDpi) {
      if (style == kRemoteViewStyleOriginal) {
        _scale = 1.0 / _devicePixelRatio;
      } else if (_scale != 0 && style == kRemoteViewStyleCustom) {
        _scale /= _devicePixelRatio;
      }
    }
    if (isSingleAppMode) {
      if (isSingleAppTempFullScreen) {
        if (size.width > 0 &&
            size.height > 0 &&
            displayWidth > 0 &&
            displayHeight > 0) {
          final s1 = size.width / displayWidth;
          final s2 = size.height / displayHeight;
          _scale = min(s1, s2);
        }
      } else if (startMenuOpen) {
        final imgW = parent.target?.imageModel.image?.width ?? 0;
        final imgH = parent.target?.imageModel.image?.height ?? 0;
        final curW = imgW > 0 ? imgW : (displayWidth > 0 ? displayWidth : 800);
        final curH =
            imgH > 0 ? imgH : (displayHeight > 0 ? displayHeight : 1200);
        _scale =
            _computeStartMenuZoomScale(size.width, size.height, curW, curH);
      } else {
        final dims = calculateRemoteWindowTargetSize();
        final targetW = dims['targetW'] ?? 700;
        final targetH = dims['targetH'] ?? 1300;
        final cL = appCropLeft;
        final cR = appCropRight;
        final cT = appCropTop;
        final cB = appCropBottom;
        final imgW = parent.target?.imageModel.image?.width ?? 0;
        final imgH = parent.target?.imageModel.image?.height ?? 0;
        final curW =
            imgW > 0 ? imgW : (displayWidth > 0 ? displayWidth : targetW);
        final curH =
            imgH > 0 ? imgH : (displayHeight > 0 ? displayHeight : targetH);
        final visibleW = max(1, curW - cL - cR);
        final visibleH = max(1, curH - cT - cB);
        if (size.width > 0 &&
            size.height > 0 &&
            visibleW > 0 &&
            visibleH > 0) {
          final scaleX = size.width / visibleW;
          final scaleY = size.height / visibleH;
          _scale = min(scaleX, scaleY);
        }
      }
    }
    _resetCanvasOffset(displayWidth, displayHeight);
    final overflow = _x < 0 || y < 0;
    if (_imageOverflow.value != overflow) {
      _imageOverflow.value = overflow;
    }
    if (notify) {
      notifyListeners();
    }
    if (!isMobile && refreshMousePos) {
      parent.target?.inputModel.refreshMousePos();
    }
    tryUpdateScrollStyle(Duration.zero, style);
  }

  bool _isSingleAppMode = false;
  bool isSingleAppTempFullScreen = false;

  bool get isSingleAppMode {
    if (_isSingleAppMode) return true;
    final selWin =
        parent.target?.ffiModel.pi.platformAdditions['selected_window'];
    if (selWin != null && selWin != 0) {
      return true;
    }
    return false;
  }

  bool get allowSingleAppZoom =>
      bind.mainGetLocalOption(key: 'single_app_allow_zoom') == 'Y';
  set allowSingleAppZoom(bool val) {
    bind.mainSetLocalOption(
        key: 'single_app_allow_zoom', value: val ? 'Y' : 'N');
    notifyListeners();
  }

  set isSingleAppMode(bool value) {
    final changed = _isSingleAppMode != value;
    _isSingleAppMode = value;
    if (changed) {
      selectedAppMinimized.value = false;
      selectedAppClosed.value = false;
    }
    if (value) {
      final ffiModel = parent.target?.ffiModel;
      if (ffiModel != null && !ffiModel.touchMode) {
        ffiModel.touchMode = true;
      }
    } else {
      isSingleAppTempFullScreen = false;
      // 主动退出单程序模式（或连接结束）时，不再自动回到之前关掉的程序。
      _autoReopenPending = false;
      _closedAppName = '';
    }
  }

  // Single App Mode & Dock state
  final Rx<List<dynamic>> appWindowList = Rx<List<dynamic>>([]);
  final RxBool selectedAppMinimized = false.obs;
  final RxBool selectedAppClosed = false.obs;
  final RxBool switchingApp = false.obs;
  final RxString switchingAppName = ''.obs;
  Timer? _switchingAppTimer;
  bool showWindowPickerModal = false;
  String currentSelectedAppName = '';
  int currentSelectedHwnd = 0;
  int appCropLeft = 0;
  int appCropTop = 0;
  int appCropRight = 0;
  int appCropBottom = 0;
  // True while the host Start menu is open in single-app mode. The view then
  // shows the bottom-left zoomed region and no window resize is requested.
  final RxBool _startMenuOpen = false.obs;
  bool get startMenuOpen => _startMenuOpen.value;
  set startMenuOpen(bool value) => _startMenuOpen.value = value;

  int _lastCheckedW = 0;
  int _lastCheckedH = 0;
  int _lastSyncedTargetH = 0;

  void resetSyncState() {
    _lastCheckedW = 0;
    _lastCheckedH = 0;
    _lastSyncedTargetH = 0;
    clearSwitchingApp();
  }

  void clearSwitchingApp() {
    _switchingAppTimer?.cancel();
    _switchingAppTimer = null;
    if (switchingApp.value) {
      switchingApp.value = false;
    }
  }

  /// 底栏内容区高度（图标行本身的高度）。图标尺寸不变，仅决定这一行占多高。
  double get singleAppDockContentHeight {
    final dpr =
        ui.window.devicePixelRatio > 0 ? ui.window.devicePixelRatio : 1.0;
    return 130.0 / dpr; // 约 42-45 逻辑像素（130 物理像素）
  }

  /// 底栏总高度 = 内容区 + 底部留白。
  /// 内容整体上移，让横向滑动落在图标行上，避免手指压到
  /// Android 底部手势条导致误触窗口/任务切换。
  double get singleAppDockHeight {
    final dpr =
        ui.window.devicePixelRatio > 0 ? ui.window.devicePixelRatio : 1.0;
    return 190.0 / dpr; // 130 内容 + 60 物理像素留白（约 20 逻辑像素）
  }

  int get currentHwnd {
    if (currentSelectedHwnd != 0) return currentSelectedHwnd;
    final sel = parent.target?.ffiModel.pi.platformAdditions['selected_window'];
    if (sel is int && sel != 0) return sel;
    if (sel is String) return int.tryParse(sel) ?? 0;
    return 0;
  }

  double get singleAppScaleOverride {
    if (currentSelectedAppName.isNotEmpty) {
      final appVal = double.tryParse(bind.mainGetLocalOption(key: 'single_app_scale_$currentSelectedAppName'));
      if (appVal != null && appVal > 0) return appVal;
    }
    final v = double.tryParse(bind.mainGetLocalOption(key: 'single_app_scale'));
    if (v != null && v > 0) return v;
    return 2.0;
  }

  set singleAppScaleOverride(double val) {
    if (currentSelectedAppName.isNotEmpty) {
      bind.mainSetLocalOption(key: 'single_app_scale_$currentSelectedAppName', value: val.toString());
    } else {
      bind.mainSetLocalOption(key: 'single_app_scale', value: val.toString());
    }
  }

  Map<String, int> calculateRemoteWindowTargetSize({
    double? scaleOverride,
    int? customCropL,
    int? customCropT,
    int? customCropR,
    int? customCropB,
  }) {
    final double pixelRatio =
        ui.window.devicePixelRatio > 0 ? ui.window.devicePixelRatio : 1.0;

    // 始终全屏：自动获取手机物理屏幕全部分辨率，无需手动设置
    int phoneW = ui.window.physicalSize.width.round();
    int phoneH = ui.window.physicalSize.height.round();
    if (phoneW <= 0) phoneW = 1260;
    if (phoneH <= 0) phoneH = 2800;

    // 自动扣除底部程序栏物理高度（由 singleAppDockHeight * pixelRatio 计算）
    final int dockPx = (singleAppDockHeight * pixelRatio).round();
    final int viewW = phoneW;
    final int viewH = max(100, phoneH - dockPx);

    // 用户设定的目标放大倍率（默认为 2.0x）
    final double s = (scaleOverride != null && scaleOverride > 0)
        ? scaleOverride
        : (singleAppScaleOverride > 0 ? singleAppScaleOverride : 2.0);

    // 对应远端有效视口尺寸：例如 1260x2600 扣除底栏后，选择 x2，则有效视口为 630x1300
    final int effectiveW = (viewW / s).round();
    final int effectiveH = (viewH / s).round();

    final int cL = customCropL ?? appCropLeft;
    final int cT = customCropT ?? appCropTop;
    final int cR = customCropR ?? appCropRight;
    final int cB = customCropB ?? appCropBottom;

    // 裁剪补边：裁切多少，远端窗口尺寸就增加多少！
    // 例如设定左切 70，则程序窗口大小为 700x1300，切掉 70 后正好为 630x1300，放大两倍完美贴合 1260x2600！
    int targetW = effectiveW + cL + cR;
    int targetH = effectiveH + cT + cB;

    // 严格按 16 像素（H.264 / HEVC 宏块尺寸）向上对齐，确保硬件编码器（Intel QSV/NVENC/AMF）稳定不报错
    targetW = ((targetW + 15) ~/ 16) * 16;
    targetH = ((targetH + 15) ~/ 16) * 16;

    return {
      'targetW': max(100, targetW),
      'targetH': max(100, targetH),
      'effectiveW': max(100, effectiveW),
      'effectiveH': max(100, effectiveH),
      'viewW': viewW,
      'viewH': viewH,
      'phoneW': phoneW,
      'phoneH': phoneH,
      'dockPx': dockPx,
    };
  }

  void autoAdjustHeightIfUnderfilled(int curW, int curH) {
    if (startMenuOpen || isSingleAppTempFullScreen) return;
    if (!isSingleAppMode || currentHwnd == 0 || curW <= 0 || curH <= 0) return;
    if (curW == _lastCheckedW && curH == _lastCheckedH) return;

    final dims = calculateRemoteWindowTargetSize();
    final targetW = dims['targetW'] ?? 700;
    if ((curW - targetW).abs() > 10) return;

    _lastCheckedW = curW;
    _lastCheckedH = curH;
    final viewW = dims['viewW'] ?? 1260;
    final viewH = dims['viewH'] ?? 2600;

    final cL = appCropLeft;
    final cT = appCropTop;
    final cR = appCropRight;
    final cB = appCropBottom;

    final visibleW = max(1, curW - cL - cR);
    final visibleH = max(1, curH - cT - cB);

    final renderedH = visibleH * (viewW / visibleW);

    if (renderedH < viewH - 20) {
      final neededVisibleH = (visibleW * viewH / viewW).round();
      int neededTargetH = neededVisibleH + cT + cB;
      if (neededTargetH % 2 != 0) neededTargetH += 1;

      if (_lastSyncedTargetH != neededTargetH) {
        _lastSyncedTargetH = neededTargetH;
        debugPrint(
            'Auto-adjusting app window height: hwnd=$currentHwnd, cur=${curW}x${curH}, neededTargetH=$neededTargetH');
        bind.sessionPeerOption(
          sessionId: sessionId,
          name: 'resize_app_window',
          value: '$currentHwnd:$curW:$neededTargetH',
        );
      }
    }
  }

  // Recently selected apps (newest first), used to fall back to the previous
  // app when the current one is closed by the user.
  final List<MapEntry<int, String>> _recentApps = [];

  // Name of the app whose window was closed, so it can be selected again
  // automatically once the app is opened again.
  String _closedAppName = '';
  bool _autoReopenPending = false;
  DateTime? _autoReopenArmedAt;
  // 刚切过程序的短时间内不做"窗口消失"判断，避免列表还没刷新就误判。
  DateTime? _lastAppSwitchAt;

  void markAppClosedForAutoReopen(String name) {
    if (name.isEmpty) {
      _autoReopenPending = false;
      return;
    }
    _closedAppName = name;
    _autoReopenPending = true;
    _autoReopenArmedAt = DateTime.now();
  }

  /// 之前关掉的程序重新出现在列表里时，自动回到它的单程序全屏。
  bool tryAutoReopen(List<dynamic> list) {
    if (!_autoReopenPending || _closedAppName.isEmpty || isSingleAppMode) {
      return false;
    }
    // 刚关掉的那几秒里窗口列表还是旧的，里面仍然有它；等下一轮列表再判断，
    // 否则会立刻切回一个已经消失的窗口，形成"关闭→切回→又关闭"的循环。
    final armed = _autoReopenArmedAt;
    if (armed != null &&
        DateTime.now().difference(armed).inSeconds < 6) {
      return false;
    }
    for (final item in list) {
      if (item is! Map) continue;
      if (item['name']?.toString() != _closedAppName) continue;
      final hwnd = int.tryParse('${item['hwnd']}') ?? 0;
      if (hwnd == 0) continue;
      _autoReopenPending = false;
      switchToApp(hwnd, _closedAppName);
      return true;
    }
    return false;
  }

  /// 退出开始菜单态或全屏视图：回到之前选中的那个程序。
  Future<void> returnToSelectedApp() async {
    startMenuOpen = false;
    isSingleAppTempFullScreen = false;
    parent.target?.ffiModel.touchMode = true;
    bind.mainSetLocalOption(
      key: kOptionTouchMode,
      value: 'Y',
    );
    await bind.sessionPeerOption(
      sessionId: sessionId,
      name: 'temp_full_screen',
      value: '0',
    );
    final hwnd = currentHwnd;
    if (hwnd != 0 && isSingleAppMode) {
      await switchToApp(hwnd, currentSelectedAppName);
      return;
    }
    await updateViewStyle(force: true);
  }

  /// 进入或退出临时全屏视图（支持两指自由缩放，全屏桌面流，鼠标操控）
  Future<void> setSingleAppTempFullScreen(bool enable) async {
    isSingleAppTempFullScreen = enable;
    if (enable) {
      final ffiModel = parent.target?.ffiModel;
      if (ffiModel != null && ffiModel.touchMode) {
        ffiModel.touchMode = false;
      }
      bind.mainSetLocalOption(key: kOptionTouchMode, value: 'N');
    } else {
      final ffiModel = parent.target?.ffiModel;
      if (ffiModel != null && !ffiModel.touchMode) {
        ffiModel.touchMode = true;
      }
      bind.mainSetLocalOption(key: kOptionTouchMode, value: 'Y');
    }
    await bind.sessionPeerOption(
      sessionId: sessionId,
      name: 'temp_full_screen',
      value: enable ? '1' : '0',
    );
    await updateViewStyle(force: true);
  }

  /// 获取指定程序的捕获模式配置：'inherit' | 'direct' | 'crop'
  String getAppCaptureModeConfig([String? appName]) {
    final name = (appName != null && appName.isNotEmpty) ? appName : currentSelectedAppName;
    if (name.isNotEmpty) {
      final val = bind.mainGetLocalOption(key: 'direct_window_capture_$name');
      if (val == 'direct' || val == 'crop' || val == 'Y' || val == 'N') {
        return (val == 'direct' || val == 'Y') ? 'direct' : 'crop';
      }
    }
    return 'inherit';
  }

  /// 设置指定程序的捕获模式配置：'inherit' | 'direct' | 'crop'
  Future<void> setAppCaptureModeConfig(String mode, [String? appName]) async {
    final name = (appName != null && appName.isNotEmpty) ? appName : currentSelectedAppName;
    if (name.isNotEmpty) {
      if (mode == 'inherit') {
        await bind.mainSetLocalOption(key: 'direct_window_capture_$name', value: '');
      } else {
        await bind.mainSetLocalOption(key: 'direct_window_capture_$name', value: mode);
      }
    }
    notifyListeners();
  }

  /// 计算当前程序最终生效的 directMode（true 为直接获取 direct，false 为从桌面裁剪 crop）
  bool isDirectModeEffective([String? appName]) {
    final cfg = getAppCaptureModeConfig(appName);
    if (cfg == 'direct') return true;
    if (cfg == 'crop') return false;
    // 跟随统一设置
    return bind.mainGetLocalOption(key: 'direct_window_capture') != 'N';
  }

  void rememberApp(int hwnd, String name) {
    if (hwnd == 0) return;
    _recentApps.removeWhere((e) => e.key == hwnd);
    _recentApps.insert(0, MapEntry(hwnd, name));
    if (_recentApps.length > 8) _recentApps.removeLast();
  }

  /// The most recently selected app that is still present in the window list,
  /// excluding [excludeHwnd].
  MapEntry<int, String>? previousOpenApp(int excludeHwnd) {
    final list = appWindowList.value;
    bool isOpen(int hwnd) => list.any((item) =>
        item is Map && (int.tryParse('${item['hwnd']}') ?? 0) == hwnd);
    for (final app in _recentApps) {
      if (app.key == excludeHwnd || !isOpen(app.key)) continue;
      return app;
    }
    return null;
  }

  /// 刚切过程序的一小段时间内不做"窗口消失"的判断，避免窗口列表还没刷新
  /// 就把刚切过去的程序当成已关闭。
  bool get recentlySwitchedApp {
    final at = _lastAppSwitchAt;
    return at != null && DateTime.now().difference(at).inSeconds < 8;
  }

  /// 获取当前远端单程序模式桌面分辨率（按 Peer 记忆，默认 2800x2160）
  String get singleAppResolution {
    final peerId = id.isNotEmpty ? id : (parent.target?.id ?? '');
    if (peerId.isNotEmpty) {
      final res = bind.mainGetPeerOptionSync(id: peerId, key: 'single_app_resolution');
      if (res.isNotEmpty && res.contains('x')) {
        return res;
      }
    }
    return '2800x2160';
  }

  /// 记忆并设置当前远端单程序模式桌面分辨率
  Future<void> setSingleAppResolution(String res) async {
    final peerId = id.isNotEmpty ? id : (parent.target?.id ?? '');
    if (peerId.isNotEmpty) {
      bind.mainSetPeerOptionSync(id: peerId, key: 'single_app_resolution', value: res);
    }
  }

  /// Select [hwnd] in single-app mode: remember it, restore its own scale and
  /// crop, then ask the host to move the window onto the phone-sized display.
  Future<void> switchToApp(int hwnd, String name) async {
    if (hwnd == 0) return;
    _lastAppSwitchAt = DateTime.now();
    rememberApp(hwnd, name);
    currentSelectedHwnd = hwnd;
    currentSelectedAppName = name;
    switchingAppName.value = name;
    switchingApp.value = true;
    _switchingAppTimer?.cancel();
    _switchingAppTimer = Timer(const Duration(seconds: 5), () {
      switchingApp.value = false;
    });
    loadAppCrop(name);
    isSingleAppMode = true;
    startMenuOpen = false;
    selectedAppMinimized.value = false;
    selectedAppClosed.value = false;
    isSingleAppTempFullScreen = false;
    parent.target?.ffiModel.touchMode = true;
    bind.mainSetLocalOption(
      key: kOptionTouchMode,
      value: 'Y',
    );
    parent.target?.ffiModel.pi.platformAdditions['selected_window'] = hwnd;
    final dims = calculateRemoteWindowTargetSize();
    final targetW = dims['targetW'] ?? 700;
    final targetH = dims['targetH'] ?? 1300;
    final phoneW = dims['phoneW'] ?? 0;
    final phoneH = dims['phoneH'] ?? 0;
    final directMode = isDirectModeEffective(name);
    final modeStr = directMode ? 'direct' : 'crop';
    _lastSyncedTargetH = targetH;
    _lastCheckedW = 0;
    _lastCheckedH = 0;

    final curRes = singleAppResolution;
    final resParts = curRes.split('x');
    int deskW = 2800;
    int deskH = 2160;
    if (resParts.length >= 2) {
      deskW = int.tryParse(resParts[0]) ?? 2800;
      deskH = int.tryParse(resParts[1]) ?? 2160;
    }

    final peerId = id.isNotEmpty ? id : (parent.target?.id ?? '');
    final savedDpiStr = peerId.isNotEmpty ? bind.mainGetPeerOptionSync(id: peerId, key: 'custom-dpi-scale') : '';
    final dpi = int.tryParse(savedDpiStr) ?? 100;

    await bind.sessionPeerOption(
      sessionId: sessionId,
      name: 'select_window',
      value: '$hwnd:$modeStr:$targetW:$targetH:$phoneW:$phoneH:$deskW:$deskH:$dpi',
    );
    await bind.sessionPeerOption(
      sessionId: sessionId,
      name: 'is_single_app_mode',
      value: 'Y',
    );
    await updateViewStyle(force: true);
  }

  Future<void> syncCurrentAppWindowSize({
    double? scaleOverride,
    int? customCropL,
    int? customCropT,
    int? customCropR,
    int? customCropB,
    int? hwndOverride,
  }) async {
    if (startMenuOpen || isSingleAppTempFullScreen) return;
    final hwnd = hwndOverride ?? currentHwnd;
    if (hwnd == 0) return;

    if (scaleOverride != null && scaleOverride > 0) {
      singleAppScaleOverride = scaleOverride;
    }

    final dims = calculateRemoteWindowTargetSize(
      scaleOverride: scaleOverride,
      customCropL: customCropL,
      customCropT: customCropT,
      customCropR: customCropR,
      customCropB: customCropB,
    );
    final targetW = dims['targetW'] ?? 700;
    final targetH = dims['targetH'] ?? 1300;

    _lastSyncedTargetH = targetH;
    _lastCheckedW = 0;
    _lastCheckedH = 0;

    final directMode = isDirectModeEffective(currentSelectedAppName);
    final modeStr = directMode ? 'direct' : 'crop';

    await bind.sessionPeerOption(
      sessionId: sessionId,
      name: 'resize_app_window',
      value: '$hwnd:$targetW:$targetH:$modeStr',
    );
  }

  void loadAppCrop(String appName) {
    resetSyncState();
    currentSelectedAppName = appName;
    if (appName.isEmpty) {
      appCropLeft = 0;
      appCropTop = 0;
      appCropRight = 0;
      appCropBottom = 0;
      return;
    }
    final saved = bind.mainGetLocalOption(key: 'app_crop_$appName');
    if (saved.isNotEmpty) {
      final parts = saved.split(',');
      if (parts.length >= 4) {
        appCropLeft = int.tryParse(parts[0]) ?? 0;
        appCropTop = int.tryParse(parts[1]) ?? 0;
        appCropRight = int.tryParse(parts[2]) ?? 0;
        appCropBottom = int.tryParse(parts[3]) ?? 0;
        return;
      }
    }
    appCropLeft = 0;
    appCropTop = 0;
    appCropRight = 0;
    appCropBottom = 0;
  }

  void saveAppCrop(String appName, int l, int t, int r, int b) {
    resetSyncState();
    appCropLeft = l;
    appCropTop = t;
    appCropRight = r;
    appCropBottom = b;
    currentSelectedAppName = appName;
    if (appName.isNotEmpty) {
      bind.mainSetLocalOption(
        key: 'app_crop_$appName',
        value: '$l,$t,$r,$b',
      );
    }
  }

  bool get isAlignToTopLeft =>
      bind.mainGetLocalOption(key: kOptionAlignToTopLeft) == 'Y' ||
      bind.mainGetLocalOption(key: kOptionAlignToTopRight) == 'Y' ||
      bind.mainGetLocalOption(key: kOptionSingleAppMode) == 'Y';

  bool get isAlignToTopRight => isAlignToTopLeft;

  _resetCanvasOffset(int displayWidth, int displayHeight) {
    if (isSingleAppMode && !isSingleAppTempFullScreen) {
      final imgW = parent.target?.imageModel.image?.width ?? 0;
      final imgH = parent.target?.imageModel.image?.height ?? 0;
      final curW = imgW > 0 ? imgW : displayWidth;
      final curH = imgH > 0 ? imgH : displayHeight;
      if (startMenuOpen) {
        _x = 0.0;
        _y = size.height - curH * _scale;
        return;
      }
      final visibleW = max(1, curW - appCropLeft - appCropRight);
      final visibleH = max(1, curH - appCropTop - appCropBottom);
      final padX = max(0.0, (size.width - visibleW * _scale) / 2.0);
      final padY = max(0.0, (size.height - visibleH * _scale) / 2.0);
      _x = padX - appCropLeft * _scale;
      _y = padY - appCropTop * _scale;
      return;
    }
    final alignTopLeft =
        (isSingleAppMode && !isSingleAppTempFullScreen) && isAlignToTopLeft;
    final alignToTop = bind.mainGetLocalOption(key: 'align_to_top') == 'Y' ||
        bind.mainGetLocalOption(key: 'align_to_top_for_tablet') == 'Y';
    if (alignTopLeft) {
      _x = 0;
      _y = 0;
    } else {
      _x = (size.width - displayWidth * _scale) / 2;
      if (alignToTop) {
        _y = 0;
      } else {
        _y = (size.height - displayHeight * _scale) / 2;
      }
    }
    if (isMobile && !alignTopLeft) {
      _moveToCenterCursor();
    }
  }

  tryUpdateScrollStyle(Duration duration, String? style) async {
    if (_scrollStyle == ScrollStyle.scrollauto) return;
    style ??= await bind.sessionGetViewStyle(sessionId: sessionId);
    if (style != kRemoteViewStyleOriginal && style != kRemoteViewStyleCustom) {
      return;
    }

    _resetScroll();

    Future.delayed(duration, () async {
      updateScrollPercent();
    });
  }

  Future<void> updateScrollStyle() async {
    final style = await bind.sessionGetScrollStyle(sessionId: sessionId);

    _scrollStyle =
        style != null ? ScrollStyle.fromString(style) : ScrollStyle.scrollauto;

    if (_scrollStyle != ScrollStyle.scrollauto) {
      _resetScroll();
    }

    notifyListeners();
  }

  Future<void> initializeEdgeScrollEdgeThickness() async {
    final savedValue =
        await bind.sessionGetEdgeScrollEdgeThickness(sessionId: sessionId);

    if (savedValue != null) {
      _edgeScrollEdgeThickness = savedValue;
    }
  }

  void updateEdgeScrollEdgeThickness(int newThickness) {
    _edgeScrollEdgeThickness = newThickness;
    notifyListeners();
  }

  void update(double x, double y, double scale) {
    _x = x;
    _y = y;
    _scale = scale;
    notifyListeners();
  }

  bool get cursorEmbedded =>
      parent.target?.ffiModel._pi.cursorEmbedded ?? false;

  int getDisplayWidth() {
    final defaultWidth = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayWidth
        : kMobileDefaultDisplayWidth;
    return parent.target?.ffiModel.rect?.width.toInt() ?? defaultWidth;
  }

  int getDisplayHeight() {
    final defaultHeight = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayHeight
        : kMobileDefaultDisplayHeight;
    return parent.target?.ffiModel.rect?.height.toInt() ?? defaultHeight;
  }

  static double get windowBorderWidth => stateGlobal.windowBorderWidth.value;
  static double get tabBarHeight => stateGlobal.tabBarHeight;

  void activateLocalCursor() {
    if (isDesktop || isWebDesktop) {
      try {
        RemoteCursorMovedState.find(id).value = false;
      } catch (e) {
        //
      }
    }
  }

  void updateLocalCursor(double x, double y) {
    // If keyboard is not permitted, do not move cursor when mouse is moving.
    if (parent.target != null && parent.target!.ffiModel.keyboard) {
      // Draw cursor if is not desktop.
      if (!(isDesktop || isWebDesktop)) {
        parent.target!.cursorModel.moveLocal(x, y);
      } else {
        try {
          RemoteCursorMovedState.find(id).value = false;
        } catch (e) {
          //
        }
      }
    }
  }

  void moveDesktopMouse(double x, double y) {
    if (size.width == 0 || size.height == 0) {
      return;
    }
    if (isSingleAppMode && !allowSingleAppZoom && !isSingleAppTempFullScreen) {
      return;
    }

    // On mobile platforms, move the canvas with the cursor.
    final dw = getDisplayWidth() * _scale;
    final dh = getDisplayHeight() * _scale;
    var dxOffset = 0;
    var dyOffset = 0;
    try {
      if (dw > size.width) {
        dxOffset = (x - dw * (x / size.width) - _x).toInt();
      }
      if (dh > size.height) {
        dyOffset = (y - dh * (y / size.height) - _y).toInt();
      }
    } catch (e) {
      debugPrintStack(
          label:
              '(x,y) ($x,$y), (_x,_y) ($_x,$_y), _scale $_scale, display size (${getDisplayWidth()},${getDisplayHeight()}), size $size, , $e');
      return;
    }

    _x += dxOffset;
    _y += dyOffset;
    if (dxOffset != 0 || dyOffset != 0) {
      notifyListeners();
    }
  }

  void initializeEdgeScrollFallback(TickerProvider tickerProvider) {
    _edgeScrollFallbackState = EdgeScrollFallbackState(this, tickerProvider);
  }

  void disableEdgeScroll() {
    _edgeScrollState = EdgeScrollState.inactive;
    cancelEdgeScroll();
  }

  void rearmEdgeScroll() {
    _edgeScrollState = EdgeScrollState.armed;
  }

  void cancelEdgeScroll() {
    _edgeScrollFallbackState.stop();
  }

  (Vector2, Vector2) getScrollInfo() {
    final scrollPixel = Vector2(
        _horizontal.hasClients ? _horizontal.position.pixels : 0,
        _vertical.hasClients ? _vertical.position.pixels : 0);

    final max = Vector2(
        _horizontal.hasClients ? _horizontal.position.maxScrollExtent : 0,
        _vertical.hasClients ? _vertical.position.maxScrollExtent : 0);

    return (scrollPixel, max);
  }

  void edgeScrollMouse(double x, double y) async {
    if ((_edgeScrollState == EdgeScrollState.inactive) ||
        (size.width == 0 || size.height == 0) ||
        !(_horizontal.hasClients || _vertical.hasClients)) {
      return;
    }

    if (_edgeScrollState == EdgeScrollState.armed) {
      // Edge scroll is armed to become active once the cursor
      // is observed within the rectangle interior to the
      // edge scroll regions. If the user has just moved the
      // cursor in from outside of the window, edge scrolling
      // doesn't happen yet.
      final clientArea = Rect.fromLTWH(0, 0, size.width, size.height);

      final innerZone = clientArea.deflate(_edgeScrollEdgeThickness.toDouble());

      if (innerZone.contains(Offset(x, y))) {
        _edgeScrollState = EdgeScrollState.active;
      } else {
        // Not yet.
        return;
      }
    }

    var dxOffset = 0.0;
    var dyOffset = 0.0;

    if (x < _edgeScrollEdgeThickness) {
      dxOffset = x - _edgeScrollEdgeThickness;
    } else if (x >= size.width - _edgeScrollEdgeThickness) {
      dxOffset = x - (size.width - _edgeScrollEdgeThickness);
    }

    if (y < _edgeScrollEdgeThickness) {
      dyOffset = y - _edgeScrollEdgeThickness;
    } else if (y >= size.height - _edgeScrollEdgeThickness) {
      dyOffset = y - (size.height - _edgeScrollEdgeThickness);
    }

    var encroachment = Vector2(dxOffset, dyOffset);

    var (scrollPixel, max) = getScrollInfo();

    encroachment.clamp(-scrollPixel, max - scrollPixel);

    if (encroachment.length2 == 0) {
      _edgeScrollFallbackState.stop();
    } else {
      var bumpAmount = -encroachment;

      // Round away from 0: this ensures that the mouse will be bumped clear of
      // whichever edge scroll zone(s) it is in
      bumpAmount.x += bumpAmount.x.sign * 0.5;
      bumpAmount.y += bumpAmount.y.sign * 0.5;

      var bumpMouseSucceeded = _bumpMouseIsWorking &&
          (await rustDeskWinManager.call(WindowType.Main, kWindowBumpMouse,
                  {"dx": bumpAmount.x.round(), "dy": bumpAmount.y.round()}))
              .result;

      if (bumpMouseSucceeded) {
        performEdgeScroll(encroachment);
      } else {
        // If we can't BumpMouse, then we switch to slower scrolling with autorepeat

        // Don't keep hammering BumpMouse if it's not working.
        _bumpMouseIsWorking = false;

        // Keep scrolling as long as the user is overtop of an edge.
        _edgeScrollFallbackState.setEncroachment(encroachment);
        _edgeScrollFallbackState.start();
      }
    }
  }

  void performEdgeScroll(Vector2 delta) {
    var (scrollPixel, max) = getScrollInfo();

    scrollPixel += delta;

    scrollPixel.clamp(Vector2.zero(), max);

    var scrollPixelPercent = scrollPixel.clone();

    scrollPixelPercent.divide(max);
    scrollPixelPercent.scale(100.0);

    setScrollPercent(scrollPixelPercent.x, scrollPixelPercent.y);
    pushScrollPositionToUI(scrollPixel.x, scrollPixel.y);

    notifyListeners();
  }

  panX(double dx) {
    if (isSingleAppMode && !allowSingleAppZoom && !isSingleAppTempFullScreen) {
      return;
    }
    _x += dx;
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  resetOffset() {
    if (isWebDesktop) {
      updateViewStyle();
    } else {
      _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
    }
    notifyListeners();
  }

  panY(double dy) {
    if (isSingleAppMode && !allowSingleAppZoom && !isSingleAppTempFullScreen) {
      return;
    }
    _y += dy;
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  // mobile only
  updateScale(double v, Offset focalPoint) {
    if (isSingleAppMode && !allowSingleAppZoom && !isSingleAppTempFullScreen) {
      return;
    }
    if (parent.target?.imageModel.image == null &&
        !RdpManager.instance.isActive.value) return;
    final s = _scale;
    _scale *= v;
    double maxs = parent.target?.imageModel.maxScale ?? 1;
    double mins = parent.target?.imageModel.minScale ?? 1;
    if (isSingleAppTempFullScreen) {
      maxs = max(4.0, maxs * 2.5);
      mins = min(mins, 0.1);
    }
    if (_scale > maxs) _scale = maxs;
    if (_scale < mins) _scale = mins;
    // (focalPoint.dx - _x_1) / s1 + displayOriginX = (focalPoint.dx - _x_2) / s2 + displayOriginX
    // _x_2 = focalPoint.dx - (focalPoint.dx - _x_1) / s1 * s2
    _x = focalPoint.dx - (focalPoint.dx - _x) / s * _scale;
    final adjust = getAdjustY();
    // (focalPoint.dy - _y_1 - adjust) / s1 + displayOriginY = (focalPoint.dy - _y_2 - adjust) / s2 + displayOriginY
    // _y_2 = focalPoint.dy - adjust - (focalPoint.dy - _y_1 - adjust) / s1 * s2
    _y = focalPoint.dy - adjust - (focalPoint.dy - _y - adjust) / s * _scale;
    if (isMobile) {
      isMobileCanvasChanged = true;
    }
    notifyListeners();
  }

  // For reset canvas to the last view style
  reset() {
    isSingleAppTempFullScreen = false;
    _scale = _lastViewStyle.scale;
    _devicePixelRatio = ui.window.devicePixelRatio;
    if (kIgnoreDpi && _lastViewStyle.style == kRemoteViewStyleOriginal) {
      _scale = 1.0 / _devicePixelRatio;
    }
    _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
    bind.sessionSetViewStyle(sessionId: sessionId, value: _lastViewStyle.style);
    notifyListeners();
  }

  clear() {
    _x = 0;
    _y = 0;
    _scale = 1.0;
    _lastViewStyle = ViewStyle.defaultViewStyle();
    _timerMobileFocusCanvasCursor?.cancel();
    _timerMobileRestoreCanvasOffset?.cancel();
    _offsetBeforeMobileSoftKeyboard = null;
    _scaleBeforeMobileSoftKeyboard = null;
    _isSingleAppMode = false;
    _startMenuOpen.value = false;
    selectedAppMinimized.value = false;
    selectedAppClosed.value = false;
  }

  updateScrollPercent() {
    final percentX = _horizontal.hasClients
        ? _horizontal.position.extentBefore /
            (_horizontal.position.extentBefore +
                _horizontal.position.extentInside +
                _horizontal.position.extentAfter)
        : 0.0;
    final percentY = _vertical.hasClients
        ? _vertical.position.extentBefore /
            (_vertical.position.extentBefore +
                _vertical.position.extentInside +
                _vertical.position.extentAfter)
        : 0.0;
    setScrollPercent(percentX, percentY);
  }

  void mobileFocusCanvasCursor() {
    _timerMobileFocusCanvasCursor?.cancel();
    // With auto-popup enabled the cursor is kept above the keyboard by
    // _adjustCanvasForTextCursor (honoring the user-configured cursor margin);
    // centering the canvas here would fight that adjustment. This applies to
    // phones and tablets alike now that the keyboard always floats above the
    // canvas instead of squeezing it.
    if (bind.mainGetLocalOption(key: 'auto_popup_keyboard_on_text') == 'true') {
      return;
    }
    _timerMobileFocusCanvasCursor =
        Timer(Duration(milliseconds: 100), () async {
      updateSize();
      _resetCanvasOffset(getDisplayWidth(), getDisplayHeight());
      notifyListeners();
    });
  }

  void saveMobileOffsetBeforeSoftKeyboard() {
    _timerMobileRestoreCanvasOffset?.cancel();
    if (_offsetBeforeMobileSoftKeyboard == null) {
      _offsetBeforeMobileSoftKeyboard = Offset(_x, _y);
      _scaleBeforeMobileSoftKeyboard = _scale;
    }
  }

  void pushCanvasAboveKeyboard(double keyboardHeight, {bool alignLeft = true}) {
    if (keyboardHeight <= 0) return;
    saveMobileOffsetBeforeSoftKeyboard();

    final mediaData = MediaQueryData.fromView(ui.window);
    final screenH = mediaData.size.height;
    final keyboardTop = screenH - keyboardHeight;

    final imgH = parent.target?.imageModel.image?.height ?? getDisplayHeight();
    final totalH = imgH > 0 ? imgH : getDisplayHeight();
    final s = _scale > 0 ? _scale : 1.0;
    final visibleBottom = (totalH - appCropBottom) * s;

    // 将底端（Windows任务栏与开始菜单所在区域）推到软键盘顶端正上方，留 4px 间隙
    final targetY = keyboardTop - 4.0 - visibleBottom;

    _y = targetY;
    if (alignLeft) {
      _x = 0.0; // 调整在最左下角：横向紧贴屏幕最左侧（完全展示开始菜单图标与搜索框）
    }
    isMobileCanvasChanged = true;
    notifyListeners();
  }

  double _computeStartMenuZoomScale(
      double availW, double availH, int remoteW, int remoteH) {
    final regionW = min(800, max(1, remoteW));
    final regionH = min(1200, max(1, remoteH));
    if (availW <= 0 || availH <= 0) {
      return _scale > 0 ? _scale : 1.0;
    }
    return min(availW / regionW, availH / regionH);
  }

  void pushCanvasToRemoteBottomLeft(double keyboardHeight) {
    if (keyboardHeight <= 0) return;
    saveMobileOffsetBeforeSoftKeyboard();

    final mediaData = MediaQueryData.fromView(ui.window);
    final screenW = mediaData.size.width;
    final screenH = mediaData.size.height;
    final keyboardTop = screenH - keyboardHeight;

    final imgW = parent.target?.imageModel.image?.width ?? 0;
    final imgH = parent.target?.imageModel.image?.height ?? 0;
    final curW = imgW > 0 ? imgW : getDisplayWidth();
    final curH = imgH > 0 ? imgH : getDisplayHeight();
    final adjust = getAdjustY();
    if (startMenuOpen && curW > 0 && curH > 0) {
      final availH = max(100.0, keyboardTop - 4.0 - adjust - mediaData.padding.top);
      _scale = _computeStartMenuZoomScale(screenW, availH, curW, curH);
    }
    final dh = curH > 0 ? curH.toDouble() : getDisplayHeight().toDouble();
    final s = _scale > 0 ? _scale : 1.0;
    // 强制将远程桌面的最左下角（田字标与任务栏所在区域）推到软键盘正上方
    _x = 0.0;
    _y = keyboardTop - 4.0 - adjust - (dh * s);
    isMobileCanvasChanged = true;
    notifyListeners();
  }

  void adjustForKeyboardAboveCursor(
      {required double keyboardTop, required double margin}) {
    final cursorModel = parent.target?.cursorModel;
    if (cursorModel == null) return;
    final cursorImg = cursorModel.image;
    final cursorH = (cursorImg != null && cursorImg.height > 0)
        ? cursorImg.height.toDouble()
        : 24.0;
    final cursorHotY = cursorModel.hoty;
    final cursorRemoteBottom = cursorModel.y - cursorHotY + cursorH;
    final adjust = getAdjustY();
    final s = _scale;
    final currentCursorScreenBottom = cursorRemoteBottom * s + _y + adjust;
    final targetCursorScreenBottom = keyboardTop - margin;

    // 如果当前光标底端已在键盘上方且留有安全距离（空间放得下），画面完全不挪动，直接弹出键盘
    if (currentCursorScreenBottom <= targetCursorScreenBottom) {
      return;
    }

    // 空间放不下（光标会被键盘遮挡或距离太近）时，按物理屏幕像素差值向上平移画面
    final shiftNeeded = currentCursorScreenBottom - targetCursorScreenBottom;
    saveMobileOffsetBeforeSoftKeyboard();
    _y -= shiftNeeded;
    isMobileCanvasChanged = true;
    notifyListeners();
  }

  void restoreMobileOffsetAfterSoftKeyboard() {
    _timerMobileRestoreCanvasOffset?.cancel();
    _timerMobileFocusCanvasCursor?.cancel();
    final targetOffset = _offsetBeforeMobileSoftKeyboard;
    if (targetOffset == null) {
      return;
    }
    _timerMobileRestoreCanvasOffset = Timer(Duration(milliseconds: 100), () {
      updateSize();
      // 恢复软键盘弹出前的横向与纵向偏移（恢复单程序裁剪的居中/左偏移）
      _x = targetOffset.dx;
      _y = targetOffset.dy;
      _offsetBeforeMobileSoftKeyboard = null;
      _scaleBeforeMobileSoftKeyboard = null;
      notifyListeners();
    });
  }

  // mobile only
  // Move the canvas to make the cursor visible(center) on the screen.
  void _moveToCenterCursor() {
    Rect? imageRect = parent.target?.ffiModel.rect;
    if (imageRect == null) {
      // unreachable
      return;
    }
    final maxX = 0.0;
    final minX = _size.width + (imageRect.left - imageRect.right) * _scale;
    final maxY = 0.0;
    final minY = _size.height + (imageRect.top - imageRect.bottom) * _scale;
    Offset offsetToCenter =
        parent.target?.cursorModel.getCanvasOffsetToCenterCursor() ??
            Offset.zero;
    if (minX < 0) {
      _x = min(max(offsetToCenter.dx, minX), maxX);
    } else {
      // _size.width > (imageRect.right, imageRect.left) * _scale, we should not change _x
    }
    if (minY < 0) {
      _y = min(max(offsetToCenter.dy, minY), maxY);
    } else {
      // _size.height > (imageRect.bottom - imageRect.top) * _scale, , we should not change _y
    }
  }
}

// data for cursor
class CursorData {
  final String peerId;
  final String id;
  final img2.Image image;
  double scale;
  Uint8List? data;
  final double hotxOrigin;
  final double hotyOrigin;
  double hotx;
  double hoty;
  final int width;
  final int height;
  final bool isTextHint;

  CursorData({
    required this.peerId,
    required this.id,
    required this.image,
    required this.scale,
    required this.data,
    required this.hotxOrigin,
    required this.hotyOrigin,
    required this.width,
    required this.height,
    this.isTextHint = false,
  })  : hotx = hotxOrigin * scale,
        hoty = hotxOrigin * scale;

  int _doubleToInt(double v) => (v * 10e6).round().toInt();

  double _checkUpdateScale(double scale) {
    double oldScale = this.scale;
    if (scale != 1.0) {
      // Update data if scale changed.
      final tgtWidth = (width * scale).toInt();
      final tgtHeight = (width * scale).toInt();
      if (tgtWidth < kMinCursorSize || tgtHeight < kMinCursorSize) {
        double sw = kMinCursorSize.toDouble() / width;
        double sh = kMinCursorSize.toDouble() / height;
        scale = sw < sh ? sh : sw;
      }
    }

    if (_doubleToInt(oldScale) != _doubleToInt(scale)) {
      if (isWindows) {
        data = img2
            .copyResize(
              image,
              width: (width * scale).toInt(),
              height: (height * scale).toInt(),
              interpolation: img2.Interpolation.average,
            )
            .getBytes(order: img2.ChannelOrder.bgra);
      } else {
        data = Uint8List.fromList(
          img2.encodePng(
            img2.copyResize(
              image,
              width: (width * scale).toInt(),
              height: (height * scale).toInt(),
              interpolation: img2.Interpolation.average,
            ),
          ),
        );
      }
    }

    this.scale = scale;
    hotx = hotxOrigin * scale;
    hoty = hotyOrigin * scale;
    return scale;
  }

  String updateGetKey(double scale) {
    scale = _checkUpdateScale(scale);
    return '${peerId}_${id}_${_doubleToInt(width * scale)}_${_doubleToInt(height * scale)}';
  }
}

const _forbiddenCursorPng =
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAMAAABEpIrGAAAAAXNSR0IB2cksfwAAAAlwSFlzAAALEwAACxMBAJqcGAAAAkZQTFRFAAAA2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4G2B4GWAwCAAAAAAAA2B4GAAAAMTExAAAAAAAA2B4G2B4G2B4GAAAAmZmZkZGRAQEBAAAA2B4G2B4G2B4G////oKCgAwMDag8D2B4G2B4G2B4Gra2tBgYGbg8D2B4G2B4Gubm5CQkJTwsCVgwC2B4GxcXFDg4OAAAAAAAA2B4G2B4Gz8/PFBQUAAAAAAAA2B4G2B4G2B4G2B4G2B4G2B4G2B4GDgIA2NjYGxsbAAAAAAAA2B4GFwMB4eHhIyMjAAAAAAAA2B4G6OjoLCwsAAAAAAAA2B4G2B4G2B4G2B4G2B4GCQEA4ODgv7+/iYmJY2NjAgICAAAA9PT0Ojo6AAAAAAAAAAAA+/v7SkpKhYWFr6+vAAAAAAAA8/PzOTk5ERER9fX1KCgoAAAAgYGBKioqAAAAAAAApqamlpaWAAAAAAAAAAAAAAAAAAAAAAAALi4u/v7+GRkZAAAAAAAAAAAAAAAAAAAAfn5+AAAAAAAAV1dXkJCQAAAAAAAAAQEBAAAAAAAAAAAA7Hz6BAAAAMJ0Uk5TAAIWEwEynNz6//fVkCAatP2fDUHs6cDD8d0mPfT5fiEskiIR584A0gejr3AZ+P4plfALf5ZiTL85a4ziD6697fzN3UYE4v/4TwrNHuT///tdRKZh///+1U/ZBv///yjb///eAVL//50Cocv//6oFBbPvpGZCbfT//7cIhv///8INM///zBEcWYSZmO7//////1P////ts/////8vBv//////gv//R/z///QQz9sevP///2waXhNO/+fc//8mev/5gAe2r90MAAAByUlEQVR4nGNggANGJmYWBpyAlY2dg5OTi5uHF6s0H78AJxRwCAphyguLgKRExcQlQLSkFLq8tAwnp6ycPNABjAqKQKNElVDllVU4OVVhVquJA81Q10BRoAkUUYbJa4Edoo0sr6PLqaePLG/AyWlohKTAmJPTBFnelAFoixmSAnNOTgsUeQZLTk4rJAXWnJw2EHlbiDyDPCenHZICe04HFrh+RydnBgYWPU5uJAWinJwucPNd3dw9GDw5Ob2QFHBzcnrD7ffx9fMPCOTkDEINhmC4+3x8Q0LDwlEDIoKTMzIKKg9SEBIdE8sZh6SAJZ6Tkx0qD1YQkpCYlIwclCng0AXLQxSEpKalZyCryATKZwkhKQjJzsnNQ1KQXwBUUVhUXBJYWgZREFJeUVmFpMKlWg+anmqgCkJq6+obkG1pLEBTENLU3NKKrIKhrb2js8u4G6Kgpze0r3/CRAZMAHbkpJDJU6ZMmTqtFbuC6TNmhsyaMnsOFlmwgrnzpsxfELJwEXZ5Bp/FS3yWLlsesmLlKuwKVk9Ys5Zh3foN0zduwq5g85atDAzbpqSGbN9RhV0FGOzctWH3lD14FOzdt3H/gQw8Cg4u2gQPAwBYDXXdIH+wqAAAAABJRU5ErkJggg==';
const _defaultCursorPng =
    'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAAXNSR0IArs4c6QAAAARzQklUCAgICHwIZIgAAAFmSURBVFiF7dWxSlxREMbx34QFDRowYBchZSxSCWlMCOwD5FGEFHap06UI7KPsAyyEEIQFqxRaCqYTsqCJFsKkuAeRXb17wrqV918dztw55zszc2fo6Oh47MR/e3zO1/iAHWmznHKGQwx9ip/LEbCfazbsoY8j/JLOhcC6sCW9wsjEwJf483AC9nPNc1+lFRwI13d+l3rYFS799rFGxJMqARv2pBXh+72XQ7gWvklPS7TmMl9Ak/M+DqrENvxAv/guKKApuKPWl0/TROK4+LbSqzhuB+OZ3fRSeFPWY+Fkyn56Y29hfgTSpnQ+s98cvorVey66uPlNFxKwZOYLCGfCs5n9NMYVrsp6mvXSoFqpqYFDvMBkStgJJe93dZOwVXxbqUnBENulydSReqUrDhcX0PT2EXarBYS3GNXMhboinBgIl9K71kg0L3+PvyYGdVpruT2MwrF0iotiXfIwus0Dj+OOjo6Of+e7ab74RkpgAAAAAElFTkSuQmCC';

const kPreForbiddenCursorId = "-2";
final preForbiddenCursor = PredefinedCursor(
  png: _forbiddenCursorPng,
  id: kPreForbiddenCursorId,
);
const kPreDefaultCursorId = "-1";
final preDefaultCursor = PredefinedCursor(
  png: _defaultCursorPng,
  id: kPreDefaultCursorId,
  hotxGetter: (double w) => w / 2,
  hotyGetter: (double h) => h / 2,
);

class PredefinedCursor {
  ui.Image? _image;
  img2.Image? _image2;
  CursorData? _cache;
  String png;
  String id;
  double Function(double)? hotxGetter;
  double Function(double)? hotyGetter;

  PredefinedCursor(
      {required this.png, required this.id, this.hotxGetter, this.hotyGetter}) {
    init();
  }

  ui.Image? get image => _image;
  CursorData? get cache => _cache;

  init() {
    _image2 = img2.decodePng(base64Decode(png));
    if (_image2 != null) {
      // The png type of forbidden cursor image is `PngColorType.indexed`.
      if (id == kPreForbiddenCursorId) {
        _image2 = _image2!.convert(format: img2.Format.uint8, numChannels: 4);
      }

      () async {
        final defaultImg = _image2!;
        // This function is called only one time, no need to care about the performance.
        Uint8List data = defaultImg.getBytes(order: img2.ChannelOrder.rgba);
        _image?.dispose();
        _image = await img.decodeImageFromPixels(
            data, defaultImg.width, defaultImg.height, ui.PixelFormat.rgba8888);
        if (_image == null) {
          print("decodeImageFromPixels failed, pre-defined cursor $id");
          return;
        }
        double scale = 1.0;
        if (isWindows) {
          data = _image2!.getBytes(order: img2.ChannelOrder.bgra);
        } else {
          data = Uint8List.fromList(img2.encodePng(_image2!));
        }

        _cache = CursorData(
          peerId: '',
          id: id,
          image: _image2!.clone(),
          scale: scale,
          data: data,
          hotxOrigin:
              hotxGetter != null ? hotxGetter!(_image2!.width.toDouble()) : 0,
          hotyOrigin:
              hotyGetter != null ? hotyGetter!(_image2!.height.toDouble()) : 0,
          width: _image2!.width,
          height: _image2!.height,
        );
      }();
    }
  }
}

class CursorModel with ChangeNotifier {
  ui.Image? _image;
  final _images = <String, Tuple3<ui.Image, double, double>>{};
  CursorData? _cache;
  final _cacheMap = <String, CursorData>{};
  final _cacheKeys = <String>{};
  double _x = -10000;
  double _y = -10000;
  // int.parse(evt['id']) may cause FormatException
  // So we use String here.
  String _id = "-1";
  double _hotx = 0;
  double _hoty = 0;
  double _displayOriginX = 0;
  double _displayOriginY = 0;
  DateTime? _firstUpdateMouseTime;
  Rect? _windowRect;
  List<RemoteWindowCoords> _remoteWindowCoords = [];
  bool gotMouseControl = true;
  DateTime _lastPeerMouse = DateTime.now()
      .subtract(Duration(milliseconds: 3000 * kMouseControlTimeoutMSec));
  String peerId = '';
  WeakReference<FFI> parent;

  final _isTextCursor = false.obs;
  RxBool get isTextCursor => _isTextCursor;

  void _checkIsTextCursor() {
    if (_cache != null) {
      if (_cache!.isTextHint) {
        if (!_isTextCursor.value) {
          _isTextCursor.value = true;
        }
        return;
      }
      final isIbeam = _detectIsIbeam(_cache!);
      if (_isTextCursor.value != isIbeam) {
        _isTextCursor.value = isIbeam;
      }
    } else {
      if (_isTextCursor.value) {
        _isTextCursor.value = false;
      }
    }
  }

  static bool _detectIsIbeam(CursorData data) {
    if (data.width <= 0 || data.height <= 0) return false;
    final img = data.image;
    int minX = img.width, maxX = 0;
    int minY = img.height, maxY = 0;
    int nonTrans = 0;
    for (int y = 0; y < img.height; y++) {
      for (int x = 0; x < img.width; x++) {
        final p = img.getPixel(x, y);
        // Count both opaque pixels and FreeRDP inverted-XOR monochrome pixels (a==0, rgb>30)
        final visible = p.a > 30 || (p.a == 0 && (p.r > 30 || p.g > 30 || p.b > 30));
        if (visible) {
          nonTrans++;
          if (x < minX) minX = x;
          if (x > maxX) maxX = x;
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
        }
      }
    }
    if (nonTrans == 0) return false;
    final activeW = maxX - minX + 1;
    final activeH = maxY - minY + 1;
    final midX = (minX + maxX) / 2.0;
    final midY = (minY + maxY) / 2.0;
    final maxHotDx = max(6.0, activeW * 0.45);
    final maxHotDy = max(8.0, activeH * 0.4);
    if ((data.hotxOrigin - midX).abs() > maxHotDx ||
        (data.hotyOrigin - midY).abs() > maxHotDy) {
      return false;
    }
    return activeH >= 10 && activeW <= 48 && (activeH / activeW) >= 1.15;
  }

  // Only for mobile, touch mode
  // To block touch event above the KeyHelpTools
  //
  // A better way is to not listen events from the KeyHelpTools.
  // But we're now using a Container(child: Stack(...)) to wrap the KeyHelpTools,
  // and the listener is on the Container.
  Rect? _keyHelpToolsRect;
  // `lastIsBlocked` is only used in common/widgets/remote_input.dart -> _RawTouchGestureDetectorRegionState -> onDoubleTap()
  // Because onDoubleTap() doesn't have the `event` parameter, we can't get the touch event's position.
  bool _lastIsBlocked = false;
  bool _lastKeyboardIsVisible = false;

  bool get lastKeyboardIsVisible => _lastKeyboardIsVisible;

  Rect? get keyHelpToolsRectToAdjustCanvas =>
      (_lastKeyboardIsVisible && !isAndroid) ? _keyHelpToolsRect : null;
  // The blocked rect is used to block the pointer/touch events in the remote page.
  final List<Rect> _blockedRects = [];
  // Used in shouldBlock().
  // _blockEvents is a flag to block pointer/touch events on the remote image.
  // It is set to true to prevent accidental touch events in the following scenarios:
  //   1. In floating mouse mode, when the scroll circle is shown.
  //   2. In floating mouse widgets mode, when the left/right buttons are moving.
  //   3. In floating mouse widgets mode, when using the virtual joystick.
  // When _blockEvents is true, all pointer/touch events are blocked regardless of the contents of _blockedRects.
  // _blockedRects contains specific rectangular regions where events are blocked; these are checked when _blockEvents is false.
  // In summary: _blockEvents acts as a global block, while _blockedRects provides fine-grained blocking.
  bool _blockEvents = false;
  List<Rect> get blockedRects => List.unmodifiable(_blockedRects);

  Timer? _blockEventsResetTimer;

  set blockEvents(bool v) {
    _blockEvents = v;
    _blockEventsResetTimer?.cancel();
    _blockEventsResetTimer = null;
    if (v) {
      // Android may drop the pointer-up/cancel event at the physical screen
      // edge. A permanently set global block makes CursorModel.move() fail
      // for every gesture, freezing the remote cursor for good. Fall back to
      // a timed release so a dropped event can never lock input forever.
      _blockEventsResetTimer = Timer(const Duration(seconds: 4), () {
        _blockEvents = false;
        _blockEventsResetTimer = null;
      });
    }
  }

  keyHelpToolsVisibilityChanged(Rect? rect, bool keyboardIsVisible) {
    _keyHelpToolsRect = rect;
    if (rect == null) {
      _lastIsBlocked = false;
    } else {
      // Block the touch event is safe here.
      // `lastIsBlocked` is only used in onDoubleTap() to block the touch event from the KeyHelpTools.
      // `lastIsBlocked` will be set when the cursor is moving or touch somewhere else.
      _lastIsBlocked = true;
    }
    if (isMobile && _lastKeyboardIsVisible != keyboardIsVisible) {
      if (keyboardIsVisible) {
        parent.target?.canvasModel.saveMobileOffsetBeforeSoftKeyboard();
        parent.target?.canvasModel.mobileFocusCanvasCursor();
        parent.target?.canvasModel.isMobileCanvasChanged = false;
      } else {
        parent.target?.canvasModel.restoreMobileOffsetAfterSoftKeyboard();
      }
    }
    _lastKeyboardIsVisible = keyboardIsVisible;
  }

  addBlockedRect(Rect rect) {
    _blockedRects.add(rect);
  }

  removeBlockedRect(Rect rect) {
    _blockedRects.remove(rect);
  }

  get lastIsBlocked => _lastIsBlocked;

  ui.Image? get image => _image;
  CursorData? get cache => _cache;

  double get x => _x - _displayOriginX;
  double get y => _y - _displayOriginY;

  double get devicePixelRatio => parent.target!.canvasModel.devicePixelRatio;

  Offset get offset => Offset(_x, _y);

  double get hotx => _hotx;
  double get hoty => _hoty;

  set id(String id) => _id = id;

  bool get isPeerControlProtected =>
      DateTime.now().difference(_lastPeerMouse).inMilliseconds <
      kMouseControlTimeoutMSec;

  bool isConnIn2Secs() {
    if (_firstUpdateMouseTime == null) {
      _firstUpdateMouseTime = DateTime.now();
      return true;
    } else {
      return DateTime.now().difference(_firstUpdateMouseTime!).inSeconds < 2;
    }
  }

  CursorModel(this.parent);

  Set<String> get cachedKeys => _cacheKeys;
  addKey(String key) => _cacheKeys.add(key);

  // remote physical display coordinate
  // For update pan (mobile), onOneFingerPanStart, onOneFingerPanUpdate, onHoldDragUpdate
  Rect getVisibleRect() {
    final size = parent.target?.canvasModel.getSize() ??
        MediaQueryData.fromView(ui.window).size;
    final xoffset = parent.target?.canvasModel.x ?? 0;
    final yoffset = parent.target?.canvasModel.y ?? 0;
    final scale = parent.target?.canvasModel.scale ?? 1;
    final x0 = _displayOriginX - xoffset / scale;
    final y0 = _displayOriginY - yoffset / scale;
    return Rect.fromLTWH(x0, y0, size.width / scale, size.height / scale);
  }

  Offset getCanvasOffsetToCenterCursor() {
    // Cursor should be at the center of the visible rect.
    // _x = rect.left + rect.width / 2
    // _y = rect.right + rect.height / 2
    // See `getVisibleRect()`
    // _x = _displayOriginX - xoffset / scale + size.width / scale * 0.5;
    // _y = _displayOriginY - yoffset / scale + size.height / scale * 0.5;
    final size = parent.target?.canvasModel.getSize() ??
        MediaQueryData.fromView(ui.window).size;
    final xoffset = (_displayOriginX - _x) * scale + size.width * 0.5;
    final yoffset = (_displayOriginY - _y) * scale + size.height * 0.5;
    return Offset(xoffset, yoffset);
  }

  get scale => parent.target?.canvasModel.scale ?? 1.0;

  // mobile Soft keyboard, block touch event from the KeyHelpTools
  shouldBlock(double x, double y) {
    if (_blockEvents) {
      return true;
    }
    final offset = Offset(x, y);
    for (final rect in _blockedRects) {
      if (isPointInRect(offset, rect)) {
        return true;
      }
    }

    // For help tools rectangle, only block touch event when in touch mode.
    if (!(parent.target?.ffiModel.touchMode ?? false)) {
      return false;
    }
    if (_keyHelpToolsRect != null &&
        isPointInRect(offset, _keyHelpToolsRect!)) {
      return true;
    }
    return false;
  }

  // For touch mode
  Future<bool> move(double x, double y) async {
    if (shouldBlock(x, y)) {
      _lastIsBlocked = true;
      return false;
    }
    _lastIsBlocked = false;
    if (!_moveLocalIfInRemoteRect(x, y)) {
      return false;
    }
    await parent.target?.inputModel.moveMouse(_x, _y);
    return true;
  }

  Future<void> syncCursorPosition() async {
    await parent.target?.inputModel.moveMouse(_x, _y);
  }

  bool isInRemoteRect(Offset offset) {
    return getRemotePosInRect(offset) != null;
  }

  Offset? getRemotePosInRect(Offset offset) {
    final s = (scale as num) == 0 ? 1.0 : (scale as num).toDouble();
    final adjust = parent.target?.canvasModel.getAdjustY() ?? 0;
    final newPos = _getNewPos(offset.dx, offset.dy, adjust);

    // The gesture layer covers the whole window, but CanvasModel.getSize()
    // subtracts safe-area / keyboard / overlay insets and getVisibleRect() is
    // built from that smaller size. Rebuild the acceptance rect from the FULL
    // window size. Sizes are logical screen pixels, so they must be divided
    // by the canvas scale before being compared with remote coordinates:
    // adding the raw insets (as before) under-compensates whenever scale < 1,
    // which is the normal case when a 1920x1200 virtual display is fitted to
    // a tablet screen.
    final media = MediaQueryData.fromView(ui.window);
    final base = getVisibleRect();
    final visibleRect = Rect.fromLTWH(
      base.left - 0.5,
      base.top - adjust / s - 0.5,
      media.size.width / s + 1.0,
      media.size.height / s + 1.0,
    );
    if (!isPointInRect(newPos, visibleRect)) {
      return null;
    }
    final rect = parent.target?.ffiModel.rect;
    if (rect != null) {
      // Mouse mode never validates the remote rect: onTap() simply clicks at
      // the current cursor position, which is why a mouse can reach the
      // task/status bar while touch mode could not. Match that behaviour --
      // any tap inside the window is clamped into the display instead of being
      // dropped. Overlay widgets (toolbar, key-help, FAB) are already filtered
      // by CursorModel.shouldBlock() before this point.
      // rect.right/bottom are exclusive, so clamp into the last VALID pixel;
      // clamping to the boundary used to send out-of-range coordinates that
      // Windows silently ignored.
      // Match InputModel.getPointInRemoteRect(): Windows accepts
      // [0, width] / [0, height] (needed for edge snapping), other platforms
      // stop at the last pixel. Subtracting 1 on Windows kept the outermost
      // column/row out of reach.
      final isWindows =
          parent.target?.ffiModel.pi.platform == kPeerPlatformWindows;
      final maxX = rect.right - (isWindows ? 0 : 1);
      final maxY = rect.bottom - (isWindows ? 0 : 1);
      final clampedX = newPos.dx.clamp(rect.left, maxX);
      final clampedY = newPos.dy.clamp(rect.top, maxY);
      return Offset(clampedX, clampedY);
    }
    return newPos;
  }

  Offset _getNewPos(double x, double y, double adjust) {
    final xoffset = parent.target?.canvasModel.x ?? 0;
    final yoffset = parent.target?.canvasModel.y ?? 0;
    final newX = (x - xoffset) / scale + _displayOriginX;
    final newY = (y - yoffset - adjust) / scale + _displayOriginY;
    return Offset(newX, newY);
  }

  bool _moveLocalIfInRemoteRect(double x, double y) {
    final newPos = getRemotePosInRect(Offset(x, y));
    if (newPos == null) {
      return false;
    }
    _x = newPos.dx;
    _y = newPos.dy;
    notifyListeners();
    return true;
  }

  moveLocal(double x, double y, {double adjust = 0}) {
    final newPos = _getNewPos(x, y, adjust);
    _x = newPos.dx;
    _y = newPos.dy;
    notifyListeners();
  }

  reset() {
    _x = _displayOriginX;
    _y = _displayOriginY;
    parent.target?.inputModel.moveMouse(_x, _y);
    parent.target?.canvasModel.reset();
    notifyListeners();
  }

  updatePan(Offset delta, Offset localPosition, bool touchMode) async {
    if (touchMode) {
      await _handleTouchMode(delta, localPosition);
      return;
    }
    double dx = delta.dx;
    double dy = delta.dy;
    if (parent.target?.imageModel.image == null &&
        !RdpManager.instance.isActive.value) return;
    final scale = parent.target?.canvasModel.scale ?? 1.0;
    dx /= scale;
    dy /= scale;
    final r = getVisibleRect();
    var cx = r.center.dx;
    var cy = r.center.dy;
    var tryMoveCanvasX = false;
    final displayRect = parent.target?.ffiModel.rect;
    if (dx > 0) {
      final maxCanvasCanMove = _displayOriginX +
          (displayRect?.width ?? 1280) -
          r.right.roundToDouble();
      tryMoveCanvasX = _x + dx > cx && maxCanvasCanMove > 0;
      if (tryMoveCanvasX) {
        dx = min(dx, maxCanvasCanMove);
      } else {
        final maxCursorCanMove = r.right - _x;
        dx = min(dx, maxCursorCanMove);
      }
    } else if (dx < 0) {
      final maxCanvasCanMove = _displayOriginX - r.left.roundToDouble();
      tryMoveCanvasX = _x + dx < cx && maxCanvasCanMove < 0;
      if (tryMoveCanvasX) {
        dx = max(dx, maxCanvasCanMove);
      } else {
        final maxCursorCanMove = r.left - _x;
        dx = max(dx, maxCursorCanMove);
      }
    }
    var tryMoveCanvasY = false;
    if (dy > 0) {
      final mayCanvasCanMove = _displayOriginY +
          (displayRect?.height ?? 720) -
          r.bottom.roundToDouble();
      tryMoveCanvasY = _y + dy > cy && mayCanvasCanMove > 0;
      if (tryMoveCanvasY) {
        dy = min(dy, mayCanvasCanMove);
      } else {
        final mayCursorCanMove = r.bottom - _y;
        dy = min(dy, mayCursorCanMove);
      }
    } else if (dy < 0) {
      final mayCanvasCanMove = _displayOriginY - r.top.roundToDouble();
      tryMoveCanvasY = _y + dy < cy && mayCanvasCanMove < 0;
      if (tryMoveCanvasY) {
        dy = max(dy, mayCanvasCanMove);
      } else {
        final mayCursorCanMove = r.top - _y;
        dy = max(dy, mayCursorCanMove);
      }
    }

    if (dx == 0 && dy == 0) return;

    Point<double>? newPos;
    final rect = parent.target?.ffiModel.rect;
    if (rect == null) {
      // unreachable
      return;
    }
    newPos = InputModel.getPointInRemoteRect(
        false,
        parent.target?.ffiModel.pi.platform,
        kPointerEventKindMouse,
        kMouseEventTypeDefault,
        _x + dx,
        _y + dy,
        rect,
        buttons: kPrimaryButton);
    if (newPos == null) {
      return;
    }
    dx = newPos.x - _x;
    dy = newPos.y - _y;
    _x = newPos.x;
    _y = newPos.y;
    if (tryMoveCanvasX && dx != 0) {
      parent.target?.canvasModel.panX(-dx * scale);
    }
    if (tryMoveCanvasY && dy != 0) {
      parent.target?.canvasModel.panY(-dy * scale);
    }

    parent.target?.inputModel.moveMouse(_x, _y);
    notifyListeners();
  }

  bool _isInCurrentWindow(double x, double y) {
    final w = _windowRect!.width / devicePixelRatio;
    final h = _windowRect!.width / devicePixelRatio;
    return x >= 0 && y >= 0 && x <= w && y <= h;
  }

  _handleTouchMode(Offset delta, Offset localPosition) async {
    bool isMoved = false;
    if (_remoteWindowCoords.isNotEmpty &&
        _windowRect != null &&
        !_isInCurrentWindow(localPosition.dx, localPosition.dy)) {
      final coords = InputModel.findRemoteCoords(localPosition.dx,
          localPosition.dy, _remoteWindowCoords, devicePixelRatio);
      if (coords != null) {
        double x2 =
            (localPosition.dx - coords.relativeOffset.dx / devicePixelRatio) /
                coords.canvas.scale;
        double y2 =
            (localPosition.dy - coords.relativeOffset.dy / devicePixelRatio) /
                coords.canvas.scale;
        x2 += coords.cursor.offset.dx;
        y2 += coords.cursor.offset.dy;
        await parent.target?.inputModel.moveMouse(x2, y2);
        isMoved = true;
      }
    }
    if (!isMoved) {
      final rect = parent.target?.ffiModel.rect;
      if (rect == null) {
        // unreachable
        return;
      }

      Offset? movementInRect(double x, double y, Rect r) {
        final isXInRect = x >= r.left && x <= r.right;
        final isYInRect = y >= r.top && y <= r.bottom;
        if (!(isXInRect || isYInRect)) {
          return null;
        }
        if (x < r.left) {
          x = r.left;
        } else if (x > r.right) {
          x = r.right;
        }
        if (y < r.top) {
          y = r.top;
        } else if (y > r.bottom) {
          y = r.bottom;
        }
        return Offset(x, y);
      }

      final scale = parent.target?.canvasModel.scale ?? 1.0;
      var movement =
          movementInRect(_x + delta.dx / scale, _y + delta.dy / scale, rect);
      if (movement == null) {
        return;
      }
      movement = movementInRect(movement.dx, movement.dy, getVisibleRect());
      if (movement == null) {
        return;
      }

      _x = movement.dx;
      _y = movement.dy;
      await parent.target?.inputModel.moveMouse(_x, _y);
    }
    notifyListeners();
  }

  disposeImages() {
    _images.forEach((_, v) => v.item1.dispose());
    _images.clear();
  }

  updateCursorData(Map<String, dynamic> evt) async {
    final id = evt['id'];
    final hotx = double.parse(evt['hotx']);
    final hoty = double.parse(evt['hoty']);
    final width = int.parse(evt['width']);
    final height = int.parse(evt['height']);
    List<dynamic> colors = json.decode(evt['colors']);
    final rgba = Uint8List.fromList(colors.map((s) => s as int).toList());
    final image = await img.decodeImageFromPixels(
        rgba, width, height, ui.PixelFormat.rgba8888);
    if (image == null) {
      return;
    }
    final isTextHint = evt['is_text'] == 'true';
    if (await _updateCache(rgba, image, id, hotx, hoty, width, height,
        isTextHint: isTextHint)) {
      _images[id]?.item1.dispose();
      _images[id] = Tuple3(image, hotx, hoty);
    }

    // Update last cursor data.
    // Do not use the previous `image` and `id`, because `_id` may be changed.
    _updateCurData();
  }

  bool _rdpCursorHidden = false;
  bool get isRdpCursorHidden => _rdpCursorHidden;

  Future<void> updateRdpCursor(
    int mode,
    int w,
    int h,
    int hotX,
    int hotY,
    Uint8List? rgba,
  ) async {
    if (mode == 2) {
      // Windows hides pointer while typing — hide cursor without flashing to green dot or clearing text state
      if (!_rdpCursorHidden) {
        _rdpCursorHidden = true;
        notifyListeners();
      }
      return;
    }
    if (mode != 0 ||
        w <= 0 ||
        h <= 0 ||
        rgba == null ||
        rgba.length < w * h * 4) {
      _rdpCursorHidden = false;
      if (_isTextCursor.value) {
        _isTextCursor.value = false;
      }
      notifyListeners();
      return;
    }
    _rdpCursorHidden = false;
    final rgbaCopy = Uint8List.fromList(rgba);
    final image =
        await img.decodeImageFromPixels(rgbaCopy, w, h, ui.PixelFormat.rgba8888);
    if (image == null) return;
    final id = 'rdp_${w}_${h}_${hotX}_$hotY';
    final imgOrigin = img2.Image.fromBytes(
      width: w,
      height: h,
      bytes: rgbaCopy.buffer,
      order: img2.ChannelOrder.rgba,
    );
    final cache = CursorData(
      peerId: peerId,
      id: id,
      image: imgOrigin,
      scale: 1.0,
      data: rgbaCopy,
      hotxOrigin: hotX.toDouble(),
      hotyOrigin: hotY.toDouble(),
      width: w,
      height: h,
      isTextHint: false,
    );
    _id = id;
    _cacheMap[id] = cache;
    _images[id]?.item1.dispose();
    _images[id] = Tuple3(image, hotX.toDouble(), hotY.toDouble());
    _updateCurData();
  }

  Future<bool> _updateCache(
    Uint8List rgba,
    ui.Image image,
    String id,
    double hotx,
    double hoty,
    int w,
    int h, {
    bool isTextHint = false,
  }) async {
    Uint8List? data;
    img2.Image imgOrigin = img2.Image.fromBytes(
        width: w, height: h, bytes: rgba.buffer, order: img2.ChannelOrder.rgba);
    if (isWindows) {
      data = imgOrigin.getBytes(order: img2.ChannelOrder.bgra);
    } else {
      ByteData? imgBytes =
          await image.toByteData(format: ui.ImageByteFormat.png);
      if (imgBytes == null) {
        return false;
      }
      data = imgBytes.buffer.asUint8List();
    }
    final cache = CursorData(
      peerId: peerId,
      id: id,
      image: imgOrigin,
      scale: 1.0,
      data: data,
      hotxOrigin: hotx,
      hotyOrigin: hoty,
      width: w,
      height: h,
      isTextHint: isTextHint,
    );
    _cacheMap[id] = cache;
    return true;
  }

  bool _updateCurData() {
    _cache = _cacheMap[_id];
    final tmp = _images[_id];
    if (tmp != null) {
      _image = tmp.item1;
      _hotx = tmp.item2;
      _hoty = tmp.item3;
      _checkIsTextCursor();
      try {
        // may throw exception, because the listener maybe already dispose
        notifyListeners();
      } catch (e) {
        debugPrint(
            'WARNING: updateCursorId $_id, without notifyListeners(). $e');
      }
      return true;
    } else {
      return false;
    }
  }

  updateCursorId(Map<String, dynamic> evt) {
    if (evt.containsKey('id')) {
      _id = evt['id'].toString();
    }
    if (evt['is_text'] == 'true') {
      _isTextCursor.value = true;
    } else if (evt['is_text'] == 'false') {
      _isTextCursor.value = false;
    }
    if (!_updateCurData()) {
      debugPrint(
          'WARNING: updateCursorId $_id, cache is ${_cache == null ? "null" : "not null"}. without notifyListeners()');
    }
  }

  /// Update the cursor position.
  updateCursorPosition(Map<String, dynamic> evt, String id) async {
    if (!isConnIn2Secs()) {
      gotMouseControl = false;
      _lastPeerMouse = DateTime.now();
    }
    _x = double.parse(evt['x']);
    _y = double.parse(evt['y']);
    try {
      RemoteCursorMovedState.find(id).value = true;
    } catch (e) {
      //
    }
    notifyListeners();
  }

  updateDisplayOrigin(double x, double y, {updateCursorPos = true}) {
    _displayOriginX = x;
    _displayOriginY = y;
    if (updateCursorPos) {
      _x = x + 1;
      _y = y + 1;
      parent.target?.inputModel.moveMouse(x, y);
    }
    parent.target?.canvasModel.resetOffset();
    notifyListeners();
  }

  updateDisplayOriginWithCursor(
      double x, double y, double xCursor, double yCursor) {
    _displayOriginX = x;
    _displayOriginY = y;
    _x = xCursor;
    _y = yCursor;
    parent.target?.inputModel.moveMouse(x, y);
    notifyListeners();
  }

  clear() {
    _x = -10000;
    _x = -10000;
    _image = null;
    _firstUpdateMouseTime = null;
    gotMouseControl = true;
    disposeImages();

    _clearCache();
    _cache = null;
    _cacheMap.clear();
  }

  _clearCache() {
    final keys = {...cachedKeys};
    for (var k in keys) {
      debugPrint("deleting cursor with key $k");
      deleteCustomCursor(k);
    }
    resetSystemCursor();
  }

  trySetRemoteWindowCoords() {
    Future.delayed(Duration.zero, () async {
      _windowRect =
          await InputModel.fillRemoteCoordsAndGetCurFrame(_remoteWindowCoords);
    });
  }

  clearRemoteWindowCoords() {
    _windowRect = null;
    _remoteWindowCoords.clear();
  }
}

class QualityMonitorData {
  String? speed;
  String? fps;
  String? delay;
  String? targetBitrate;
  String? codecFormat;
  String? chroma;
  String? serverPerf;
  String? displayDriver;
  double? capMs;
}

class QualityMonitorModel with ChangeNotifier {
  WeakReference<FFI> parent;

  QualityMonitorModel(this.parent);
  var _show = false;
  final _data = QualityMonitorData();
  final RxBool isFastCap = false.obs;

  bool get show => _show;
  QualityMonitorData get data => _data;

  void setShow(bool show) {
    if (_show != show) {
      _show = show;
      notifyListeners();
    }
  }

  void updateRdpStatus({
    required String speed,
    required String fps,
    String? delay,
    required String bitrate,
    required String codec,
    required String chroma,
    required String transport,
  }) {
    _data.speed = speed;
    _data.fps = fps;
    _data.delay = delay;
    _data.targetBitrate = bitrate;
    _data.codecFormat = codec;
    _data.chroma = chroma;
    _data.displayDriver = transport;
    _data.serverPerf = null;
    notifyListeners();
  }

  checkShowQualityMonitor(SessionID sessionId) async {
    final show = await bind.sessionGetToggleOption(
            sessionId: sessionId, arg: 'show-quality-monitor') ==
        true;
    if (_show != show) {
      _show = show;
      notifyListeners();
    }
  }

  updateQualityStatus(Map<String, dynamic> evt) {
    try {
      if (evt.containsKey('speed') && (evt['speed'] as String).isNotEmpty) {
        _data.speed = evt['speed'];
      }
      if (evt.containsKey('fps') && (evt['fps'] as String).isNotEmpty) {
        final fps = jsonDecode(evt['fps']) as Map<String, dynamic>;
        final pi = parent.target?.ffiModel.pi;
        if (pi != null) {
          final currentDisplay = pi.currentDisplay;
          if (currentDisplay != kAllDisplayValue) {
            final fps2 = fps[currentDisplay.toString()];
            if (fps2 != null) {
              _data.fps = fps2.toString();
            }
          } else if (fps.isNotEmpty) {
            final fpsList = [];
            for (var i = 0; i < pi.displays.length; i++) {
              fpsList.add((fps[i.toString()] ?? 0).toString());
            }
            _data.fps = fpsList.join(' ');
          }
        } else {
          _data.fps = null;
        }
      }
      if (evt.containsKey('delay') && (evt['delay'] as String).isNotEmpty) {
        _data.delay = evt['delay'];
      }
      if (evt.containsKey('target_bitrate') &&
          (evt['target_bitrate'] as String).isNotEmpty) {
        _data.targetBitrate = evt['target_bitrate'];
      }
      if (evt.containsKey('codec_format') &&
          (evt['codec_format'] as String).isNotEmpty) {
        _data.codecFormat = evt['codec_format'];
      }
      if (evt.containsKey('chroma') && (evt['chroma'] as String).isNotEmpty) {
        _data.chroma = evt['chroma'];
      }
      if (evt.containsKey('server_perf') &&
          (evt['server_perf'] as String).isNotEmpty) {
        _data.serverPerf = evt['server_perf'];
        final parts = (evt['server_perf'] as String).split('/');
        if (parts.isNotEmpty) {
          _data.capMs = double.tryParse(parts[0]);
        }
      }
      if (evt.containsKey('display_driver') &&
          (evt['display_driver'] as String).isNotEmpty) {
        _data.displayDriver = evt['display_driver'];
      }
      isFastCap.value =
          (_data.capMs != null && _data.capMs! > 0 && _data.capMs! < 10.0);
      notifyListeners();
    } catch (e) {
      //
    }
  }
}

class RecordingModel with ChangeNotifier {
  WeakReference<FFI> parent;
  RecordingModel(this.parent);
  bool _start = false;
  bool get start => _start;

  toggle() async {
    if (isIOS) return;
    final sessionId = parent.target?.sessionId;
    if (sessionId == null) return;
    final pi = parent.target?.ffiModel.pi;
    if (pi == null) return;
    bool value = !_start;
    if (value) {
      await sessionRefreshVideo(sessionId, pi);
    }
    await bind.sessionRecordScreen(sessionId: sessionId, start: value);
  }

  updateStatus(bool status) {
    _start = status;
    notifyListeners();
  }
}

class ElevationModel with ChangeNotifier {
  WeakReference<FFI> parent;
  ElevationModel(this.parent);
  bool _running = false;
  bool _canElevate = false;
  bool get showRequestMenu => _canElevate && !_running;
  onPeerInfo(PeerInfo pi) {
    _canElevate = pi.platform == kPeerPlatformWindows && pi.sasEnabled == false;
    _running = false;
  }

  onPortableServiceRunning(bool running) => _running = running;
}

// The index values of `ConnType` are same as rust protobuf.
enum ConnType {
  defaultConn,
  fileTransfer,
  portForward,
  rdp,
  viewCamera,
  terminal
}

/// Flutter state manager and data communication with the Rust core.
class FFI {
  var id = '';
  var version = '';
  var connType = ConnType.defaultConn;
  var closed = false;

  /// dialogManager use late to ensure init after main page binding [globalKey]
  late final dialogManager = OverlayDialogManager();

  late final SessionID sessionId;
  late final ImageModel imageModel; // session
  late final FfiModel ffiModel; // session
  late final CursorModel cursorModel; // session
  late final CanvasModel canvasModel; // session
  late final ServerModel serverModel; // global
  late final ChatModel chatModel; // session
  late final FileModel fileModel; // session
  late final AbModel abModel; // global
  late final GroupModel groupModel; // global
  late final UserModel userModel; // global
  late final PeerTabModel peerTabModel; // global
  late final QualityMonitorModel qualityMonitorModel; // session
  late final RecordingModel recordingModel; // session
  late final InputModel inputModel; // session
  late final ElevationModel elevationModel; // session
  late final CmFileModel cmFileModel; // cm
  late final TextureModel textureModel; //session
  late final Peers recentPeersModel; // global
  late final Peers favoritePeersModel; // global
  late final Peers lanPeersModel; // global

  // Terminal model registry for multiple terminals
  final Map<int, TerminalModel> _terminalModels = {};

  // Getter for terminal models
  Map<int, TerminalModel> get terminalModels => _terminalModels;

  FFI(SessionID? sId) {
    sessionId = sId ?? (isDesktop ? Uuid().v4obj() : _constSessionId);
    imageModel = ImageModel(WeakReference(this));
    ffiModel = FfiModel(WeakReference(this));
    cursorModel = CursorModel(WeakReference(this));
    canvasModel = CanvasModel(WeakReference(this));
    serverModel = ServerModel(WeakReference(this));
    chatModel = ChatModel(WeakReference(this));
    fileModel = FileModel(WeakReference(this));
    userModel = UserModel(WeakReference(this));
    peerTabModel = PeerTabModel(WeakReference(this));
    abModel = AbModel(WeakReference(this));
    groupModel = GroupModel(WeakReference(this));
    qualityMonitorModel = QualityMonitorModel(WeakReference(this));
    recordingModel = RecordingModel(WeakReference(this));
    inputModel = InputModel(WeakReference(this));
    elevationModel = ElevationModel(WeakReference(this));
    cmFileModel = CmFileModel(WeakReference(this));
    textureModel = TextureModel(WeakReference(this));
    recentPeersModel = Peers(
        name: PeersModelName.recent,
        loadEvent: LoadEvent.recent,
        getInitPeers: null);
    favoritePeersModel = Peers(
        name: PeersModelName.favorite,
        loadEvent: LoadEvent.favorite,
        getInitPeers: null);
    lanPeersModel = Peers(
        name: PeersModelName.lan, loadEvent: LoadEvent.lan, getInitPeers: null);
  }

  /// Mobile reuse FFI
  void mobileReset() {
    ffiModel.waitForFirstImage.value = true;
    ffiModel.isRefreshing = false;
    ffiModel.waitForImageDialogShow.value = true;
    ffiModel.waitForImageTimer?.cancel();
    ffiModel.waitForImageTimer = null;
  }

  /// Start with the given [id]. Only transfer file if [isFileTransfer], only view camera if [isViewCamera], only port forward if [isPortForward].
  void start(
    String id, {
    bool isFileTransfer = false,
    bool isViewCamera = false,
    bool isPortForward = false,
    bool isRdp = false,
    bool isTerminal = false,
    String? switchUuid,
    String? password,
    bool? isSharedPassword,
    String? connToken,
    bool? forceRelay,
    int? tabWindowId,
    int? display,
    List<int>? displays,
  }) {
    closed = false;
    if (isMobile) mobileReset();
    assert(
        (!(isPortForward && isViewCamera)) &&
            (!(isViewCamera && isPortForward)) &&
            (!(isPortForward && isFileTransfer)) &&
            (!(isTerminal && isFileTransfer)) &&
            (!(isTerminal && isViewCamera)) &&
            (!(isTerminal && isPortForward)),
        'more than one connect type');
    if (isFileTransfer) {
      connType = ConnType.fileTransfer;
    } else if (isViewCamera) {
      connType = ConnType.viewCamera;
    } else if (isPortForward) {
      connType = ConnType.portForward;
    } else if (isTerminal) {
      connType = ConnType.terminal;
    } else {
      chatModel.resetClientMode();
      connType = ConnType.defaultConn;
      canvasModel.id = id;
      imageModel.id = id;
      cursorModel.peerId = id;
    }

    final isNewPeer = tabWindowId == null;
    // If tabWindowId != null, this session is a "tab -> window" one.
    // Else this session is a new one.
    if (isNewPeer) {
      // ignore: unused_local_variable
      final addRes = bind.sessionAddSync(
        sessionId: sessionId,
        id: id,
        isFileTransfer: isFileTransfer,
        isViewCamera: isViewCamera,
        isPortForward: isPortForward,
        isRdp: isRdp,
        isTerminal: isTerminal,
        switchUuid: switchUuid ?? '',
        forceRelay: forceRelay ?? false,
        password: password ?? '',
        isSharedPassword: isSharedPassword ?? false,
        connToken: connToken,
      );
    } else if (display != null) {
      if (displays == null) {
        debugPrint(
            'Unreachable, failed to add existed session to $id, the displays is null while display is $display');
        return;
      }
      final addRes = bind.sessionAddExistedSync(
          id: id,
          sessionId: sessionId,
          displays: Int32List.fromList(displays),
          isViewCamera: isViewCamera);
      if (addRes != '') {
        debugPrint(
            'Unreachable, failed to add existed session to $id, $addRes');
        return;
      }
      ffiModel.pi.currentDisplay = display;
    }
    if (isDesktop && connType == ConnType.defaultConn) {
      textureModel.updateCurrentDisplay(display ?? 0);
    }
    // FIXME: separate cameras displays or shift all indices.
    if (isDesktop && connType == ConnType.viewCamera) {
      // FIXME: currently the default 0 is not used.
      textureModel.updateCurrentDisplay(display ?? 0);
    }

    if (isDesktop) {
      inputModel.updateTrackpadSpeed();
    }

    // CAUTION: `sessionStart()` and `sessionStartWithDisplays()` are an async functions.
    // Though the stream is returned immediately, the stream may not be ready.
    // Any operations that depend on the stream should be carefully handled.
    late final Stream<EventToUI> stream;
    if (isNewPeer || display == null || displays == null) {
      stream = bind.sessionStart(sessionId: sessionId, id: id);
    } else {
      // We have to put displays in `sessionStart()` to make sure the stream is ready
      // and then the displays' capturing requests can be sent.
      stream = bind.sessionStartWithDisplays(
          sessionId: sessionId, id: id, displays: Int32List.fromList(displays));
    }

    if (isWeb) {
      platformFFI.setRgbaCallback((int display, Uint8List data) {
        onEvent2UIRgba();
        imageModel.onRgba(display, data);
      });
      this.id = id;
      return;
    }

    final cb = ffiModel.startEventListener(sessionId, id);

    imageModel.updateUserTextureRender();
    final hasGpuTextureRender = bind.mainHasGpuTextureRender();
    final SimpleWrapper<bool> isToNewWindowNotified = SimpleWrapper(false);
    // Preserved for the rgba data.
    stream.listen((message) {
      if (closed) return;
      if (tabWindowId != null && !isToNewWindowNotified.value) {
        // Session is read to be moved to a new window.
        // Get the cached data and handle the cached data.
        Future.delayed(Duration.zero, () async {
          final args = jsonEncode({'id': id, 'close': display == null});
          final cachedData = await DesktopMultiWindow.invokeMethod(
              tabWindowId, kWindowEventGetCachedSessionData, args);
          if (cachedData == null) {
            // unreachable
            debugPrint('Unreachable, the cached data is empty.');
            return;
          }
          final data = CachedPeerData.fromString(cachedData);
          if (data == null) {
            debugPrint('Unreachable, the cached data cannot be decoded.');
            return;
          }
          ffiModel.setPermissions(data.permissions);
          await ffiModel.handleCachedPeerData(data, id);
          await sessionRefreshVideo(sessionId, ffiModel.pi);
          await bind.sessionRequestNewDisplayInitMsgs(
              sessionId: sessionId, display: ffiModel.pi.currentDisplay);
        });
        isToNewWindowNotified.value = true;
      }
      () async {
        if (message is EventToUI_Event) {
          if (message.field0 == "close") {
            closed = true;
            debugPrint('Exit session event loop');
            return;
          }

          Map<String, dynamic>? event;
          try {
            event = json.decode(message.field0);
          } catch (e) {
            debugPrint('json.decode fail1(): $e, ${message.field0}');
          }
          if (event != null) {
            await cb(event);
          }
        } else if (message is EventToUI_Rgba) {
          final display = message.field0;
          // Fetch the image buffer from rust codes.
          final sz = platformFFI.getRgbaSize(sessionId, display);
          if (sz == 0) {
            platformFFI.nextRgba(sessionId, display);
            return;
          }
          final rgba = platformFFI.getRgba(sessionId, display, sz);
          if (rgba != null) {
            onEvent2UIRgba();
            await imageModel.onRgba(display, rgba);
          } else {
            platformFFI.nextRgba(sessionId, display);
          }
        } else if (message is EventToUI_Texture) {
          final display = message.field0;
          final gpuTexture = message.field1;
          debugPrint(
              "EventToUI_Texture display:$display, gpuTexture:$gpuTexture");
          if (gpuTexture && !hasGpuTextureRender) {
            debugPrint('the gpuTexture is not supported.');
            return;
          }
          textureModel.setTextureType(display: display, gpuTexture: gpuTexture);
          onEvent2UIRgba();
        }
      }();
    });
    // every instance will bind a stream
    this.id = id;
  }

  void onEvent2UIRgba() async {
    if (ffiModel.waitForImageDialogShow.isTrue) {
      ffiModel.waitForImageDialogShow.value = false;
      ffiModel.waitForImageTimer?.cancel();
      clearWaitingForImage(dialogManager, sessionId);
    }
    if (ffiModel.waitForFirstImage.value == true) {
      ffiModel.waitForFirstImage.value = false;
      dialogManager.dismissAll();
      await canvasModel.updateViewStyle();
      await canvasModel.updateScrollStyle();
      await canvasModel.initializeEdgeScrollEdgeThickness();
      for (final cb in imageModel.callbacksOnFirstImage) {
        cb(id);
      }
    }
  }

  /// Login with [password], choose if the client should [remember] it.
  void login(String osUsername, String osPassword, SessionID sessionId,
      String password, bool remember) {
    bind.sessionLogin(
        sessionId: sessionId,
        osUsername: osUsername,
        osPassword: osPassword,
        password: password,
        remember: remember);
  }

  void send2FA(SessionID sessionId, String code, bool trustThisDevice) {
    bind.sessionSend2Fa(
        sessionId: sessionId, code: code, trustThisDevice: trustThisDevice);
  }

  /// Close the remote session.
  Future<void> close({bool closeSession = true}) async {
    closed = true;
    chatModel.close();
    // Close all terminal models
    for (final model in _terminalModels.values) {
      model.dispose();
    }
    _terminalModels.clear();
    if (imageModel.image != null && !isWebDesktop) {
      await setCanvasConfig(
          sessionId,
          cursorModel.x,
          cursorModel.y,
          canvasModel.x,
          canvasModel.y,
          canvasModel.scale,
          ffiModel.pi.currentDisplay);
    }
    imageModel.callbacksOnFirstImage.clear();
    await imageModel.update(null);
    cursorModel.clear();
    ffiModel.clear();
    canvasModel.clear();
    inputModel.resetModifiers();
    // Dispose relative mouse mode resources to ensure cursor is restored
    inputModel.disposeRelativeMouseMode();
    inputModel.disposeSideButtonTracking();
    if (closeSession) {
      await bind.sessionClose(sessionId: sessionId);
    }
    debugPrint('model $id closed');
    id = '';
  }

  void setMethodCallHandler(FMethod callback) {
    platformFFI.setMethodCallHandler(callback);
  }

  Future<bool> invokeMethod(String method, [dynamic arguments]) async {
    return await platformFFI.invokeMethod(method, arguments);
  }

  // Terminal model management
  void registerTerminalModel(int terminalId, TerminalModel model) {
    debugPrint('[FFI] Registering terminal model for terminal $terminalId');
    _terminalModels[terminalId] = model;
  }

  void unregisterTerminalModel(int terminalId) {
    debugPrint('[FFI] Unregistering terminal model for terminal $terminalId');
    _terminalModels.remove(terminalId);
  }

  void routeTerminalResponse(Map<String, dynamic> evt) {
    final int terminalId = TerminalModel.getTerminalIdFromEvt(evt);

    // Route to specific terminal model if it exists
    final model = _terminalModels[terminalId];
    if (model != null) {
      model.handleTerminalResponse(evt);
    }
  }
}

const kInvalidResolutionValue = -1;
const kVirtualDisplayResolutionValue = 0;

class Display {
  double x = 0;
  double y = 0;
  int width = 0;
  int height = 0;
  bool cursorEmbedded = false;
  int originalWidth = kInvalidResolutionValue;
  int originalHeight = kInvalidResolutionValue;
  double _scale = 1.0;
  double get scale => _scale > 1.0 ? _scale : 1.0;

  Display() {
    width = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayWidth
        : kMobileDefaultDisplayWidth;
    height = (isDesktop || isWebDesktop)
        ? kDesktopDefaultDisplayHeight
        : kMobileDefaultDisplayHeight;
  }

  @override
  bool operator ==(Object other) =>
      other is Display &&
      other.runtimeType == runtimeType &&
      _innerEqual(other);

  bool _innerEqual(Display other) =>
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height &&
      other.cursorEmbedded == cursorEmbedded;

  bool get isOriginalResolutionSet =>
      originalWidth != kInvalidResolutionValue &&
      originalHeight != kInvalidResolutionValue;
  bool get isVirtualDisplayResolution =>
      originalWidth == kVirtualDisplayResolutionValue &&
      originalHeight == kVirtualDisplayResolutionValue;
  bool get isOriginalResolution =>
      width == (originalWidth * scale).round() &&
      height == (originalHeight * scale).round();
}

class Resolution {
  int width = 0;
  int height = 0;
  Resolution(this.width, this.height);

  @override
  String toString() {
    return 'Resolution($width,$height)';
  }
}

class Features {
  bool privacyMode = false;
}

const kInvalidDisplayIndex = -1;

class PeerInfo with ChangeNotifier {
  String version = '';
  String username = '';
  String hostname = '';
  String platform = '';
  bool sasEnabled = false;
  bool isSupportMultiUiSession = false;
  int currentDisplay = 0;
  int primaryDisplay = kInvalidDisplayIndex;
  RxList<Display> displays = <Display>[].obs;
  Features features = Features();
  List<Resolution> resolutions = [];
  Map<String, dynamic> platformAdditions = {};

  RxInt displaysCount = 0.obs;
  RxBool isSet = false.obs;

  bool get isWayland => platformAdditions[kPlatformAdditionsIsWayland] == true;
  bool get isHeadless => platformAdditions[kPlatformAdditionsHeadless] == true;
  bool get isInstalled =>
      platform != kPeerPlatformWindows ||
      platformAdditions[kPlatformAdditionsIsInstalled] == true;
  List<int> get RustDeskVirtualDisplays => List<int>.from(
      platformAdditions[kPlatformAdditionsRustDeskVirtualDisplays] ?? []);
  int get amyuniVirtualDisplayCount =>
      platformAdditions[kPlatformAdditionsAmyuniVirtualDisplays] ?? 0;
  int get vddVirtualDisplayCount {
    final count = platformAdditions['vdd_virtual_displays'];
    if (count is int) return count;
    return displays.where((d) => d.isVirtualDisplayResolution).length;
  }

  bool get isSupportMultiDisplay =>
      (isDesktop || isWebDesktop) && isSupportMultiUiSession;
  bool get forceTextureRender => currentDisplay == kAllDisplayValue;

  bool get cursorEmbedded => tryGetDisplay()?.cursorEmbedded ?? false;

  bool get isRustDeskIdd =>
      platformAdditions[kPlatformAdditionsIddImpl] == 'rustdesk_idd';
  bool get isAmyuniIdd =>
      platformAdditions[kPlatformAdditionsIddImpl] == 'amyuni_idd';
  bool get isVddIdd =>
      platformAdditions[kPlatformAdditionsIddImpl] == 'vdd_idd';

  Display? tryGetDisplay({int? display}) {
    if (displays.isEmpty) {
      return null;
    }
    display ??= currentDisplay;
    if (display == kAllDisplayValue) {
      return displays[0];
    } else {
      if (display > 0 && display < displays.length) {
        return displays[display];
      } else {
        return displays[0];
      }
    }
  }

  Display? tryGetDisplayIfNotAllDisplay({int? display}) {
    if (displays.isEmpty) {
      return null;
    }
    display ??= currentDisplay;
    if (display == kAllDisplayValue) {
      return null;
    }
    if (display >= 0 && display < displays.length) {
      return displays[display];
    } else {
      return null;
    }
  }

  List<Display> getCurDisplays() {
    if (currentDisplay == kAllDisplayValue) {
      return displays;
    } else {
      if (currentDisplay >= 0 && currentDisplay < displays.length) {
        return [displays[currentDisplay]];
      } else {
        return [];
      }
    }
  }

  double scaleOfDisplay(int display) {
    if (display >= 0 && display < displays.length) {
      return displays[display].scale;
    }
    return 1.0;
  }

  Rect? getDisplayRect(int display) {
    final d = tryGetDisplayIfNotAllDisplay(display: display);
    if (d == null) return null;
    return Rect.fromLTWH(d.x, d.y, d.width.toDouble(), d.height.toDouble());
  }
}

const canvasKey = 'canvas';

Future<void> setCanvasConfig(
    SessionID sessionId,
    double xCursor,
    double yCursor,
    double xCanvas,
    double yCanvas,
    double scale,
    int currentDisplay) async {
  final p = <String, dynamic>{};
  p['xCursor'] = xCursor;
  p['yCursor'] = yCursor;
  p['xCanvas'] = xCanvas;
  p['yCanvas'] = yCanvas;
  p['scale'] = scale;
  p['currentDisplay'] = currentDisplay;
  await bind.sessionSetFlutterOption(
      sessionId: sessionId, k: canvasKey, v: jsonEncode(p));
}

Future<Map<String, dynamic>?> getCanvasConfig(SessionID sessionId) async {
  if (!isWebDesktop) return null;
  var p =
      await bind.sessionGetFlutterOption(sessionId: sessionId, k: canvasKey);
  if (p == null || p.isEmpty) return null;
  try {
    Map<String, dynamic> m = json.decode(p);
    return m;
  } catch (e) {
    return null;
  }
}

Future<void> initializeCursorAndCanvas(FFI ffi) async {
  var p = await getCanvasConfig(ffi.sessionId);
  int currentDisplay = 0;
  if (p != null) {
    currentDisplay = p['currentDisplay'];
  }
  if (p == null || currentDisplay != ffi.ffiModel.pi.currentDisplay) {
    ffi.cursorModel.updateDisplayOrigin(
        ffi.ffiModel.rect?.left ?? 0, ffi.ffiModel.rect?.top ?? 0);
    return;
  }
  double xCursor = p['xCursor'];
  double yCursor = p['yCursor'];
  double xCanvas = p['xCanvas'];
  double yCanvas = p['yCanvas'];
  double scale = p['scale'];
  ffi.cursorModel.updateDisplayOriginWithCursor(ffi.ffiModel.rect?.left ?? 0,
      ffi.ffiModel.rect?.top ?? 0, xCursor, yCursor);
  ffi.canvasModel.update(xCanvas, yCanvas, scale);
}

clearWaitingForImage(OverlayDialogManager? dialogManager, SessionID sessionId) {
  dialogManager?.dismissByTag('$sessionId-waiting-for-image');
}
