import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse_widgets.dart';
import 'package:flutter_hbb/mobile/widgets/gesture_help.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_keyboard_visibility/flutter_keyboard_visibility.dart';
import 'package:bot_toast/bot_toast.dart';
import 'package:flutter_svg/svg.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../common/widgets/overlay.dart';
import '../../common/widgets/dialog.dart';
import '../../common/widgets/remote_input.dart';
import '../../models/input_model.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../utils/image.dart';
import '../rdp/rdp_manager.dart';
import '../widgets/dialog.dart';
import '../widgets/custom_scale_widget.dart';

final initText = '1' * 1024;

// Workaround for Android (default input method, Microsoft SwiftKey keyboard) when using physical keyboard.
// When connecting a physical keyboard, `KeyEvent.physicalKey.usbHidUsage` are wrong is using Microsoft SwiftKey keyboard.
// https://github.com/flutter/flutter/issues/159384
// https://github.com/flutter/flutter/issues/159383
void _disableAndroidSoftKeyboard({bool? isKeyboardVisible}) {
  if (isAndroid) {
    if (isKeyboardVisible != true) {
      // `enable_soft_keyboard` will be set to `true` when clicking the keyboard icon, in `openKeyboard()`.
      gFFI.invokeMethod("enable_soft_keyboard", false);
    }
  }
}

final RxBool _autoPopupKeyboardOnText = false.obs;
final RxString _keyboardPopupMode = 'tap'.obs;
final RxDouble _keyboardCursorMargin = 40.0.obs;
final RxString _keyboardDismissMode = 'any'.obs;
final RxInt _keyboardPopupDelayMs = 200.obs;

class RemotePage extends StatefulWidget {
  static FFI? activeSessionFFI;
  static List<String> pendingShareFiles = [];
  static String? pendingSharePeerId;
  static final RxBool showFullScreenAppPicker = false.obs;
  static final RxString appPickerSearch = ''.obs;

  RemotePage(
      {Key? key,
      required this.id,
      this.password,
      this.isSharedPassword,
      this.forceRelay,
      this.isUsbDisplay = false,
      this.isSecondaryDisplay = false,
      this.isMobileMode = false,
      this.rdpProfile,
      this.onRebuildRdpTunnel})
      : super(key: key);

  final String id;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final bool isUsbDisplay;
  final bool isSecondaryDisplay;
  final bool isMobileMode;
  final RdpProfile? rdpProfile;
  final Future<RdpProfile?> Function()? onRebuildRdpTunnel;

  @override
  State<RemotePage> createState() => _RemotePageState(id);
}

class _RemotePageState extends State<RemotePage> with WidgetsBindingObserver {
  bool get isSecondary =>
      widget.isUsbDisplay || widget.isSecondaryDisplay || widget.isMobileMode;
  bool get isRdp => widget.rdpProfile != null;
  RdpProfile? _activeRdpProfile;
  Worker? _rdpStateWorker;
  Timer? _rdpResizeTimer;
  int _rdpAviRetryCount = 0;
  bool _rdpRetrying = false;

  void _applyRdpDisplaySize(int w, int h) {
    if (!mounted || w <= 0 || h <= 0) return;
    final d = Display()
      ..x = 0
      ..y = 0
      ..width = w
      ..height = h
      ..originalWidth = w
      ..originalHeight = h
      ..cursorEmbedded = false;
    gFFI.ffiModel.pi.displays.value = [d];
    gFFI.ffiModel.pi.displaysCount.value = 1;
    gFFI.ffiModel.pi.currentDisplay = 0;
    gFFI.ffiModel.pi.platform = kPeerPlatformWindows;
    gFFI.ffiModel.pi.isSet.value = true;
    gFFI.ffiModel.waitForFirstImage.value = false;
    gFFI.ffiModel.permissions['keyboard'] = true;
    gFFI.canvasModel.isSingleAppMode = false;
    gFFI.ffiModel.updateCurDisplay(gFFI.sessionId, updateCursorPos: true);
  }

  Future<void> _startRdpSession() async {
    final profile = _activeRdpProfile ?? widget.rdpProfile;
    if (profile == null || !mounted) return;
    _activeRdpProfile = profile;
    final view = View.of(context);
    final physSize = view.physicalSize;
    final physW = physSize.width.round().clamp(640, 4096);
    final physH = physSize.height.round().clamp(480, 4096);

    final rdp = RdpManager.instance;
    rdp.onDesktopResizedCallback = (w, h) {
      _applyRdpDisplaySize(w, h);
    };
    rdp.onPointerPositionCallback = (x, y) {
      if (!mounted) return;
      gFFI.cursorModel.updateCursorPosition({'x': '$x', 'y': '$y'}, widget.id);
    };
    rdp.onPointerUpdatedCallback = (mode, w, h, hotX, hotY, rgba) {
      if (!mounted) return;
      gFFI.cursorModel.updateRdpCursor(mode, w, h, hotX, hotY, rgba);
    };

    _rdpStateWorker?.dispose();
    _rdpStateWorker = ever<int>(rdp.connectionState, (st) {
      if (!mounted) return;
      if (st == RdpManager.stateConnected) {
        _rdpRetrying = false;
        debugPrint('[RDP_PERF] stage=UI_STATE_CONNECTED size=${rdp.desktopWidth.value}x${rdp.desktopHeight.value}');
        gFFI.dialogManager.dismissAll();
        _applyRdpDisplaySize(rdp.desktopWidth.value, rdp.desktopHeight.value);
      } else if (st == RdpManager.stateError) {
        if (_rdpRetrying) return;
        final msg = rdp.statusMessage.value.isNotEmpty
            ? rdp.statusMessage.value
            : 'RDP 连接失败';
        final isTunnelConn = profile.useAviTunnel ||
            profile.host == '127.0.0.1' ||
            profile.host == 'localhost';
        final isRetryableErr = msg.contains('0x0002000D') ||
            msg.contains('TRANSPORT_FAILED') ||
            msg.contains('ERRCONNECT_ACTIVATION_TIMEOUT') ||
            msg.contains('0x00020010') ||
            msg.contains('FIRST_FRAME_TIMEOUT');
        if ((isTunnelConn || msg.contains('FIRST_FRAME_TIMEOUT')) &&
            _rdpAviRetryCount < 4 &&
            isRetryableErr) {
          _rdpRetrying = true;
          _rdpAviRetryCount++;
          final attempt = _rdpAviRetryCount;
          debugPrint(
              '[RDP_PERF] stage=UI_AUTO_RETRY attempt=$attempt reason=$msg');
          () async {
            await rdp.disconnect();
            if (!mounted) return;
            rdp.isActive.value = true;
            rdp.statusMessage.value =
                '[40%] 连接通道波动，正在快速重建隧道并重试 ($attempt/2)...';
            rdp.connectionState.value = RdpManager.stateConnecting;
            // Close/rebuild old tunnel BEFORE backoff (manual-cancel order):
            // host cleanup starts at tunnel close, waiting with it open
            // wasted the backoff and new login hit the old session.
            if (widget.onRebuildRdpTunnel != null) {
              final rebuilt = await widget.onRebuildRdpTunnel!();
              if (!mounted) return;
              if (rebuilt == null) {
                _rdpRetrying = false;
                rdp.statusMessage.value = 'RDP 隧道重建失败，请返回重试';
                rdp.connectionState.value = RdpManager.stateError;
                return;
              }
              _activeRdpProfile = attempt >= 3
                  ? rebuilt.copyWith(graphicsMode: 3)
                  : rebuilt;
            }
            await Future.delayed(Duration(milliseconds: attempt == 1 ? 25000 : (attempt == 2 ? 35000 : 45000)));
            if (!mounted) return;
            _rdpRetrying = false;
            if (mounted) {
              await _startRdpSession();
            }
          }();
          return;
        }
        gFFI.dialogManager.dismissAll();
        showToast(msg);
      }
    });

    final ok = await rdp.connect(
      profile,
      screenPhysW: physW,
      screenPhysH: physH,
      isRetry: _rdpAviRetryCount > 0,
    );
    if (ok && mounted) {
      _applyRdpDisplaySize(rdp.desktopWidth.value, rdp.desktopHeight.value);
    }
  }

  void _sendPhysicalResolutionToServer(
      {bool forcePhysical = false, String? forcedOrientation}) {
    _secondaryDisplayRequested = true;
    sendPhysicalResolutionToServer(
      peerId: widget.id,
      sessionId: gFFI.sessionId,
      forcePhysical: forcePhysical,
      forcedOrientation: forcedOrientation,
    );
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (isRdp &&
        RdpManager.instance.activeProfile.value?.resolutionMode == 'auto') {
      _rdpResizeTimer?.cancel();
      _rdpResizeTimer = Timer(const Duration(milliseconds: 350), () {
        if (!mounted || !RdpManager.instance.isActive.value) return;
        final profile = RdpManager.instance.activeProfile.value;
        if (profile == null || profile.resolutionMode != 'auto') return;
        final phys = View.of(context).physicalSize;
        final rawW = phys.width.round().clamp(640, 4096);
        final rawH = phys.height.round().clamp(480, 4096);
        final physLandscape = rawW > rawH;
        final curLandscape = RdpManager.instance.desktopWidth.value >
            RdpManager.instance.desktopHeight.value;
        // Only auto-resize on actual screen orientation change, never on soft keyboard or system bar toggles.
        if (physLandscape == curLandscape) return;
        final (w, h) = profile.resolveTargetSize(rawW, rawH);
        if ((w - RdpManager.instance.desktopWidth.value).abs() > 8 ||
            (h - RdpManager.instance.desktopHeight.value).abs() > 8) {
          RdpManager.instance.updateResolution(w, h);
        }
      });
    }
    if (isSecondary) {
      final orientation = MediaQuery.maybeOf(context)?.orientation;
      if (orientation != null && orientation != _currentOrientation) {
        _currentOrientation = orientation;
        _isControlBarVertical.value = orientation == Orientation.landscape;
        final savedOrientation = bind.mainGetPeerOptionSync(
            id: widget.id, key: 'custom-display-orientation');
        if (savedOrientation.isEmpty || savedOrientation == 'auto') {
          _sendPhysicalResolutionToServer();
        }
      }
    }
    if (_showEdit || keyboardVisibilityController.isVisible) {
      Timer(const Duration(milliseconds: 50), () {
        if (mounted) _adjustCanvasForTextCursor();
      });
    }
  }

  Timer? _timer;
  Worker? _pushedFileWorker;
  // 单程序模式下定时拉取程序列表：服务器侧会把"未变化"的请求直接丢弃，
  // 所以轮询几乎不产生流量，新启动的程序也能自动出现在底部。
  Timer? _appListRefreshTimer;
  final RxBool _showBar = false.obs;
  // 底部栏显示时默认隐藏悬浮控制栏/按钮；勾选「悬浮控制栏常驻」后强制保留。
  final RxBool _forceShowFloatingBar =
      (bind.mainGetLocalOption(key: 'force_show_floating_bar') == 'Y').obs;
  // 单程序模式底栏三点菜单，悬浮按钮也用它弹出同一份菜单。
  final GlobalKey<PopupMenuButtonState<String>> _dockMenuKey =
      GlobalKey<PopupMenuButtonState<String>>();
  final RxBool _keyHelpCollapsed =
      (bind.mainGetLocalOption(key: 'key_help_tools_collapsed') == 'Y').obs;
  final RxBool _isControlBarVertical = false.obs;
  bool _isControlBarVerticalInit = false;
  Timer? _collapseLongPressTimer;
  bool _isCollapseLongPressed = false;
  bool _showGestureHelp = false;

  int? _anchorPointerId;
  final RxBool _isAnchorActive = false.obs;
  final RxBool _anchorDidSelect = false.obs;
  final RxBool _anchorBoxSelectMode = false.obs;
  final Rx<String> _anchorSwipeAction = ''.obs; // '', 'copy', 'cut', 'paste', 'escape'
  bool _anchorSelectionMouseDown = false;
  double _anchorScrollX = 0;
  double _anchorScrollY = 0;
  Rect _activeAnchorRect = Rect.zero;
  Offset _anchorDownPos = Offset.zero;
  DateTime _anchorDownTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _lastAnchorTapUpTime;
  final Rxn<Offset> _anchorSelectionMenuPos = Rxn<Offset>();
  Timer? _anchorBackspaceHoldTimer;
  Timer? _anchorBackspaceRepeatTimer;
  bool _anchorBackspaceDidRepeat = false;
  int? _actionPointerId;
  Offset _actionDownPos = Offset.zero;
  DateTime _actionDownTime = DateTime.fromMillisecondsSinceEpoch(0);
  Offset _actionLastPos = Offset.zero;
  bool _actionHasMoved = false;
  Timer? _anchorLongPressDotTimer;
  Timer? _quickDotHideTimer;
  final RxBool _showRightQuickDot = false.obs;
  Timer? _quickDotDragTimer;
  final RxBool _quickDotTouching = false.obs;
  bool _quickDotDragging = false;
  Offset _quickDotDownPos = Offset.zero;
  Offset _quickDotInitPos = Offset.zero;
  Offset _quickDotLastPos = Offset.zero;
  final RxString _quickDotSwipeAction = ''.obs;
  DateTime? _lastQuickDotTapTime;
  final RxBool _frostMaskActive = false.obs;
  bool _frostMaskInitialized = false;
  bool _frostMaskMicArmed = false;
  bool _frostMaskUserDismissed = false;

  Rect _getLeftAnchorZoneRect(Size size) {
    final bottom = gFFI.ffiModel.anchorZoneBottom.value;
    final height = gFFI.ffiModel.anchorZoneHeight.value;
    final width = gFFI.ffiModel.anchorZoneWidth.value;

    final clampedHeight = height.clamp(40.0, size.height * 0.6);
    final clampedWidth = width.clamp(40.0, size.width * 0.5);
    final clampedBottom = bottom.clamp(0.0, size.height - clampedHeight);
    final top = size.height - clampedBottom - clampedHeight;

    return Rect.fromLTWH(0, top, clampedWidth, clampedHeight);
  }

  Widget _buildAnchorZoneAdjustOverlay(Size size) {
    return Obx(() {
      if (!gFFI.ffiModel.isAdjustingAnchorZone.value) {
        return const SizedBox.shrink();
      }
      final anchorRect = _getLeftAnchorZoneRect(size);
      final bottom = gFFI.ffiModel.anchorZoneBottom.value;
      final height = gFFI.ffiModel.anchorZoneHeight.value;
      final width = gFFI.ffiModel.anchorZoneWidth.value;

      return Positioned.fill(
        child: Stack(
          children: [
            // Dark dim background to highlight the adjustment zone
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {},
                child: Container(
                  color: const Color(0x33000000),
                ),
              ),
            ),

            // Top control bar - [完成保存] is placed FIRST so it's always visible even on narrow screens
            Positioned(
              top: 40,
              left: 10,
              right: 10,
              child: Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: const Color(0xE6212121),
                    borderRadius: BorderRadius.circular(12),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x4D000000),
                        blurRadius: 10,
                        offset: Offset(0, 4),
                      ),
                    ],
                    border:
                        Border.all(color: const Color(0x40FFFFFF), width: 1),
                  ),
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      // 1. Save & Done button placed first!
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF00C853),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: const Icon(Icons.check, size: 18),
                        label: Text(
                          localeName.startsWith('zh') ? '完成保存' : 'Save & Done',
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.bold),
                        ),
                        onPressed: () {
                          gFFI.ffiModel.saveAnchorZoneOptions();
                          gFFI.ffiModel.isAdjustingAnchorZone.value = false;
                          BotToast.showText(
                            text: localeName.startsWith('zh')
                                ? '手势区位置已保存'
                                : 'Zone position saved',
                          );
                        },
                      ),

                      // 2. Reset button
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white70,
                          backgroundColor: const Color(0x33FFFFFF),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 7),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        icon: const Icon(Icons.restore, size: 16),
                        label: Text(
                          localeName.startsWith('zh')
                              ? '重置(80-180)'
                              : 'Reset(80-180)',
                          style: const TextStyle(fontSize: 12),
                        ),
                        onPressed: () {
                          gFFI.ffiModel.resetAnchorZoneOptions();
                          BotToast.showText(
                            text: localeName.startsWith('zh')
                                ? '已重置为默认值 (距底80-180, 宽100)'
                                : 'Reset to default (80-180, W:100)',
                          );
                        },
                      ),

                      // 3. Status text info
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 5),
                        decoration: BoxDecoration(
                          color: const Color(0x22FFFFFF),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.tune,
                                color: Colors.amberAccent, size: 16),
                            const SizedBox(width: 4),
                            Text(
                              localeName.startsWith('zh')
                                  ? '距底: ${bottom.toInt()}  ${width.toInt()}x${height.toInt()}'
                                  : 'Bottom: ${bottom.toInt()}  ${width.toInt()}x${height.toInt()}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Quick Done floating button pinned right above the anchor box
            Positioned(
              left: anchorRect.left,
              top: (anchorRect.top - 36.0 > 10.0)
                  ? (anchorRect.top - 36.0)
                  : (anchorRect.bottom + 8.0),
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF00C853),
                  foregroundColor: Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  elevation: 4,
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.check, size: 16),
                label: Text(
                  localeName.startsWith('zh') ? '完成' : 'Done',
                  style: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.bold),
                ),
                onPressed: () {
                  gFFI.ffiModel.saveAnchorZoneOptions();
                  gFFI.ffiModel.isAdjustingAnchorZone.value = false;
                  BotToast.showText(
                    text: localeName.startsWith('zh')
                        ? '手势区位置已保存'
                        : 'Zone position saved',
                  );
                },
              ),
            ),

            // The draggable & resizable anchor box
            Positioned(
              left: anchorRect.left,
              top: anchorRect.top,
              width: anchorRect.width,
              height: anchorRect.height,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onVerticalDragUpdate: (details) {
                  final newBottom =
                      (gFFI.ffiModel.anchorZoneBottom.value - details.delta.dy)
                          .clamp(0.0, size.height - height);
                  gFFI.ffiModel.anchorZoneBottom.value = newBottom;
                },
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0x660071FF),
                    borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(12)),
                    border: Border.all(color: Colors.amberAccent, width: 2.5),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x66000000),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Stack(
                    children: [
                      // Center drag label
                      Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.open_with,
                                color: Colors.white, size: 22),
                            const SizedBox(height: 2),
                            Text(
                              localeName.startsWith('zh')
                                  ? '按住上下拖动'
                                  : 'Drag Vertically',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              '距底: ${bottom.toInt()}px',
                              style: const TextStyle(
                                color: Colors.amberAccent,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),

                      // Top-Right resize handle
                      Positioned(
                        top: 0,
                        right: 0,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanUpdate: (details) {
                            final newWidth =
                                (gFFI.ffiModel.anchorZoneWidth.value +
                                        details.delta.dx)
                                    .clamp(50.0, 300.0);
                            final newHeight =
                                (gFFI.ffiModel.anchorZoneHeight.value -
                                        details.delta.dy)
                                    .clamp(50.0, 300.0);
                            gFFI.ffiModel.anchorZoneWidth.value = newWidth;
                            gFFI.ffiModel.anchorZoneHeight.value = newHeight;
                          },
                          child: Container(
                            width: 28,
                            height: 28,
                            decoration: const BoxDecoration(
                              color: Colors.amberAccent,
                              borderRadius: BorderRadius.only(
                                topRight: Radius.circular(10),
                                bottomLeft: Radius.circular(8),
                              ),
                            ),
                            child: const Icon(
                              Icons.aspect_ratio,
                              color: Colors.black87,
                              size: 16,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }

  Future<void> _toggleRemoteMic() async {
    final status = gFFI.chatModel.voiceCallStatus.value;
    if (status == VoiceCallStatus.connected ||
        status == VoiceCallStatus.waitingForResponse) {
      await bind.sessionCloseVoiceCall(sessionId: gFFI.sessionId);
      if (_frostMaskMicArmed && _frostMaskActive.value) {
        _frostMaskMicArmed = false;
        _frostMaskActive.value = false;
        _frostMaskUserDismissed = true;
      }
      return;
    }
    if (_frostMaskActive.value) {
      if (_frostMaskMicArmed) {
        _frostMaskMicArmed = false;
        _frostMaskActive.value = false;
        _frostMaskUserDismissed = true;
        return;
      }
      _frostMaskMicArmed = true;
    }
    if (isAndroid) {
      if (!await AndroidPermissionManager.check(kRecordAudio)) {
        final granted = await AndroidPermissionManager.request(kRecordAudio);
        if (!granted) {
          BotToast.showText(
            text: localeName.startsWith('zh')
                ? '需要麦克风权限才能发送语音到被控端'
                : 'Microphone permission required',
          );
          return;
        }
      }
    }
    if (bind.sessionGetToggleOptionSync(
        sessionId: gFFI.sessionId, arg: 'disable-audio')) {
      await bind.sessionToggleOption(
          sessionId: gFFI.sessionId, value: 'disable-audio');
    }
    await bind.sessionRequestVoiceCall(sessionId: gFFI.sessionId);
  }

  void _stopAnchorBackspaceRepeat() {
    _anchorBackspaceHoldTimer?.cancel();
    _anchorBackspaceHoldTimer = null;
    _anchorBackspaceRepeatTimer?.cancel();
    _anchorBackspaceRepeatTimer = null;
    _anchorBackspaceDidRepeat = false;
  }

  void _startAnchorBackspaceRepeat() {
    _stopAnchorBackspaceRepeat();
    _anchorBackspaceHoldTimer = Timer(const Duration(milliseconds: 350), () {
      if (!mounted ||
          _anchorPointerId == null ||
          _anchorSwipeAction.value != 'backspace') {
        return;
      }
      _anchorBackspaceDidRepeat = true;
      _executeAnchorSwipeAction('backspace');
      _anchorBackspaceRepeatTimer =
          Timer.periodic(const Duration(milliseconds: 65), (timer) {
        if (!mounted ||
            _anchorPointerId == null ||
            _anchorSwipeAction.value != 'backspace') {
          timer.cancel();
          return;
        }
        _executeAnchorSwipeAction('backspace');
      });
    });
  }

  void _scheduleQuickDotAutoHide() {
    _quickDotHideTimer?.cancel();
    if (!_showRightQuickDot.value) return;
    _quickDotHideTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted && _anchorPointerId == null && !_quickDotTouching.value) {
        _showRightQuickDot.value = false;
      }
    });
  }

  void _resetLeftAnchorState() {
    _anchorLongPressDotTimer?.cancel();
    _anchorLongPressDotTimer = null;
    _stopAnchorBackspaceRepeat();
    if (_anchorSelectionMouseDown) {
      _anchorSelectionMouseDown = false;
      gFFI.inputModel.sendMouse('up', MouseButtons.left);
    }
    _anchorPointerId = null;
    _actionPointerId = null;
    _isAnchorActive.value = false;
    _anchorDidSelect.value = false;
    _anchorBoxSelectMode.value = false;
    _anchorSwipeAction.value = '';
    _activeAnchorRect = Rect.zero;
    _actionHasMoved = false;
    _anchorScrollX = 0;
    _anchorScrollY = 0;
    if (_showRightQuickDot.value && !_quickDotTouching.value) {
      _scheduleQuickDotAutoHide();
    }
  }

  void _updateAnchorSwipeAction(Offset globalPos) {
    final rect = _activeAnchorRect;
    String nextAction = '';
    if (!rect.isEmpty) {
      if (rect.contains(globalPos)) {
        final dxLeft = _anchorDownPos.dx - globalPos.dx;
        final dyAbs = (globalPos.dy - _anchorDownPos.dy).abs();
        if ((dxLeft >= 24.0 || (globalPos.dx <= 12.0 && dxLeft >= 14.0)) &&
            dxLeft > dyAbs) {
          nextAction = 'backspace';
        }
      } else {
        final dyTop = rect.top - globalPos.dy;
        final dyBottom = globalPos.dy - rect.bottom;
        final dxRight = globalPos.dx - rect.right;
        final dxLeftOut = rect.left - globalPos.dx;
        if (dyTop > 0 &&
            dyTop >= dxRight &&
            dyTop >= dyBottom &&
            dyTop >= dxLeftOut) {
          nextAction = _anchorDidSelect.value ? 'copy' : 'paste';
        } else if (dyBottom > 0 &&
            dyBottom >= dxRight &&
            dyBottom >= dyTop &&
            dyBottom >= dxLeftOut) {
          nextAction = _anchorDidSelect.value ? 'cut' : '';
        } else if (dxRight > 0 && dxRight >= dxLeftOut) {
          nextAction = 'escape';
        } else if (dxLeftOut > 0) {
          nextAction = 'backspace';
        }
      }
    }
    final prevAction = _anchorSwipeAction.value;
    if (prevAction != nextAction) {
      _anchorSwipeAction.value = nextAction;
      if (nextAction == 'backspace') {
        _startAnchorBackspaceRepeat();
      } else if (prevAction == 'backspace') {
        _stopAnchorBackspaceRepeat();
      }
    }
  }

  void _sendCtrlKey(String vkName) {
    if (!gFFI.inputModel.keyboardPerm || gFFI.inputModel.isViewCamera) return;
    bind.sessionInputKey(
      sessionId: gFFI.sessionId,
      name: vkName,
      down: false,
      press: true,
      alt: false,
      ctrl: true,
      shift: false,
      command: false,
    );
  }

  void _showAnchorSelectionMenu(Offset pos) {
    _anchorSelectionMenuPos.value = pos;
  }

  void _dismissAnchorSelectionMenu() {
    if (_anchorSelectionMenuPos.value != null) {
      _anchorSelectionMenuPos.value = null;
    }
  }

  void _executeAnchorSwipeAction(String action) {
    if (action.isEmpty) return;
    switch (action) {
      case 'copy':
        _sendCtrlKey('VK_C');
        break;
      case 'cut':
        _sendCtrlKey('VK_X');
        break;
      case 'paste':
        _sendCtrlKey('VK_V');
        break;
      case 'escape':
        if (gFFI.inputModel.keyboardPerm && !gFFI.inputModel.isViewCamera) {
          gFFI.inputModel.inputKey('VK_ESCAPE');
        }
        break;
      case 'backspace':
        if (gFFI.inputModel.keyboardPerm && !gFFI.inputModel.isViewCamera) {
          gFFI.inputModel.inputKey('VK_BACK');
        }
        break;
    }
  }

  void _handleAnchorActionDown(PointerDownEvent event) {
    _anchorLongPressDotTimer?.cancel();
    _anchorLongPressDotTimer = null;
    _dismissAnchorSelectionMenu();
    _actionPointerId = event.pointer;
    _actionDownPos = event.position;
    _actionDownTime = DateTime.now();
    _actionLastPos = event.position;
    _actionHasMoved = false;
  }

  Future<void> _handleAnchorActionMove(PointerMoveEvent event) async {
    if (event.pointer != _actionPointerId) return;
    final dist = (event.position - _actionDownPos).distance;
    if (!_actionHasMoved && dist > 6.0) {
      _actionHasMoved = true;
      if (_anchorBoxSelectMode.value) {
        _anchorDidSelect.value = true;
        if (!_anchorSelectionMouseDown) {
          _anchorSelectionMouseDown = true;
          await gFFI.inputModel.sendMouse('down', MouseButtons.left);
        }
      }
    }
    if (!_actionHasMoved) return;

    final delta = event.position - _actionLastPos;
    _actionLastPos = event.position;
    if (_anchorBoxSelectMode.value) {
      await gFFI.cursorModel.updatePan(delta, event.position, false);
    } else {
      _anchorScrollX += delta.dx;
      _anchorScrollY += delta.dy;
      final double speed = gFFI.ffiModel.anchorScrollSpeed.value.clamp(0.3, 2.0);
      final double threshold = 10.0 / speed;
      int scrollX = 0;
      int scrollY = 0;
      if (_anchorScrollX.abs() >= threshold) {
        scrollX = (_anchorScrollX / threshold).truncate();
        _anchorScrollX -= scrollX * threshold;
      }
      if (_anchorScrollY.abs() >= threshold) {
        scrollY = (_anchorScrollY / threshold).truncate();
        _anchorScrollY -= scrollY * threshold;
      }
      if ((scrollX != 0 || scrollY != 0) && !gFFI.inputModel.isViewCamera) {
        if (isRdp) {
          final cx = gFFI.cursorModel.x.toInt();
          final cy = gFFI.cursorModel.y.toInt();
          if (scrollY != 0) {
            RdpManager.instance.sendWheelEvent(false, scrollY, cx, cy);
          }
          if (scrollX != 0) {
            RdpManager.instance.sendWheelEvent(true, scrollX, cx, cy);
          }
        } else {
          await bind.sessionSendMouse(
              sessionId: gFFI.sessionId,
              msg: json.encode(gFFI.inputModel.modify({
                'id': gFFI.inputModel.id,
                'type': 'wheel',
                'x': scrollX.toString(),
                'y': scrollY.toString(),
              })));
        }
      }
    }
  }

  Future<void> _handleAnchorActionUp(PointerUpEvent event) async {
    if (event.pointer != _actionPointerId) return;
    final duration = DateTime.now().difference(_actionDownTime).inMilliseconds;
    final dist = (event.position - _actionDownPos).distance;
    final bool isTap = !_actionHasMoved && dist < 8.0 && duration < 500;
    _actionPointerId = null;
    _actionHasMoved = false;

    if (_anchorSelectionMouseDown) {
      _anchorSelectionMouseDown = false;
      await gFFI.inputModel.sendMouse('up', MouseButtons.left);
      _showAnchorSelectionMenu(event.position);
    } else if (isTap && _isAnchorActive.value) {
      // Direct left click at tapped position
      await gFFI.cursorModel.move(event.position.dx, event.position.dy);
      await gFFI.inputModel.tap(MouseButtons.left);
    }
  }

  void _handleAnchorActionCancel(PointerCancelEvent event) {
    if (event.pointer != _actionPointerId) return;
    _actionPointerId = null;
    _actionHasMoved = false;
    if (_anchorSelectionMouseDown) {
      _anchorSelectionMouseDown = false;
      gFFI.inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  Offset? _pointerDownPos;
  DateTime? _pointerDownTime;
  bool _pointerMoved = false;
  bool _pointerIsDown = false;
  bool _pendingTapForText = false;
  Timer? _pendingTapTimer;

  void _toggleControlBarOrientation() {
    _isControlBarVertical.value = !_isControlBarVertical.value;
    BotToast.showText(
      text: localeName.startsWith('zh')
          ? (_isControlBarVertical.value ? '控制栏已切换为纵向' : '控制栏已切换为横向')
          : (_isControlBarVertical.value
              ? 'Control bar: Vertical'
              : 'Control bar: Horizontal'),
    );
    if (mounted) setState(() {});
  }

  String _value = '';
  Orientation? _currentOrientation;
  final _uniqueKey = UniqueKey();
  Timer? _iosKeyboardWorkaroundTimer;

  final _blockableOverlayState = BlockableOverlayState();
  StreamSubscription? _displaysSubscription;
  StreamSubscription? _piIsSetSubscription;
  bool _hasAutoSwitchedDisplay = false;
  bool _firstImageReceived = false;
  int _initialDisplayCount = 0;
  bool _secondaryDisplayRequested = false;

  final keyboardVisibilityController = KeyboardVisibilityController();
  late final StreamSubscription<bool> keyboardSubscription;
  final FocusNode _mobileFocusNode = FocusNode();
  final FocusNode _physicalFocusNode = FocusNode();
  var _showEdit = false; // use soft keyboard
  // Reactive soft-keyboard visibility so overlays (frost mask) react to it.
  final RxBool _softKeyboardVisible = false.obs;
  bool _isStartMenuPushed = false;
  int? _preStartMenuDisplay;
  final Map<String, MemoryImage> _appIconMemoryCache = {};
  StreamSubscription? _textCursorSubscription;
  Timer? _textCursorPopupTimer;
  DateTime? _transferAllDoneAt;
  Timer? _transferHideTimer;

  InputModel get inputModel => gFFI.inputModel;
  SessionID get sessionId => gFFI.sessionId;

  final TextEditingController _textController =
      TextEditingController(text: initText);

  Offset? _fabPortraitPos;
  Offset? _fabLandscapePos;
  bool _isFabDragging = false;
  Offset _fabDragFingerStart = Offset.zero;
  Offset _fabDragInitPos = Offset.zero;

  Offset _getFabPosition(
      Orientation orientation, Size size, EdgeInsets padding) {
    if (orientation == Orientation.landscape) {
      if (_fabLandscapePos != null) return _fabLandscapePos!;
      final saved = bind.getLocalFlutterOption(k: 'float_ctrl_l_pos');
      if (saved.isNotEmpty) {
        try {
          final parts = saved.split(',');
          if (parts.length == 2) {
            final x = double.parse(parts[0]);
            final y = double.parse(parts[1]);
            final maxX = max(8.0, size.width - 48.0 - 8.0);
            final maxY = max(8.0, size.height - 48.0 - 8.0);
            _fabLandscapePos = Offset(x.clamp(8.0, maxX), y.clamp(8.0, maxY));
            return _fabLandscapePos!;
          }
        } catch (_) {}
      }
      final defaultX =
          max(8.0, size.width - 48.0 - max(16.0, padding.right + 12.0));
      final defaultY =
          max(8.0, size.height - 48.0 - max(16.0, padding.bottom + 12.0));
      _fabLandscapePos = Offset(defaultX, defaultY);
      return _fabLandscapePos!;
    } else {
      if (_fabPortraitPos != null) return _fabPortraitPos!;
      final saved = bind.getLocalFlutterOption(k: 'float_ctrl_p_pos');
      if (saved.isNotEmpty) {
        try {
          final parts = saved.split(',');
          if (parts.length == 2) {
            final x = double.parse(parts[0]);
            final y = double.parse(parts[1]);
            final maxX = max(8.0, size.width - 48.0 - 8.0);
            final maxY = max(8.0, size.height - 48.0 - 8.0);
            _fabPortraitPos = Offset(x.clamp(8.0, maxX), y.clamp(8.0, maxY));
            return _fabPortraitPos!;
          }
        } catch (_) {}
      }
      final defaultX =
          max(8.0, size.width - 48.0 - max(16.0, padding.right + 12.0));
      final defaultY =
          max(8.0, size.height - 48.0 - max(16.0, padding.bottom + 12.0));
      _fabPortraitPos = Offset(defaultX, defaultY);
      return _fabPortraitPos!;
    }
  }

  void _updateFabPosition(Orientation orientation, Offset newPos, Size size) {
    final maxX = max(8.0, size.width - 48.0 - 8.0);
    final maxY = max(8.0, size.height - 48.0 - 8.0);
    final clamped =
        Offset(newPos.dx.clamp(8.0, maxX), newPos.dy.clamp(8.0, maxY));
    if (orientation == Orientation.landscape) {
      _fabLandscapePos = clamped;
    } else {
      _fabPortraitPos = clamped;
    }
  }

  void _saveFabPosition(Orientation orientation) {
    final pos = orientation == Orientation.landscape
        ? _fabLandscapePos
        : _fabPortraitPos;
    if (pos == null) return;
    final key = orientation == Orientation.landscape
        ? 'float_ctrl_l_pos'
        : 'float_ctrl_p_pos';
    bind.setLocalFlutterOption(k: key, v: '${pos.dx},${pos.dy}');
  }

  _RemotePageState(String id) {
    initSharedStates(id);
    gFFI.chatModel.voiceCallStatus.value = VoiceCallStatus.notStarted;
    gFFI.dialogManager.loadMobileActionsOverlayVisible();
  }

  @override
  void initState() {
    RemotePage.activeSessionFFI = gFFI;
    _showBar.value = false;
    Timer.periodic(const Duration(milliseconds: 500), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (RemotePage.pendingShareFiles.isEmpty) {
        if (gFFI.ffiModel.permissions.isNotEmpty) {
          t.cancel();
        }
        return;
      }
      if (gFFI.ffiModel.permissions.isNotEmpty &&
          (RemotePage.pendingSharePeerId == null ||
              RemotePage.pendingSharePeerId == widget.id)) {
        final files = List<String>.from(RemotePage.pendingShareFiles);
        RemotePage.pendingShareFiles.clear();
        RemotePage.pendingSharePeerId = null;
        t.cancel();
        if (gFFI.ffiModel.permissions['file'] != false) {
          gFFI.fileModel.sendLocalFilesToShareCache(files);
          showToast('正在发送 ${files.length} 个分享文件到被控端缓存文件夹');
        }
      }
    });
    _appListRefreshTimer =
        Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted) return;
      if (!(gFFI.canvasModel.isSingleAppMode || widget.isMobileMode)) return;
      bind.sessionPeerOption(
        sessionId: gFFI.sessionId,
        name: 'get_window_list_auto',
        value: '',
      );
    });
    if (widget.isMobileMode) {
      if (!gFFI.ffiModel.touchMode) {
        gFFI.ffiModel.toggleTouchMode();
      }
      gFFI.ffiModel.touchPanMode.value = 'scroll';
      bind.mainSetLocalOption(key: 'touch_pan_mode', value: 'scroll');
      bind.mainSetPeerOptionSync(
          id: widget.id, key: 'custom-display-orientation', value: 'portrait');
    } else if (isSecondary && !gFFI.ffiModel.touchMode) {
      gFFI.ffiModel.toggleTouchMode();
    }
    // Set 120 FPS for USB secondary display to minimize sampling/VSync latency, 60 FPS for others
    final savedFps =
        bind.mainGetPeerOptionSync(id: widget.id, key: 'custom-fps');
    final defaultFps = isSecondary ? '120' : '60';
    final fpsVal = int.tryParse(savedFps.isNotEmpty ? savedFps : defaultFps) ??
        (isSecondary ? 120 : 60);
    if (savedFps.isEmpty) {
      bind.mainSetPeerOptionSync(
          id: widget.id, key: 'custom-fps', value: defaultFps);
    }
    bind.sessionSetCustomFps(sessionId: sessionId, fps: fpsVal);
    final savedQuality =
        bind.mainGetPeerOptionSync(id: widget.id, key: 'image-quality');
    if (savedQuality.isEmpty) {
      bind.mainSetPeerOptionSync(
          id: widget.id, key: 'image-quality', value: 'balanced');
    }
    final savedViewStyle =
        bind.mainGetPeerOptionSync(id: widget.id, key: 'view_style');
    if (isSecondary) {
      gFFI.canvasModel.isSingleAppMode = false;
      bind.sessionPeerOption(
          sessionId: sessionId, name: 'is_single_app_mode', value: 'N');
      bind.sessionSetViewStyle(sessionId: sessionId, value: kRemoteViewStyleAdaptive);
      gFFI.canvasModel.updateViewStyle();
    } else if (savedViewStyle.isNotEmpty) {
      bind.sessionSetViewStyle(sessionId: sessionId, value: savedViewStyle);
    }

    if (isSecondary) {
      final savedCodec =
          bind.mainGetPeerOptionSync(id: widget.id, key: 'codec-preference');
      final savedI444 = bind.mainGetPeerOptionSync(id: widget.id, key: 'i444');
      if (savedCodec.isEmpty) {
        bind.mainSetPeerOptionSync(
            id: widget.id, key: 'codec-preference', value: 'h264');
      }
      if (savedI444.isEmpty || savedI444 == 'N') {
        bind.mainSetPeerOptionSync(id: widget.id, key: 'i444', value: '');
      }

      _displaysSubscription = gFFI.ffiModel.pi.displays.listen((displays) {
        _checkAndAutoSwitchUsbDisplay(displays);
      });
    }
    _piIsSetSubscription = gFFI.ffiModel.pi.isSet.listen((isSet) {
      if (isSet) {
        bind.sessionPeerOption(
          sessionId: sessionId,
          name: 'get_window_list',
          value: '',
        );
      }
    });
    super.initState();
    _pushedFileWorker = ever(
        gFFI.fileModel.lastPushedFilePath, (path) {
      if (path.isEmpty || !mounted) return;
      _showOpenBubble(path.toString());
    });
    gFFI.ffiModel.updateEventListener(sessionId, widget.id);
    if (!isRdp) {
      gFFI.start(
        widget.id,
        password: widget.password,
        isSharedPassword: widget.isSharedPassword,
        forceRelay: widget.forceRelay,
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      SystemChrome.setEnabledSystemUIMode(
          isAndroid ? SystemUiMode.immersiveSticky : SystemUiMode.manual,
          overlays: []);
      if (!isRdp) {
        gFFI.dialogManager
            .showLoading(translate('Connecting...'), onCancel: closeConnection);
      } else {
        _startRdpSession();
      }
    });
    WakelockManager.enable(_uniqueKey);
    _physicalFocusNode.requestFocus();
    gFFI.inputModel.listenToMouse(true);
    _autoPopupKeyboardOnText.value =
        bind.mainGetLocalOption(key: 'auto_popup_keyboard_on_text') == 'true';
    _keyboardPopupMode.value =
        bind.mainGetLocalOption(key: 'keyboard_popup_mode');
    if (_keyboardPopupMode.value.isEmpty) {
      _keyboardPopupMode.value = 'tap';
    }
    _keyboardCursorMargin.value = (double.tryParse(
                bind.mainGetLocalOption(key: 'keyboard_cursor_margin')) ??
            40.0)
        .clamp(40.0, 240.0)
        .toDouble();
    _keyboardDismissMode.value =
        bind.mainGetLocalOption(key: 'keyboard_dismiss_mode');
    if (_keyboardDismissMode.value.isEmpty) {
      _keyboardDismissMode.value = 'any';
    }
    _keyboardPopupDelayMs.value = (int.tryParse(
            bind.mainGetLocalOption(key: 'keyboard_popup_delay_ms')) ??
        200);
    _textCursorSubscription = gFFI.cursorModel.isTextCursor.listen((isText) {
      _textCursorPopupTimer?.cancel();
      if (isText && _autoPopupKeyboardOnText.value) {
        if (_keyboardPopupMode.value == 'tap') {
          // 点击才弹出模式：严格仅当用户刚刚完成了一次有效点击，且当前没有在滑动/按住屏幕
          if (_pendingTapForText && !_pointerIsDown) {
            _pendingTapForText = false;
            _pendingTapTimer?.cancel();
            if (!_showEdit && !keyboardVisibilityController.isVisible) {
              openKeyboard();
            } else {
              _adjustCanvasForTextCursor();
            }
          }
        } else {
          // 自动弹出模式
          final delayMs = _keyboardPopupDelayMs.value;
          if (delayMs <= 0) {
            if (!_showEdit && !keyboardVisibilityController.isVisible) {
              openKeyboard();
            } else {
              _adjustCanvasForTextCursor();
            }
          } else {
            _textCursorPopupTimer = Timer(Duration(milliseconds: delayMs), () {
              if (mounted &&
                  gFFI.cursorModel.isTextCursor.value &&
                  _autoPopupKeyboardOnText.value) {
                if (!_showEdit && !keyboardVisibilityController.isVisible) {
                  openKeyboard();
                } else {
                  _adjustCanvasForTextCursor();
                }
              }
            });
          }
        }
      }
    });
    gFFI.qualityMonitorModel.checkShowQualityMonitor(sessionId);
    keyboardSubscription =
        keyboardVisibilityController.onChange.listen(onSoftKeyboardChanged);
    gFFI.chatModel
        .changeCurrentKey(MessageKey(widget.id, ChatModel.clientModeID));
    _blockableOverlayState.applyFfi(gFFI);
    gFFI.imageModel.addCallbackOnFirstImage((String peerId) {
      gFFI.dialogManager.dismissAll();
      if (isSecondary) {
        _firstImageReceived = true;
        _initialDisplayCount = gFFI.ffiModel.pi.displays.length;
        // Only request the virtual display here. The host creates it after
        // receiving this message, and the resulting display-list change
        // triggers the switch via the standard sessionSwitchDisplay path.
        _sendPhysicalResolutionToServer();
        // USB plugs the monitor in before login, so there may be no further
        // displays event. Apply the remembered choice immediately as well.
        _checkAndAutoSwitchUsbDisplay(gFFI.ffiModel.pi.displays);
      }
      gFFI.recordingModel
          .updateStatus(bind.sessionGetIsRecording(sessionId: gFFI.sessionId));
      if (gFFI.recordingModel.start) {
        showToast(translate('Automatically record outgoing sessions'));
      }
      _disableAndroidSoftKeyboard(
          isKeyboardVisible: keyboardVisibilityController.isVisible);
    });
    WidgetsBinding.instance.addObserver(this);
    if (isAndroid) {
      gFFI.invokeMethod("start_foreground");
    }
  }

  @override
  Future<void> dispose() async {
    _resetLeftAnchorState();
    _rdpStateWorker?.dispose();
    _rdpStateWorker = null;
    _rdpResizeTimer?.cancel();
    _rdpResizeTimer = null;
    if (isRdp) {
      RdpManager.instance.onDesktopResizedCallback = null;
      RdpManager.instance.onPointerPositionCallback = null;
      RdpManager.instance.onPointerUpdatedCallback = null;
      unawaited(RdpManager.instance.disconnect());
    }
    _pushedFileWorker?.dispose();
    _displaysSubscription?.cancel();
    _piIsSetSubscription?.cancel();
    _textCursorSubscription?.cancel();
    _textCursorPopupTimer?.cancel();
    _pendingTapTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(bind.sessionClose(sessionId: sessionId));
    // https://github.com/flutter/flutter/issues/64935
    if (identical(RemotePage.activeSessionFFI, gFFI)) {
      RemotePage.activeSessionFFI = null;
    }
    RemotePage.showFullScreenAppPicker.value = false;
    super.dispose();
    gFFI.dialogManager.hideMobileActionsOverlay(store: false);
    gFFI.inputModel.listenToMouse(false);
    gFFI.imageModel.disposeImage();
    gFFI.cursorModel.disposeImages();
    await gFFI.invokeMethod("enable_soft_keyboard", true);
    _mobileFocusNode.dispose();
    _physicalFocusNode.dispose();
    await gFFI.close();
    if (isAndroid && !gFFI.serverModel.isStart) {
      await gFFI.invokeMethod("stop_service");
    }
    _timer?.cancel();
    _transferHideTimer?.cancel();
    _appListRefreshTimer?.cancel();
    _collapseLongPressTimer?.cancel();
    _anchorLongPressDotTimer?.cancel();
    _quickDotHideTimer?.cancel();
    _quickDotDragTimer?.cancel();
    _iosKeyboardWorkaroundTimer?.cancel();
    SystemChrome.setPreferredOrientations([]);
    gFFI.dialogManager.dismissAll();
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual,
        overlays: SystemUiOverlay.values);
    WakelockManager.disable(_uniqueKey);
    await keyboardSubscription.cancel();
    removeSharedStates(widget.id);
    // `on_voice_call_closed` should be called when the connection is ended.
    // The inner logic of `on_voice_call_closed` will check if the voice call is active.
    // Only one client is considered here for now.
    gFFI.chatModel.onVoiceCallClosed("End connetion");
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      trySyncClipboard();
    }
  }

  // For client side
  // When swithing from other app to this app, try to sync clipboard.
  void trySyncClipboard() {
    gFFI.invokeMethod("try_sync_clipboard");
  }

  // to-do: It should be better to use transparent color instead of the bgColor.
  // But for now, the transparent color will cause the canvas to be white.
  // I'm sure that the white color is caused by the Overlay widget in BlockableOverlay.
  // But I don't know why and how to fix it.
  Widget emptyOverlay(Color bgColor) => BlockableOverlay(
        /// the Overlay key will be set with _blockableOverlayState in BlockableOverlay
        /// see override build() in [BlockableOverlay]
        state: _blockableOverlayState,
        underlying: Container(
          color: bgColor,
        ),
      );

  void onSoftKeyboardChanged(bool visible) {
    _softKeyboardVisible.value = visible;
    if (!visible) {
      final wasStartMenu = _isStartMenuPushed;
      _isStartMenuPushed = false;
      if (_preStartMenuDisplay != null) {
        final d = _preStartMenuDisplay!;
        _preStartMenuDisplay = null;
        if (d != gFFI.ffiModel.pi.currentDisplay) {
          openMonitorInTheSameTab(d, gFFI, gFFI.ffiModel.pi);
        }
      }
      SystemChrome.setEnabledSystemUIMode(
          isAndroid ? SystemUiMode.immersiveSticky : SystemUiMode.manual,
          overlays: []);
      // [pi.version.isNotEmpty] -> check ready or not, avoid login without soft-keyboard
      if (gFFI.chatModel.chatWindowOverlayEntry == null &&
          gFFI.ffiModel.pi.version.isNotEmpty) {
        gFFI.invokeMethod("enable_soft_keyboard", false);
      }

      _showEdit = false;
      _mobileFocusNode.unfocus();
      if (isAndroid) {
        Timer(const Duration(milliseconds: 50), () {
          if (mounted) _physicalFocusNode.requestFocus();
        });
      }
      gFFI.canvasModel.restoreMobileOffsetAfterSoftKeyboard();
      if (wasStartMenu) {
        // 收起软键盘就等于退出开始菜单：直接回到开始菜单之前选中的程序，
        // 远端那个开始菜单也会随之被切换掉的窗口关掉。
        gFFI.canvasModel.returnToSelectedApp();
      }

      // Workaround for iOS: physical keyboard input fails after virtual keyboard is hidden
      // https://github.com/flutter/flutter/issues/39900
      // https://github.com/rustdesk/rustdesk/discussions/11843#discussioncomment-13499698 - Virtual keyboard issue
      if (isIOS) {
        _iosKeyboardWorkaroundTimer?.cancel();
        _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 100), () {
          if (!mounted) return;
          _physicalFocusNode.unfocus();
          _iosKeyboardWorkaroundTimer = Timer(Duration(milliseconds: 50), () {
            if (!mounted) return;
            _physicalFocusNode.requestFocus();
          });
        });
      }
    } else {
      _iosKeyboardWorkaroundTimer?.cancel();
      _iosKeyboardWorkaroundTimer = null;
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        SystemChrome.setEnabledSystemUIMode(
            isAndroid ? SystemUiMode.immersiveSticky : SystemUiMode.manual,
            overlays: isAndroid ? [] : SystemUiOverlay.values);
        _mobileFocusNode.requestFocus();
      });
      if (_isStartMenuPushed) {
        _pushCanvasAboveKeyboardWhenVisible();
      }
      Timer(const Duration(milliseconds: 150), () {
        if (mounted) {
          if (_isStartMenuPushed) {
            _pushCanvasAboveKeyboardWhenVisible();
          } else {
            _adjustCanvasForTextCursor();
          }
        }
      });
      Timer(const Duration(milliseconds: 300), () {
        if (mounted) {
          if (_isStartMenuPushed) {
            _pushCanvasAboveKeyboardWhenVisible();
          } else {
            _adjustCanvasForTextCursor();
          }
        }
      });
      Timer(const Duration(milliseconds: 500), () {
        if (mounted && _isStartMenuPushed) {
          _pushCanvasAboveKeyboardWhenVisible();
        }
      });
    }
    // update for Scaffold
    setState(() {});
    gFFI.canvasModel.updateViewStyle();
  }

  void _handleIOSSoftKeyboardInput(String newValue) {
    var oldValue = _value;
    _value = newValue;
    var i = newValue.length - 1;
    for (; i >= 0 && newValue[i] != '1'; --i) {}
    var j = oldValue.length - 1;
    for (; j >= 0 && oldValue[j] != '1'; --j) {}
    if (i < j) j = i;
    var subNewValue = newValue.substring(j + 1);
    var subOldValue = oldValue.substring(j + 1);

    // get common prefix of subNewValue and subOldValue
    var common = 0;
    for (;
        common < subOldValue.length &&
            common < subNewValue.length &&
            subNewValue[common] == subOldValue[common];
        ++common) {}

    // get newStr from subNewValue
    var newStr = "";
    if (subNewValue.length > common) {
      newStr = subNewValue.substring(common);
    }

    // Set the value to the old value and early return if is still composing. (1 && 2)
    // 1. The composing range is valid
    // 2. The new string is shorter than the composing range.
    if (_textController.value.isComposingRangeValid) {
      final composingLength = _textController.value.composing.end -
          _textController.value.composing.start;
      if (composingLength > newStr.length) {
        _value = oldValue;
        return;
      }
    }

    // Delete the different part in the old value.
    for (i = 0; i < subOldValue.length - common; ++i) {
      inputModel.inputKey('VK_BACK');
    }

    // Input the new string.
    if (newStr.length > 1) {
      if (isRdp) {
        RdpManager.instance.sendUnicodeText(newStr);
      } else {
        bind.sessionInputString(sessionId: sessionId, value: newStr);
      }
    } else {
      inputChar(newStr);
    }
  }

  void _handleNonIOSSoftKeyboardInput(String newValue) {
    var oldValue = _value;
    _value = newValue;
    if (oldValue == newValue) {
      return;
    }

    int prefix = 0;
    final minLen = min(oldValue.length, newValue.length);
    while (prefix < minLen && oldValue[prefix] == newValue[prefix]) {
      prefix++;
    }

    int suffix = 0;
    while (suffix < minLen - prefix &&
        oldValue[oldValue.length - 1 - suffix] ==
            newValue[newValue.length - 1 - suffix]) {
      suffix++;
    }

    // If the entire placeholder was replaced (e.g. paste over all '1's), don't
    // emit 1024 backspaces; just input the new text.
    final isFullReplace =
        oldValue.isNotEmpty && newValue.isNotEmpty && prefix == 0 && suffix == 0;
    final deletedCount = isFullReplace ? 0 : (oldValue.length - prefix - suffix);
    final content = isFullReplace
        ? newValue
        : newValue.substring(prefix, newValue.length - suffix);

    for (int i = 0; i < deletedCount; i++) {
      inputModel.inputKey('VK_BACK');
    }

    if (content.isNotEmpty) {
      if (content.length > 1) {
        if (!isFullReplace &&
            content.length == 2 &&
            (content == '""' ||
                content == '()' ||
                content == '[]' ||
                content == '<>' ||
                content == "{}" ||
                content == '”“' ||
                content == '《》' ||
                content == '（）' ||
                content == '【】')) {
          // can not only input content[0], because when input ], [ are also auo insert, which cause ] never be input
          if (isRdp) {
            RdpManager.instance.sendUnicodeText(content);
          } else {
            bind.sessionInputString(sessionId: sessionId, value: content);
          }
          openKeyboard();
          return;
        }
        if (isRdp) {
          RdpManager.instance.sendUnicodeText(content);
        } else {
          bind.sessionInputString(sessionId: sessionId, value: content);
        }
      } else {
        inputChar(content);
      }
    }
  }

  // handle mobile virtual keyboard
  void handleSoftKeyboardInput(String newValue) {
    if (isIOS) {
      _handleIOSSoftKeyboardInput(newValue);
    } else {
      _handleNonIOSSoftKeyboardInput(newValue);
    }
  }

  void inputChar(String char) {
    if (char == '\n') {
      char = 'VK_RETURN';
    } else if (char == ' ') {
      char = 'VK_SPACE';
    }
    inputModel.inputKey(char);
  }

  void _closeSoftKeyboard() {
    _showEdit = false;
    _softKeyboardVisible.value = false;
    gFFI.invokeMethod("enable_soft_keyboard", false);
    _mobileFocusNode.unfocus();
    if (isAndroid) {
      _physicalFocusNode.requestFocus();
    }
    gFFI.canvasModel.restoreMobileOffsetAfterSoftKeyboard();
    if (mounted) setState(() {});
  }

  void _adjustCanvasForTextCursor([double? forcedKeyboardHeight]) {
    if (!_autoPopupKeyboardOnText.value) return;
    if (!gFFI.cursorModel.isTextCursor.value) return;

    final media = MediaQuery.of(context);
    final viewInsetsBottom = forcedKeyboardHeight ?? media.viewInsets.bottom;

    // 悬浮小键盘时（viewInsets.bottom <= 0，没有挤占底部窗口），完全不挪动画布
    if (viewInsetsBottom <= 0) return;

    final margin = _keyboardCursorMargin.value;
    final screenH = media.size.height;
    final keyboardTop = screenH - viewInsetsBottom;

    gFFI.canvasModel.adjustForKeyboardAboveCursor(
      keyboardTop: keyboardTop,
      margin: margin,
    );
  }

  void _pushCanvasAboveKeyboardWhenVisible() {
    void tryPush() {
      if (!mounted) return;
      final media = MediaQuery.of(context);
      double kbHeight = media.viewInsets.bottom;
      if (kbHeight <= 0) {
        kbHeight = media.size.height * 0.38;
      }
      if (kbHeight > 50) {
        if (_isStartMenuPushed) {
          // 开始菜单期间底栏也会显示在键盘正上方，画面要多让出底栏的高度，
          // 否则底栏会盖住开始菜单底部。
          gFFI.canvasModel.pushCanvasToRemoteBottomLeft(
              kbHeight + gFFI.canvasModel.singleAppDockHeight);
        } else {
          gFFI.canvasModel.pushCanvasAboveKeyboard(kbHeight, alignLeft: true);
        }
      }
    }

    for (final delay in [100, 200, 350, 500, 700]) {
      Timer(Duration(milliseconds: delay), tryPush);
    }
  }

  void openKeyboard() {
    gFFI.canvasModel.saveMobileOffsetBeforeSoftKeyboard();
    gFFI.invokeMethod("enable_soft_keyboard", true);
    // destroy first, so that our _value trick can work
    _value = initText;
    _textController.text = _value;
    _textController.selection = TextSelection.collapsed(offset: _value.length);
    setState(() => _showEdit = false);
    _timer?.cancel();
    _timer = Timer(kMobileDelaySoftKeyboard, () {
      // show now, and sleep a while to requestFocus to
      // make sure edit ready, so that keyboard won't show/hide/show/hide happen
      setState(() {
        _showEdit = true;
        _softKeyboardVisible.value = true;
      });
      _timer?.cancel();
      _timer = Timer(kMobileDelaySoftKeyboardFocus, () {
        SystemChrome.setEnabledSystemUIMode(
            isAndroid ? SystemUiMode.immersiveSticky : SystemUiMode.manual,
            overlays: isAndroid ? [] : SystemUiOverlay.values);
        _mobileFocusNode.requestFocus();
      });
    });
  }

  void _checkAndAutoSwitchUsbDisplay(List<Display> displays) {
    // Only a secondary-display session restores a display choice. A normal
    // remote-control connection must never be moved off the primary monitor.
    if (!isSecondary) return;
    if (displays.isEmpty) return;
    // Never switch before the first frame: the loading dialog is dismissed and
    // the toolbar is driven by that callback, so an early switch leaves the
    // page black with no controls.
    if (!_firstImageReceived) return;
    if (_hasAutoSwitchedDisplay) return;

    // Only switch if a new virtual monitor has actually been added and enumerated
    // (display count increased beyond initial physical display count).
    // If the host has multiple physical monitors, we must NOT switch prematurely
    // while displays.length <= _initialDisplayCount.
    // For reused monitors (where count does not increase), the host explicitly
    // sends follow_current_display to select the exact display index.
    int targetIndex = -1;
    for (int i = 0; i < displays.length; i++) {
      if (displays[i].isVirtualDisplayResolution) {
        targetIndex = i;
        break;
      }
    }
    if (targetIndex == -1) {
      if (displays.length > _initialDisplayCount) {
        targetIndex = displays.length - 1;
      } else {
        return;
      }
    }

    _hasAutoSwitchedDisplay = true;

    final saved =
        bind.mainGetPeerOptionSync(id: widget.id, key: 'usb_selected_display');
    final stayOnPrimary = saved == '0';
    final finalIndex = stayOnPrimary ? 0 : targetIndex;

    if (finalIndex != gFFI.ffiModel.pi.currentDisplay) {
      debugPrint('Switching to secondary display: $finalIndex (${displays.length} displays)');
      openMonitorInTheSameTab(finalIndex, gFFI, gFFI.ffiModel.pi);
      BotToast.showText(
        text: 'Switched to secondary display (Screen ${finalIndex + 1})',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isTablet = isTabletLayoutMode(context);

    return WillPopScope(
      onWillPop: () async {
        clientClose(sessionId, gFFI);
        return false;
      },
      child: Scaffold(
          extendBody: true,
          extendBodyBehindAppBar: true,
          resizeToAvoidBottomInset: isAndroid ? false : true,
          floatingActionButtonLocation: null,
          floatingActionButton: null,
          bottomNavigationBar: isRdp
              ? null
              : Obx(() => Stack(
                    alignment: Alignment.bottomCenter,
                    children: [
                      gFFI.ffiModel.pi.isSet.isTrue &&
                              gFFI.ffiModel.waitForFirstImage.isTrue
                          ? emptyOverlay(MyTheme.canvasColor)
                          : () {
                              gFFI.ffiModel.tryShowAndroidActionsOverlay();
                              return const Offstage();
                            }(),
                      _showGestureHelp ? getGestureHelp() : const Offstage(),
                      gFFI.ffiModel.pi.isSet.isFalse
                          ? emptyOverlay(MyTheme.canvasColor)
                          : const Offstage(),
                    ],
                  )),
          body: Obx(
            () => getRawPointerAndKeyBody(Overlay(
              initialEntries: [
                OverlayEntry(builder: (context) {
                  return Container(
                    color: kColorCanvas,
                    child: isWebDesktop
                        ? getBodyForDesktopWithListener()
                        : SafeArea(
                            left: !isAndroid,
                            right: !isAndroid,
                            top: !isAndroid,
                            bottom: !isAndroid,
                            child:
                                OrientationBuilder(builder: (ctx, orientation) {
                              if (_currentOrientation != orientation) {
                                Timer(const Duration(milliseconds: 200), () {
                                  gFFI.dialogManager
                                      .resetMobileActionsOverlay(ffi: gFFI);
                                  _currentOrientation = orientation;
                                  _isControlBarVertical.value =
                                      orientation == Orientation.landscape;
                                  gFFI.canvasModel.updateViewStyle();
                                });
                              }
                              return Container(
                                color: MyTheme.canvasColor,
                                child: getBodyForMobile(),
                              );
                            }),
                          ),
                  );
                })
              ],
            )),
          )),
    );
  }

  Widget getRawPointerAndKeyBody(Widget child) {
    final ffiModel = Provider.of<FfiModel>(context);
    final body = gFFI.ffiModel.pi.isSet.isTrue
        ? RawKeyFocusScope(
            focusNode: _physicalFocusNode,
            inputModel: inputModel,
            child: child)
        : child;
    if (!isWebDesktop) {
      return body;
    }
    return RawPointerMouseRegion(
      cursor: ffiModel.keyboard ? SystemMouseCursors.none : MouseCursor.defer,
      inputModel: inputModel,
      // Disable RawKeyFocusScope before the connecting is established.
      // The "Delete" key on the soft keyboard may be grabbed when inputting the password dialog.
      child: body,
    );
  }

  Widget _buildFloatingControlBar(
      Orientation orientation, Size size, EdgeInsets padding, Offset fabPos) {
    if (!_isControlBarVerticalInit) {
      _isControlBarVertical.value = orientation == Orientation.landscape;
      _isControlBarVerticalInit = true;
    }
    final bool isBarVertical = _isControlBarVertical.value;
    final ffiModel = Provider.of<FfiModel>(context);

    Widget buildBtn(
        {required Widget icon,
        required VoidCallback? onPressed,
        VoidCallback? onLongPress,
        Color? backgroundColor,
        BorderRadius? borderRadius,
        String? tooltip}) {
      Widget btn = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        onLongPress: onLongPress,
        child: Container(
          width: 38,
          height: 38,
          decoration: backgroundColor != null
              ? BoxDecoration(
                  color: backgroundColor,
                  borderRadius: borderRadius ?? BorderRadius.circular(19),
                  border: Border.all(
                    color: Colors.white24,
                    width: 0.8,
                  ),
                )
              : null,
          alignment: Alignment.center,
          child: icon,
        ),
      );
      if (tooltip != null) {
        return Tooltip(message: tooltip, child: btn);
      }
      return btn;
    }

    final featureButtons = <Widget>[
      // 1. Disconnect / Close
      buildBtn(
        icon: const Icon(Icons.clear, color: Colors.white, size: 20),
        tooltip: translate('Close'),
        onPressed: () {
          clientClose(sessionId, gFFI);
        },
      ),
      // 2. Display / Monitor
      Obx(() => buildBtn(
            icon: Icon(
              Icons.tv,
              color: gFFI.qualityMonitorModel.isFastCap.value
                  ? const Color(0xFF00E676)
                  : Colors.white,
              size: 20,
            ),
            tooltip: translate('Display'),
            onPressed: () {
              setState(() => _showEdit = false);
              showOptions(context, widget.id, gFFI.dialogManager);
            },
          )),
      // 3. Soft Keyboard
      if (!isWebDesktop && !ffiModel.viewOnly && ffiModel.keyboard)
        buildBtn(
          icon: const Icon(Icons.keyboard, color: Colors.white, size: 20),
          tooltip: translate('Keyboard'),
          onPressed: openKeyboard,
          onLongPress: () async {
            final cur = !_autoPopupKeyboardOnText.value;
            _autoPopupKeyboardOnText.value = cur;
            await bind.mainSetLocalOption(
              key: 'auto_popup_keyboard_on_text',
              value: cur ? 'true' : 'false',
            );
            BotToast.showText(
              text: localeName.startsWith('zh')
                  ? (cur ? '已开启光标变为文本时自动弹出软键盘' : '已关闭文本光标自动弹出软键盘')
                  : (cur
                      ? 'Auto keyboard on text cursor enabled'
                      : 'Auto keyboard on text cursor disabled'),
            );
          },
        ),
      // 3.1 Shortcut Keys (Key Help Tools) toggle
      if (!isWebDesktop && !ffiModel.viewOnly && ffiModel.keyboard)
        Obx(() => buildBtn(
              icon: Icon(
                Icons.keyboard_command_key,
                color: !_keyHelpCollapsed.value ? Colors.white : Colors.white70,
                size: 20,
              ),
              backgroundColor: !_keyHelpCollapsed.value
                  ? const Color(0xFF0071FF) // 展开时高亮蓝色底色
                  : const Color(0x604A5568), // 收起时暗灰色底色
              borderRadius: BorderRadius.circular(19),
              tooltip: localeName.startsWith('zh')
                  ? (!_keyHelpCollapsed.value
                      ? '快捷按键 (已展开，点击收起)'
                      : '快捷按键 (点击展开)')
                  : (!_keyHelpCollapsed.value
                      ? 'Shortcut Keys (Active)'
                      : 'Shortcut Keys'),
              onPressed: () {
                _keyHelpCollapsed.value = !_keyHelpCollapsed.value;
                bind.mainSetLocalOption(
                  key: 'key_help_tools_collapsed',
                  value: _keyHelpCollapsed.value ? 'Y' : 'N',
                );
                if (mounted) setState(() {});
              },
            )),
      // 4.1 Remote Microphone toggle
      if (!isWeb && !isRdp)
        Obx(() {
          final status = gFFI.chatModel.voiceCallStatus.value;
          final active = status == VoiceCallStatus.connected;
          final waiting = status == VoiceCallStatus.waitingForResponse;
          return buildBtn(
            icon: Icon(
              active || waiting ? Icons.mic_rounded : Icons.mic_none_rounded,
              color: active || waiting ? Colors.white : Colors.white70,
              size: 20,
            ),
            backgroundColor: active
                ? const Color(0xFF0071FF)
                : (waiting
                    ? Colors.orange.withOpacity(0.85)
                    : const Color(0x604A5568)),
            borderRadius: BorderRadius.circular(19),
            tooltip: active
                ? '远程麦克风已激活（点击关闭）'
                : (waiting ? '等待接听…（点击取消）' : '开启远程麦克风'),
            onPressed: _toggleRemoteMic,
          );
        }),
      // Peer Android Actions
      if (gFFI.ffiModel.isPeerAndroid &&
          !isWebDesktop &&
          !ffiModel.viewOnly &&
          ffiModel.keyboard)
        buildBtn(
          icon: const Icon(Icons.build, color: Colors.white, size: 20),
          tooltip: 'Android Actions',
          onPressed: () =>
              gFFI.dialogManager.toggleMobileActionsOverlay(ffi: gFFI),
        ),
      // 5. Mouse / Touch Mode unified single-tap toggle
      if (!isWebDesktop && !ffiModel.viewOnly && ffiModel.keyboard)
        buildBtn(
          icon: Icon(
            ffiModel.touchMode ? Icons.touch_app : Icons.mouse,
            color: Colors.white,
            size: 20,
          ),
          backgroundColor: const Color(0xFF0071FF),
          borderRadius: BorderRadius.circular(19),
          tooltip: ffiModel.touchMode
              ? (localeName.startsWith('zh')
                  ? '触屏模式 (单击切换鼠标，长按打开手势说明)'
                  : 'Touch Mode (Tap to switch Mouse, long press for help)')
              : (localeName.startsWith('zh')
                  ? '鼠标模式 (单击切换触屏，长按打开手势说明)'
                  : 'Mouse Mode (Tap to switch Touch, long press for help)'),
          onPressed: () {
            ffiModel.toggleTouchMode();
            bind.mainSetLocalOption(
              key: kOptionTouchMode,
              value: ffiModel.touchMode ? 'Y' : 'N',
            );
            BotToast.showText(
              text: ffiModel.touchMode
                  ? (localeName.startsWith('zh')
                      ? '已切换至触屏模式'
                      : 'Switched to Touch Mode')
                  : (localeName.startsWith('zh')
                      ? '已切换到鼠标模式'
                      : 'Switched to Mouse Mode'),
            );
            if (mounted) setState(() {});
          },
          onLongPress: () {
            setState(() => _showGestureHelp = !_showGestureHelp);
          },
        ),
      // 5.0 Mobile Mode quick app switcher
      if (widget.isMobileMode &&
          !isWebDesktop &&
          !ffiModel.viewOnly &&
          ffiModel.keyboard)
        buildBtn(
          icon: const Icon(
            Icons.dashboard_customize,
            color: Colors.greenAccent,
            size: 20,
          ),
          tooltip: localeName.startsWith('zh')
              ? '手机模式: 选择程序并在虚拟屏全屏'
              : 'Mobile Mode: Select App & Maximize',
          onPressed: () async {
            await bind.sessionPeerOption(
                sessionId: gFFI.sessionId, name: 'get_window_list', value: '');
          },
        ),
      // 5.1 One-Finger Move quick toggle (when enabled in gesture settings)
      if (ffiModel.showTouchPanInToolbar.value &&
          !isWebDesktop &&
          !ffiModel.viewOnly &&
          ffiModel.keyboard)
        buildBtn(
          icon: Icon(
            ffiModel.touchPanMode.value == 'scroll'
                ? Icons.swap_vert
                : Icons.text_fields,
            color: Colors.white,
            size: 20,
          ),
          tooltip: ffiModel.touchPanMode.value == 'scroll'
              ? (localeName.startsWith('zh')
                  ? '单指移动: 滚动屏幕 (点击切换为选择文字)'
                  : 'One-Finger: Scroll (Tap for select)')
              : (localeName.startsWith('zh')
                  ? '单指移动: 选择文字 (点击切换为滚动屏幕)'
                  : 'One-Finger: Select (Tap for scroll)'),
          onPressed: () {
            ffiModel.toggleTouchPanMode();
            BotToast.showText(
              text: ffiModel.touchPanMode.value == 'scroll'
                  ? (localeName.startsWith('zh')
                      ? '单指移动: 滚动屏幕 (跟手滑动)'
                      : 'One-Finger: Scroll Screen')
                  : (localeName.startsWith('zh')
                      ? '单指移动: 选择文字 (拖拽划词)'
                      : 'One-Finger: Select Text'),
            );
            if (mounted) setState(() {});
          },
        ),
      // 5.2 Two-Finger Zoom quick toggle (when enabled in gesture settings)
      if (ffiModel.showTouchZoomInToolbar.value &&
          !isWebDesktop &&
          !ffiModel.viewOnly &&
          ffiModel.keyboard)
        buildBtn(
          icon: Icon(
            ffiModel.touchZoomMode.value == 'remote'
                ? Icons.zoom_in
                : Icons.zoom_out_map,
            color: Colors.white,
            size: 20,
          ),
          tooltip: ffiModel.touchZoomMode.value == 'remote'
              ? (localeName.startsWith('zh')
                  ? '双指缩放: 远程缩放 (点击切换为缩放画布)'
                  : 'Pinch: Remote Zoom (Tap for canvas)')
              : (localeName.startsWith('zh')
                  ? '双指缩放: 缩放画布 (点击切换为远程缩放)'
                  : 'Pinch: Canvas Zoom (Tap for remote)'),
          onPressed: () {
            ffiModel.toggleTouchZoomMode();
            BotToast.showText(
              text: ffiModel.touchZoomMode.value == 'canvas'
                  ? (localeName.startsWith('zh')
                      ? '双指缩放: 缩放画布'
                      : 'Two-Finger: Canvas Zoom')
                  : (localeName.startsWith('zh')
                      ? '双指缩放: 远程缩放 (以手机中点缩放应用)'
                      : 'Two-Finger: Remote Zoom'),
            );
            if (mounted) setState(() {});
          },
        ),
      // 7. File transfer status (both incoming from peer and outgoing get-from-client transfers)
      if (!isRdp)
      Obx(() {
        final allTransferJobs = gFFI.fileModel.jobController.jobTable
            .where((j) =>
                (j.isRemoteToLocal || j.type == JobType.transfer) &&
                (j.state == JobState.inProgress ||
                    j.state == JobState.paused ||
                    j.state == JobState.done ||
                    j.state == JobState.error))
            .toList();
        if (allTransferJobs.isEmpty) {
          _transferAllDoneAt = null;
          _transferHideTimer?.cancel();
          _transferHideTimer = null;
          return const SizedBox.shrink();
        }
        final activeJobs = allTransferJobs
            .where((j) => j.state == JobState.inProgress)
            .toList();
        final pausedJobs =
            allTransferJobs.where((j) => j.state == JobState.paused).toList();
        final doneJobs =
            allTransferJobs.where((j) => j.state == JobState.done).toList();
        final errorJobs =
            allTransferJobs.where((j) => j.state == JobState.error).toList();
        double totalPercent;
        double totalSpeed = 0;
        if (activeJobs.isNotEmpty) {
          _transferAllDoneAt = null;
          _transferHideTimer?.cancel();
          _transferHideTimer = null;
          int totalBytes = 0;
          int doneBytes = 0;
          for (final j in activeJobs) {
            totalBytes += j.totalSize;
            doneBytes += j.finishedSize;
            totalSpeed += j.speed;
          }
          totalPercent = totalBytes > 0
              ? (doneBytes.toDouble() / totalBytes).clamp(0.0, 1.0)
              : activeJobs.last.percent.clamp(0.0, 1.0);
        } else if (pausedJobs.isNotEmpty) {
          _transferAllDoneAt = null;
          _transferHideTimer?.cancel();
          _transferHideTimer = null;
          totalPercent = pausedJobs.last.percent.clamp(0.0, 1.0);
        } else if (errorJobs.isNotEmpty && doneJobs.isEmpty) {
          _transferAllDoneAt = null;
          _transferHideTimer?.cancel();
          _transferHideTimer = null;
          totalPercent = 0.0;
        } else {
          totalPercent = 1.0;
          if (_transferAllDoneAt == null) {
            _transferAllDoneAt = DateTime.now();
            _transferHideTimer?.cancel();
            _transferHideTimer = Timer(const Duration(minutes: 5), () {
              if (mounted) setState(() {});
            });
          } else if (DateTime.now().difference(_transferAllDoneAt!) >=
                  const Duration(minutes: 5) &&
              errorJobs.isEmpty) {
            return const SizedBox.shrink();
          }
        }
        final hasError = errorJobs.isNotEmpty;
        final speedText =
            totalSpeed > 0 ? '${readableFileSize(totalSpeed)}/s' : '';
        final percentText = hasError &&
                activeJobs.isEmpty &&
                pausedJobs.isEmpty &&
                doneJobs.isEmpty
            ? '超时'
            : (activeJobs.isEmpty && pausedJobs.isNotEmpty
                ? '已暂停'
                : '${(totalPercent * 100).toStringAsFixed(0)}%');
        final badgeCount = activeJobs.isNotEmpty
            ? activeJobs.length
            : (pausedJobs.isNotEmpty ? pausedJobs.length : doneJobs.length);
        return Stack(
          alignment: Alignment.center,
          children: [
            buildBtn(
              icon: SizedBox(
                width: 30,
                height: 30,
                child: CircularProgressIndicator(
                  value: totalPercent,
                  backgroundColor: Colors.white24,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    hasError && activeJobs.isEmpty
                        ? Colors.redAccent
                        : Colors.white,
                  ),
                  strokeWidth: 3,
                ),
              ),
              tooltip: hasError ? '传输失败/超时，点击清除' : '文件传输',
              onPressed: () {
                if (hasError) {
                  gFFI.fileModel.jobController.clearFailedTransferJobs();
                  showToast('已清除超时/失败的传输任务');
                  if (activeJobs.isEmpty && doneJobs.isEmpty) {
                    return;
                  }
                }
                _showFileTransferSheet();
              },
            ),
            IgnorePointer(
              child: Text(
                speedText.isEmpty ? percentText : speedText,
                style: TextStyle(
                    color: hasError && activeJobs.isEmpty && doneJobs.isEmpty
                        ? Colors.redAccent
                        : Colors.white,
                    fontSize: 7.5,
                    fontWeight: FontWeight.bold),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (hasError)
              Positioned(
                right: 2,
                top: 2,
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: Colors.red,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    constraints: const BoxConstraints(minWidth: 15),
                    child: const Text(
                      '!',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              )
            else if (badgeCount > 1)
              Positioned(
                right: 2,
                top: 2,
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 4, vertical: 1),
                    decoration: BoxDecoration(
                      color: MyTheme.accent,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    constraints: const BoxConstraints(minWidth: 15),
                    child: Text(
                      badgeCount > 99 ? '99+' : '$badgeCount',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 9,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      }),
      // 8. More Actions
      buildBtn(
        icon: const Icon(Icons.more_vert, color: Colors.white, size: 20),
        tooltip: translate('Actions'),
        onPressed: () {
          setState(() => _showEdit = false);
          showActions(widget.id);
        },
      ),
    ];

    final totalCount = featureButtons.length + 1; // including collapse button
    final double neededLength = totalCount * 38.0 + 8.0;

    final double barWidth = isBarVertical
        ? 48.0
        : min(neededLength, size.width - padding.left - padding.right - 16.0);
    final double barHeight = isBarVertical
        ? min(neededLength, size.height - padding.top - padding.bottom - 16.0)
        : 48.0;

    bool collapseAtStart;
    IconData collapseIcon;
    double barX;
    double barY;

    if (isBarVertical) {
      barX = fabPos.dx;
      if (fabPos.dy > size.height / 2) {
        // More space above -> expands UPWARDS
        // [收起箭头] placed at BOTTOM (end of list) so it stays exactly at fabPos.dy!
        collapseAtStart = false;
        collapseIcon = Icons.expand_more;
        barY = fabPos.dy + 48.0 - barHeight;
      } else {
        // More space below -> expands DOWNWARDS
        // [收起箭头] placed at TOP (start of list) so it stays exactly at fabPos.dy!
        collapseAtStart = true;
        collapseIcon = Icons.expand_less;
        barY = fabPos.dy;
      }
    } else {
      barY = fabPos.dy;
      if (fabPos.dx > size.width / 2) {
        // More space to the left -> expands LEFTWARDS
        // [收起箭头] placed at RIGHT (end of list) so it stays exactly at fabPos.dx!
        collapseAtStart = false;
        collapseIcon = Icons.chevron_right;
        barX = fabPos.dx + 48.0 - barWidth;
      } else {
        // More space to the right -> expands RIGHTWARDS
        // [收起箭头] placed at LEFT (start of list) so it stays exactly at fabPos.dx!
        collapseAtStart = true;
        collapseIcon = Icons.chevron_left;
        barX = fabPos.dx;
      }
    }

    final collapseBtn = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        _fabDragFingerStart = event.position;
        _fabDragInitPos = fabPos;
        _isFabDragging = false;
        _isCollapseLongPressed = false;
        _collapseLongPressTimer?.cancel();
        _collapseLongPressTimer = Timer(const Duration(milliseconds: 500), () {
          if (!_isFabDragging) {
            _isCollapseLongPressed = true;
            HapticFeedback.mediumImpact();
            _toggleControlBarOrientation();
          }
        });
      },
      onPointerMove: (event) {
        final delta = event.position - _fabDragFingerStart;
        if (!_isFabDragging && delta.distance > 4.0) {
          _isFabDragging = true;
          _collapseLongPressTimer?.cancel();
        }
        if (_isFabDragging) {
          setState(() {
            _updateFabPosition(
              orientation,
              _fabDragInitPos + delta,
              size,
            );
          });
        }
      },
      onPointerUp: (event) {
        _collapseLongPressTimer?.cancel();
        if (_isCollapseLongPressed) {
          _isCollapseLongPressed = false;
          return;
        }
        if (_isFabDragging) {
          _saveFabPosition(orientation);
          _isFabDragging = false;
        } else {
          _showBar.value = false;
          if (mounted) setState(() {});
        }
      },
      onPointerCancel: (event) {
        _collapseLongPressTimer?.cancel();
        if (_isFabDragging) {
          _saveFabPosition(orientation);
          _isFabDragging = false;
        }
      },
      child: Tooltip(
        message: translate('Collapse') +
            (localeName.startsWith('zh')
                ? ' (长按切换控制栏横竖方向)'
                : ' (Long press to toggle toolbar orientation)'),
        child: Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          child: Icon(collapseIcon, color: Colors.white, size: 22),
        ),
      ),
    );

    final buttons = <Widget>[];
    if (collapseAtStart) {
      buttons.add(collapseBtn);
      buttons.addAll(featureButtons);
    } else {
      buttons.addAll(featureButtons);
      buttons.add(collapseBtn);
    }

    // Clamp strictly within safe area
    final minLeft = padding.left + 8.0;
    final maxLeft = max(minLeft, size.width - padding.right - barWidth - 8.0);
    final minTop = padding.top + 8.0;
    final maxTop = max(minTop, size.height - padding.bottom - barHeight - 8.0);

    final clampedX = barX.clamp(minLeft, maxLeft);
    final clampedY = barY.clamp(minTop, maxTop);

    return Positioned(
      left: clampedX,
      top: clampedY,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {}, // Prevent taps on toolbar from falling through to canvas
        child: Material(
          color: Colors.transparent,
          elevation: 8.0,
          borderRadius: BorderRadius.circular(24.0),
          child: Container(
            width: isBarVertical ? barWidth : null,
            height: isBarVertical ? null : barHeight,
            constraints: BoxConstraints(
              maxWidth: barWidth,
              maxHeight: barHeight,
            ),
            decoration: BoxDecoration(
              color: const Color(0xC80071FF), // 半透明蓝色质感
              borderRadius: BorderRadius.circular(24.0),
              border: Border.all(
                color: const Color(0x60FFFFFF),
                width: 1.0,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x40000000),
                  blurRadius: 8.0,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            padding: EdgeInsets.symmetric(
              horizontal: 4.0,
              vertical: isBarVertical ? 4.0 : 2.0,
            ),
            child: SingleChildScrollView(
              scrollDirection: isBarVertical ? Axis.vertical : Axis.horizontal,
              child: isBarVertical
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: buttons,
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: buttons,
                    ),
            ),
          ),
        ),
      ),
    );
  }

  bool get showCursorPaint =>
      !gFFI.ffiModel.isPeerAndroid &&
      !gFFI.canvasModel.cursorEmbedded &&
      !gFFI.inputModel.relativeMouseMode.value;

  Widget _buildKeyHelpTools(bool isTablet, bool keyboardIsVisible) {
    return Obx(() => KeyHelpTools(
        isTablet: isTablet,
        showBar: _showBar.value,
        keyboardIsVisible: keyboardIsVisible,
        showGestureHelp: _showGestureHelp,
        collapsed: _keyHelpCollapsed.value,
        onCollapseToggle: (val) {
          _keyHelpCollapsed.value = val;
          bind.mainSetLocalOption(
            key: 'key_help_tools_collapsed',
            value: val ? 'Y' : 'N',
          );
        }));
  }

  Widget getBodyForMobile() {
    return Obx(() {
      final keyboardIsVisible =
          _showEdit || keyboardVisibilityController.isVisible;
      final isTablet = isTabletLayoutMode(context);
      final showKeyboardHideFab = isTablet && keyboardIsVisible;
      final showActionButton = !keyboardIsVisible || isTablet;
      final orientation = MediaQuery.of(context).orientation;
      final padding = MediaQuery.of(context).padding;
      final size = MediaQuery.of(context).size;

      final paints = <Widget>[
        Positioned.fill(
          child: RawPointerMouseRegion(
            cursor: Provider.of<FfiModel>(context).keyboard
                ? SystemMouseCursors.none
                : MouseCursor.defer,
            inputModel: inputModel,
            child: RawTouchGestureDetectorRegion(
              ffi: gFFI,
              shouldIgnoreTouchAt: (globalPos) {
                if (_isAnchorActive.value) return true;
                final isAnchorEnabled =
                    !gFFI.ffiModel.touchMode && gFFI.ffiModel.leftAnchorZone.value;
                if (!isAnchorEnabled) return false;
                return _getLeftAnchorZoneRect(size).contains(globalPos);
              },
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (event) {
                _pointerIsDown = true;
                _pointerDownPos = event.position;
                _pointerDownTime = DateTime.now();
                _pointerMoved = false;
                _pendingTapForText = false;
                _pendingTapTimer?.cancel();

                final isText = gFFI.cursorModel.isTextCursor.value;
                final isKeyboardVisible =
                    _showEdit || keyboardVisibilityController.isVisible;

                if (_isStartMenuPushed) {
                  // 开始菜单交互期间保持软键盘：如果按下就收键盘，画面会立刻
                  // 重新布局并把偏移还原，抬起时的坐标就落到别处，菜单项点不中。
                  if (_showEdit && isText && !_mobileFocusNode.hasFocus) {
                    _mobileFocusNode.requestFocus();
                  }
                } else if (_keyboardDismissMode.value == 'any') {
                  // 触摸/按下即收回软键盘；光标是文本光标时保持软键盘不收起
                  if (isKeyboardVisible && !isText) {
                    _closeSoftKeyboard();
                  } else if (_showEdit && isText && !_mobileFocusNode.hasFocus) {
                    _mobileFocusNode.requestFocus();
                  }
                } else {
                  if (_showEdit && isText && !_mobileFocusNode.hasFocus) {
                    _mobileFocusNode.requestFocus();
                  }
                }
              },
              onPointerMove: (event) {
                if (_pointerDownPos != null) {
                  final dist = (event.position - _pointerDownPos!).distance;
                  // 划过移动超过 8px 即视为滑动，杜绝误判为点击，并取消所有待触发文本弹出
                  if (dist > 8.0) {
                    _pointerMoved = true;
                    _pendingTapForText = false;
                    _pendingTapTimer?.cancel();
                  }
                }
              },
              onPointerUp: (event) {
                final durationMs = DateTime.now()
                    .difference(_pointerDownTime ?? DateTime.now())
                    .inMilliseconds;
                final dist = _pointerDownPos != null
                    ? (event.position - _pointerDownPos!).distance
                    : 999.0;
                // 严格点击判定：位移小于 8px 且触摸时长小于 350ms，划过时绝不误判
                final bool isTap =
                    !_pointerMoved && dist < 8.0 && durationMs < 350;
                _pointerIsDown = false;

                if (isTap) {
                  final isText = gFFI.cursorModel.isTextCursor.value;
                  final isKeyboardVisible =
                      _showEdit || keyboardVisibilityController.isVisible;

                  if (_autoPopupKeyboardOnText.value) {
                    if (isText) {
                      // 光标已经是文本光标，用户在此处点击直接弹出
                      if (!isKeyboardVisible) {
                        openKeyboard();
                      } else if (_showEdit && !_mobileFocusNode.hasFocus) {
                        _mobileFocusNode.requestFocus();
                      }
                    } else if (_keyboardPopupMode.value == 'tap') {
                      // 光标尚不是文本光标，用户点击输入框后等待远端光标切换为文本（400ms窗口）
                      _pendingTapForText = true;
                      _pendingTapTimer?.cancel();
                      _pendingTapTimer =
                          Timer(const Duration(milliseconds: 400), () {
                        _pendingTapForText = false;
                      });
                    }
                  }

                  if (_keyboardDismissMode.value == 'tap' && !_isStartMenuPushed) {
                    if (isKeyboardVisible && !isText) {
                      _closeSoftKeyboard();
                    }
                  }
                } else {
                  _pendingTapForText = false;
                  _pendingTapTimer?.cancel();
                }

                _pointerDownPos = null;
                _pointerDownTime = null;
                _pointerMoved = false;
              },
              onPointerCancel: (event) {
                _pointerIsDown = false;
                _pointerDownPos = null;
                _pointerDownTime = null;
                _pointerMoved = false;
                _pendingTapForText = false;
                _pendingTapTimer?.cancel();
              },
              child: Container(
                color: Colors.transparent,
                child: Stack(
                  children: [
                    SizedBox.expand(
                      child: ImagePaint(ffiModel: gFFI.ffiModel),
                    ),
                    if (showCursorPaint) CursorPaint(widget.id),
                    if (gFFI.ffiModel.touchMode)
                      FloatingMouse(
                        ffi: gFFI,
                      )
                    else
                      FloatingMouseWidgets(
                        ffi: gFFI,
                      ),
                  ],
                ),
              ),
            ),
          ),
          ),
        ),
        ...() {
          final anchorRect = _getLeftAnchorZoneRect(size);
          final isAnchorEnabled =
              !gFFI.ffiModel.touchMode && gFFI.ffiModel.leftAnchorZone.value;

          if (!isAnchorEnabled && _isAnchorActive.value) {
            _resetLeftAnchorState();
          }

          if (!isAnchorEnabled) return <Widget>[];

          return <Widget>[
            // 1. Full-screen Action Interceptor Layer (only active when anchor finger is held down)
            Positioned.fill(
              child: Obx(
                () => _isAnchorActive.value
                    ? Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (event) {
                          if (event.pointer == _anchorPointerId ||
                              event.kind == PointerDeviceKind.mouse) return;
                          _handleAnchorActionDown(event);
                        },
                        onPointerMove: _handleAnchorActionMove,
                        onPointerUp: _handleAnchorActionUp,
                        onPointerCancel: _handleAnchorActionCancel,
                        child: const SizedBox.expand(),
                      )
                    : const SizedBox.shrink(),
              ),
            ),

            // 2. Anchor Zone Touch Receiver (bottom-left area; pass-through for physical mouse)
            Positioned(
              left: anchorRect.left,
              top: anchorRect.top,
              width: anchorRect.width,
              height: anchorRect.height,
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (event) {
                  if (event.kind == PointerDeviceKind.mouse) return;
                  if (_anchorPointerId == null) {
                    _dismissAnchorSelectionMenu();
                    _anchorPointerId = event.pointer;
                    _activeAnchorRect = anchorRect;
                    _anchorDownPos = event.position;
                    _anchorDownTime = DateTime.now();
                    _anchorDidSelect.value = false;
                    _anchorBoxSelectMode.value = false;
                    _anchorSelectionMouseDown = false;
                    _anchorScrollX = 0;
                    _anchorScrollY = 0;
                    _anchorSwipeAction.value = '';
                    _isAnchorActive.value = true;
                    _anchorLongPressDotTimer?.cancel();
                    _quickDotHideTimer?.cancel();
                    if (gFFI.ffiModel.rightQuickDotEnabled.value) {
                      _anchorLongPressDotTimer =
                          Timer(const Duration(milliseconds: 100), () {
                        if (!mounted ||
                            _anchorPointerId == null ||
                            _anchorDidSelect.value ||
                            _actionHasMoved ||
                            _anchorSwipeAction.value.isNotEmpty ||
                            _anchorBoxSelectMode.value) {
                          return;
                        }
                        _quickDotHideTimer?.cancel();
                        _showRightQuickDot.value = true;
                        HapticFeedback.mediumImpact();
                      });
                    }
                  } else if (_actionPointerId == null &&
                      event.pointer != _anchorPointerId) {
                    _handleAnchorActionDown(event);
                  }
                },
                onPointerMove: (event) async {
                  if (event.pointer == _anchorPointerId) {
                    if ((event.position - _anchorDownPos).distance > 12.0) {
                      _anchorLongPressDotTimer?.cancel();
                      _anchorLongPressDotTimer = null;
                    }
                    if (!_anchorBoxSelectMode.value &&
                        !_anchorDidSelect.value &&
                        !_actionHasMoved) {
                      final dyDown = event.position.dy - _anchorDownPos.dy;
                      final dxAbs = (event.position.dx - _anchorDownPos.dx).abs();
                      if (dyDown >= 18.0 && dyDown > dxAbs) {
                        _anchorBoxSelectMode.value = true;
                      }
                    }
                    _updateAnchorSwipeAction(event.position);
                  } else {
                    await _handleAnchorActionMove(event);
                  }
                },
                onPointerUp: (event) async {
                  if (event.pointer == _anchorPointerId) {
                    final action = _anchorSwipeAction.value;
                    final didSelect = _anchorDidSelect.value;
                    final didRepeatBackspace = _anchorBackspaceDidRepeat;
                    final tapDist = (event.position - _anchorDownPos).distance;
                    final tapDuration = DateTime.now()
                        .difference(_anchorDownTime)
                        .inMilliseconds;
                    final isPlainTap = action.isEmpty &&
                        !didSelect &&
                        tapDist < 12.0 &&
                        tapDuration < 350;
                    _resetLeftAnchorState();
                    if (action.isNotEmpty) {
                      _lastAnchorTapUpTime = null;
                      if (!(action == 'backspace' && didRepeatBackspace)) {
                        _executeAnchorSwipeAction(action);
                      }
                    } else if (isPlainTap) {
                      final now = DateTime.now();
                      final prev = _lastAnchorTapUpTime;
                      if (prev != null &&
                          now.difference(prev).inMilliseconds <= 350) {
                        _lastAnchorTapUpTime = null;
                        if (gFFI.cursorModel.isTextCursor.value) {
                          _sendCtrlKey('VK_A');
                          final cm = gFFI.canvasModel;
                          final cur = gFFI.cursorModel;
                          final s = cm.scale > 0 ? cm.scale : 1.0;
                          final cursorScreenPos = Offset(
                            cur.x * s + cm.x,
                            cur.y * s + cm.y + cm.getAdjustY(),
                          );
                          _showAnchorSelectionMenu(cursorScreenPos);
                        }
                      } else {
                        _lastAnchorTapUpTime = now;
                      }
                    } else {
                      _lastAnchorTapUpTime = null;
                    }
                  } else {
                    await _handleAnchorActionUp(event);
                  }
                },
                onPointerCancel: (event) {
                  if (event.pointer == _anchorPointerId) {
                    _lastAnchorTapUpTime = null;
                    _resetLeftAnchorState();
                  } else {
                    _handleAnchorActionCancel(event);
                  }
                },
                child: const SizedBox.expand(),
              ),
            ),

            // 3. Visual 30% translucent grey mask (highlighted when swipe-out action armed)
            Positioned(
              left: anchorRect.left,
              top: anchorRect.top,
              width: anchorRect.width,
              height: anchorRect.height,
              child: Obx(
                () {
                  if (!_isAnchorActive.value) {
                    return const SizedBox.shrink();
                  }
                  final action = _anchorSwipeAction.value;
                  final didSelect = _anchorDidSelect.value;
                  final isZh = localeName.startsWith('zh');
                  final IconData icon;
                  final String label;
                  final bool isArmed = action.isNotEmpty;
                  switch (action) {
                    case 'copy':
                      icon = Icons.copy_rounded;
                      label = isZh ? '松开: 复制' : 'Release: Copy';
                      break;
                    case 'cut':
                      icon = Icons.content_cut_rounded;
                      label = isZh ? '松开: 剪切' : 'Release: Cut';
                      break;
                    case 'paste':
                      icon = Icons.paste_rounded;
                      label = isZh ? '松开: 粘贴' : 'Release: Paste';
                      break;
                    case 'escape':
                      icon = Icons.close_rounded;
                      label = isZh ? '松开: Esc' : 'Release: Esc';
                      break;
                    case 'backspace':
                      icon = Icons.backspace_outlined;
                      label = isZh ? '松开: 退格\n按住: 连删' : 'Release: Back\nHold: Repeat';
                      break;
                    default:
                      icon = Icons.select_all_rounded;
                      label = didSelect
                          ? (isZh
                              ? '上:复制 下:剪切\n左:退格 右:Esc'
                              : 'U:Copy D:Cut\nL:Back R:Esc')
                          : (_anchorBoxSelectMode.value
                              ? (isZh
                                  ? '框选模式\n上:粘贴 左:退格 右:Esc'
                                  : 'Select Mode\nU:Paste L:Back R:Esc')
                              : (isZh
                                  ? '拖动模式 (下滑框选)\n上:粘贴 左:退格 右:Esc'
                                  : 'Scroll (Down:Select)\nU:Paste L:Back R:Esc'));
                      break;
                  }
                  return IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        color: isArmed
                            ? const Color(0x881976D2)
                            : const Color(0x4D808080),
                        borderRadius: const BorderRadius.horizontal(
                          right: Radius.circular(12),
                        ),
                        border: Border.all(
                          color: isArmed
                              ? const Color(0xCC64B5F6)
                              : const Color(0x40FFFFFF),
                          width: isArmed ? 1.8 : 1.2,
                        ),
                      ),
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              icon,
                              color: isArmed
                                  ? Colors.white
                                  : const Color(0x99FFFFFF),
                              size: 20,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              label,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: isArmed
                                    ? Colors.white
                                    : const Color(0xCCFFFFFF),
                                fontSize: isArmed ? 11 : 10,
                                fontWeight:
                                    isArmed ? FontWeight.w600 : FontWeight.w500,
                                height: 1.15,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),

            // 4. Translucent outside-tap listener to dismiss floating selection menu
            Obx(() {
              if (_anchorSelectionMenuPos.value == null) {
                return const SizedBox.shrink();
              }
              return Positioned.fill(
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (_) => _dismissAnchorSelectionMenu(),
                  child: const SizedBox.expand(),
                ),
              );
            }),

            // 5. Floating selection action buttons (Copy / Cut / Delete)
            Obx(() {
              final pos = _anchorSelectionMenuPos.value;
              if (pos == null) return const SizedBox.shrink();
              final isZh = localeName.startsWith('zh');
              final canFetch = gFFI.ffiModel.permissions['file'] != false;
              final double estWidth = canFetch ? 308.0 : 248.0;
              final double left = pos.dx - estWidth / 2;
              final double clampedLeft = left.clamp(
                12.0,
                max(12.0, size.width - estWidth - 12.0),
              );
              final double preferredTop = pos.dy - 78.0;
              final double clampedTop = (preferredTop >= 12.0
                      ? preferredTop
                      : pos.dy + 16.0)
                  .clamp(12.0, max(12.0, size.height - 80.0));

              Widget buildActionBtn(
                IconData icon,
                String text,
                VoidCallback onTap, {
                Color color = Colors.white,
              }) {
                return InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: onTap,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 20,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: 17, color: color),
                        const SizedBox(width: 5),
                        Text(
                          text,
                          style: TextStyle(
                            color: color,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return Positioned(
                left: clampedLeft,
                top: clampedTop,
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0x8822262E),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: const Color(0x55FFFFFF),
                        width: 1,
                      ),
                      boxShadow: const [
                        BoxShadow(
                          color: Colors.black38,
                          blurRadius: 10,
                          offset: Offset(0, 4),
                        ),
                      ],
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        buildActionBtn(
                          Icons.copy_rounded,
                          isZh ? '复制' : 'Copy',
                          () {
                            _sendCtrlKey('VK_C');
                            _dismissAnchorSelectionMenu();
                          },
                        ),
                        buildActionBtn(
                          Icons.content_cut_rounded,
                          isZh ? '剪切' : 'Cut',
                          () {
                            _sendCtrlKey('VK_X');
                            _dismissAnchorSelectionMenu();
                          },
                        ),
                        buildActionBtn(
                          Icons.delete_outline_rounded,
                          isZh ? '删除' : 'Delete',
                          () {
                            if (gFFI.inputModel.keyboardPerm &&
                                !gFFI.inputModel.isViewCamera) {
                              gFFI.inputModel.inputKey('VK_DELETE');
                            }
                            _dismissAnchorSelectionMenu();
                          },
                          color: Colors.redAccent.shade100,
                        ),
                        if (canFetch)
                          buildActionBtn(
                            Icons.download_rounded,
                            isZh ? '取回' : 'Fetch',
                            () {
                              _dismissAnchorSelectionMenu();
                              _sendCtrlKey('VK_C');
                              Future.delayed(const Duration(milliseconds: 300),
                                  () {
                                if (mounted) {
                                  gFFI.fileModel.fetchSelectedClipboardFiles();
                                }
                              });
                            },
                            color: Colors.lightBlueAccent.shade100,
                          ),
                        InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: _dismissAnchorSelectionMenu,
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 20,
                            ),
                            child: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ];
        }(),
        _buildAnchorZoneAdjustOverlay(size),
        if (isRdp)
          Positioned.fill(
            child: Obx(() {
              final rdp = RdpManager.instance;
              final st = rdp.connectionState.value;
              if (st == RdpManager.stateConnected) {
                return const IgnorePointer(
                  child: SizedBox.shrink(),
                );
              }
              final isErr = st == RdpManager.stateError;
              final msg = rdp.statusMessage.value.isNotEmpty
                  ? rdp.statusMessage.value
                  : (isErr ? 'RDP 连接失败' : '[10%] 正在连接 RDP...');
              final pctMatch = RegExp(r'^\[(\d+)%\]\s*').firstMatch(msg);
              final double? progress = pctMatch != null
                  ? (int.tryParse(pctMatch.group(1)!) ?? 10).clamp(5, 98) / 100.0
                  : null;
              final cleanMsg =
                  pctMatch != null ? msg.substring(pctMatch.end) : msg;
              return Container(
                color: Colors.black87,
                alignment: Alignment.center,
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 320),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isErr)
                        const Icon(Icons.error_outline,
                            color: Colors.redAccent, size: 44)
                      else
                        const CircularProgressIndicator(),
                      const SizedBox(height: 16),
                      Text(
                        cleanMsg,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                        ),
                      ),
                      if (!isErr) ...[
                        const SizedBox(height: 12),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: progress,
                            minHeight: 5,
                            backgroundColor: Colors.white24,
                            valueColor: const AlwaysStoppedAnimation<Color>(
                                Colors.lightBlueAccent),
                          ),
                        ),
                        if (pctMatch != null) ...[
                          const SizedBox(height: 6),
                          Text(
                            '${pctMatch.group(1)}%',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ],
                      const SizedBox(height: 20),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isErr)
                            ElevatedButton(
                              onPressed: () {
                                _rdpAviRetryCount = 0;
                                _startRdpSession();
                              },
                              child: const Text('重试'),
                            ),
                          if (isErr) const SizedBox(width: 12),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              backgroundColor: Colors.white12,
                              foregroundColor: Colors.white,
                              side: const BorderSide(color: Colors.white54),
                            ),
                            onPressed: () {
                              if (Navigator.canPop(context)) {
                                Navigator.pop(context);
                              }
                            },
                            child: Text(isErr ? '返回' : '取消'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }),
          ),
        Positioned(
          top: 10,
          right: 10,
          child: QualityMonitor(gFFI.qualityMonitorModel),
        ),
        _buildKeyHelpTools(isTablet, keyboardIsVisible),
        () {
          if (!_showEdit) {
            return const SizedBox.shrink();
          }
          final cm = gFFI.cursorModel;
          final canvas = gFFI.canvasModel;
          final s = canvas.scale;
          final adjust = canvas.getAdjustY();
          final curX = (cm.x - cm.hotx) * s + canvas.x;
          final curY = (cm.y - cm.hoty) * s + canvas.y + adjust;
          final posX = curX.clamp(0.0, max(0.0, size.width - 24.0)).toDouble();
          final posY = curY.clamp(0.0, max(0.0, size.height - 24.0)).toDouble();
          return Positioned(
            left: posX,
            top: posY,
            width: 1.0,
            height: 1.0,
            child: TextFormField(
              textInputAction: TextInputAction.newline,
              autocorrect: true,
              enableSuggestions: true,
              autofocus: true,
              focusNode: _mobileFocusNode,
              maxLines: null,
              controller: _textController,
              keyboardType: TextInputType.multiline,
              showCursor: false,
              enableInteractiveSelection: false,
              cursorColor: Colors.transparent,
              style: const TextStyle(color: Colors.transparent, fontSize: 1),
              decoration: const InputDecoration.collapsed(hintText: ''),
              // Prevent Flutter's default TapRegion.onTapOutside from unfocusing
              // _mobileFocusNode on mouse clicks / drag-selecting text while the
              // cursor is an I-beam. Keyboard dismissal is handled explicitly by
              // our pointer listener when !isText.
              onTapOutside: (_) {},
              onChanged: handleSoftKeyboardInput,
            ).workaroundFreezeLinuxMint(),
          );
        }(),
      ];
      final topPadding = padding.top;
      final leftPadding = padding.left;
      final escTop = max(10.0, isAndroid ? topPadding + 4.0 : 10.0);
      final escLeft = max(10.0, leftPadding + 4.0);
      paints.add(Positioned(
        top: escTop,
        left: escLeft,
        child: Obx(() => gFFI.canvasModel.showEscKey.value
            ? _buildFloatingEscKeyContent()
            : const SizedBox.shrink()),
      ));
      if (!gFFI.ffiModel.touchMode &&
          gFFI.ffiModel.leftAnchorZone.value &&
          gFFI.ffiModel.rightQuickDotEnabled.value &&
          _showRightQuickDot.value) {
        paints.add(_buildRightQuickDot(size));
      }
      final isSingleApp =
          gFFI.canvasModel.isSingleAppMode || widget.isMobileMode;
      // 单程序模式下目标程序最小化或退出后主机采不到画面，或用户主动打开全屏程序列表时，
      // 显示仿 OpenUU 风格的暗色全屏应用/窗口选择页。
      paints.add(Positioned.fill(
        child: Obx(() {
          final cm = gFFI.canvasModel;
          final showMinimizedOrClosed = isSingleApp &&
              !cm.startMenuOpen &&
              (cm.selectedAppMinimized.value || cm.selectedAppClosed.value);
          if (!RemotePage.showFullScreenAppPicker.value && !showMinimizedOrClosed) {
            return const SizedBox.shrink();
          }
          return _buildAppIconGridOverlay();
        }),
      ));
      paints.add(Positioned.fill(
        child: IgnorePointer(
          child: Obx(() {
            final cm = gFFI.canvasModel;
            if (!cm.switchingApp.value ||
                RemotePage.showFullScreenAppPicker.value) {
              return const SizedBox.shrink();
            }
            final appName = cm.switchingAppName.value;
            final label = appName.isNotEmpty
                ? '正在切换至 $appName...'
                : '正在切换程序...';
            return Center(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xCC12141A),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0x33FFFFFF)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        valueColor:
                            AlwaysStoppedAnimation<Color>(Color(0xFF00E5FF)),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        label,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }),
        ),
      ));
      if (!_frostMaskInitialized && gFFI.ffiModel.pi.displays.isNotEmpty) {
        _frostMaskInitialized = true;
        // Only show the mask once per connection: never re-activate after the
        // user unlocked it, and skip single app mode where keyboard/fullscreen
        // transitions rebuild this page and used to bring the mask back.
        if (!isSingleApp &&
            !_frostMaskUserDismissed &&
            gFFI.ffiModel.pi.platformAdditions['default_frost_mask'] == true) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                !_frostMaskUserDismissed &&
                !_frostMaskActive.value) {
              _frostMaskActive.value = true;
            }
          });
        }
      }
      final bool showBottomDock =
          (isSingleApp || gFFI.ffiModel.showBottomAppDock.value) &&
              (!keyboardIsVisible || _isStartMenuPushed);
      if (showBottomDock) {
        if (!isSingleApp && gFFI.canvasModel.appWindowList.value.isEmpty) {
          bind.sessionPeerOption(
            sessionId: gFFI.sessionId,
            name: 'get_window_list',
            value: '',
          );
        }
        paints.add(Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: gFFI.canvasModel.singleAppDockHeight,
          child: _buildSingleAppDockBar(context),
        ));
      }
      // Keep the dock clickable while the mask is on, so the three-dot menu
      // can still exit single app mode. The mask covers only the canvas area.
      final maskBottom = showBottomDock ? gFFI.canvasModel.singleAppDockHeight : 0.0;
      paints.add(Obx(() => _frostMaskActive.value &&
              !_softKeyboardVisible.value &&
              !_showEdit
          ? Positioned(
              left: 0,
              right: 0,
              top: 0,
              bottom: maskBottom,
              child: AbsorbPointer(
                absorbing: true,
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(
                    color: Colors.white.withOpacity(0.28),
                  ),
                ),
              ),
            )
          : const SizedBox.shrink()));
      // 单程序模式或显示底部栏时默认隐藏悬浮控制栏/按钮（会和底部程序栏抢
      // 位置），控制栏里的按钮统一收进底部程序栏的三点菜单。
      // 勾选「悬浮控制栏常驻」后强制保留，点击悬浮按钮可展开/收回控制栏。
      final bool hideFloatingBar =
          (isSingleApp || showBottomDock) && !_forceShowFloatingBar.value;
      if (_showBar.value &&
          !hideFloatingBar &&
          gFFI.ffiModel.pi.displays.isNotEmpty) {
        final fabPos = _getFabPosition(orientation, size, padding);
        paints
            .add(_buildFloatingControlBar(orientation, size, padding, fabPos));
      }
      if (!_showBar.value && showActionButton && !hideFloatingBar) {
        final fabPos = _getFabPosition(orientation, size, padding);
        paints.add(Positioned(
          left: fabPos.dx,
          top: fabPos.dy,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (event) {
              _fabDragFingerStart = event.position;
              _fabDragInitPos = fabPos;
              _isFabDragging = false;
            },
            onPointerMove: (event) {
              final delta = event.position - _fabDragFingerStart;
              if (!_isFabDragging && delta.distance > 4.0) {
                _isFabDragging = true;
              }
              if (_isFabDragging) {
                setState(() {
                  _updateFabPosition(
                    orientation,
                    _fabDragInitPos + delta,
                    size,
                  );
                });
              }
            },
            onPointerUp: (event) {
              if (_isFabDragging) {
                _saveFabPosition(orientation);
                _isFabDragging = false;
              } else {
                // Instant tap response with zero arena timeout!
                if (showKeyboardHideFab) {
                  _closeSoftKeyboard();
                } else if (_showGestureHelp) {
                  _showGestureHelp = false;
                } else if (isSingleApp && !_forceShowFloatingBar.value) {
                  // 单程序模式默认没有浮动控制栏，这个按钮直接弹出底栏三点菜单
                  _dockMenuKey.currentState?.showButtonMenu();
                } else {
                  _showBar.value = true;
                }
                if (mounted) setState(() {});
              }
            },
            onPointerCancel: (event) {
              if (_isFabDragging) {
                _saveFabPosition(orientation);
                _isFabDragging = false;
              }
            },
            child: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: const Color(0x990071FF), // 半透明蓝色展开按钮
                shape: BoxShape.circle,
                border: Border.all(
                  color: const Color(0x70FFFFFF),
                  width: 1.2,
                ),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x40000000),
                    blurRadius: 6,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: (showKeyboardHideFab || _showGestureHelp)
                  ? const Icon(Icons.expand_more, color: Colors.white, size: 24)
                  : (_showBar.value
                      ? const Icon(Icons.close, color: Colors.white, size: 24)
                      : _buildCollapsedFabIcon()),
            ),
          ),
        ));
      }
      return Container(
        color: MyTheme.canvasColor,
        child: Stack(children: paints),
      );
    });
  }

  Widget _buildAppIconGridOverlay() {
    final isZh = localeName.startsWith('zh');
    return Material(
      color: const Color(0xFF0E1117),
      child: SafeArea(
        child: Column(
          children: [
            // Top bar: back, search input, refresh
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
              child: Row(
                children: [
                  if (RemotePage.showFullScreenAppPicker.value)
                    IconButton(
                      icon: const Icon(Icons.arrow_back,
                          color: Colors.white70, size: 22),
                      tooltip: isZh ? '返回' : 'Back',
                      onPressed: () {
                        RemotePage.showFullScreenAppPicker.value = false;
                      },
                    ),
                  Expanded(
                    child: Container(
                      height: 40,
                      decoration: BoxDecoration(
                        color: const Color(0xFF181C24),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                            color: const Color(0xFF282E3A), width: 1),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        children: [
                          const Icon(Icons.search,
                              color: Colors.white38, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13),
                              decoration: InputDecoration(
                                hintText: isZh
                                    ? '搜索应用或窗口...'
                                    : 'Search apps or windows...',
                                hintStyle: const TextStyle(
                                    color: Colors.white38, fontSize: 13),
                                border: InputBorder.none,
                                isDense: true,
                                contentPadding: EdgeInsets.zero,
                              ),
                              onChanged: (v) =>
                                  RemotePage.appPickerSearch.value = v.trim(),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    height: 40,
                    width: 40,
                    decoration: BoxDecoration(
                      color: const Color(0xFF181C24),
                      borderRadius: BorderRadius.circular(10),
                      border:
                          Border.all(color: const Color(0xFF282E3A), width: 1),
                    ),
                    child: IconButton(
                      icon: const Icon(Icons.refresh,
                          color: Colors.white70, size: 20),
                      tooltip: isZh ? '刷新' : 'Refresh',
                      onPressed: () {
                        bind.sessionPeerOption(
                          sessionId: gFFI.sessionId,
                          name: 'get_window_list',
                          value: '',
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Obx(() {
                final rawList = gFFI.canvasModel.appWindowList.value;
                final query = RemotePage.appPickerSearch.value.toLowerCase();
                final filtered = rawList.where((item) {
                  if (query.isEmpty) return true;
                  final t = (item['title']?.toString() ?? '').toLowerCase();
                  final n = (item['name']?.toString() ?? '').toLowerCase();
                  return t.contains(query) || n.contains(query);
                }).toList();

                // Group windows by executable/app name preserving order
                final Map<String, List<Map<String, dynamic>>> grouped = {};
                for (final item in filtered) {
                  final rawName = item['name']?.toString() ?? 'App';
                  grouped.putIfAbsent(rawName, () => []).add(item);
                }
                final appEntries = grouped.entries.toList();

                return LayoutBuilder(
                  builder: (context, constraints) {
                    final isWide = constraints.maxWidth >= 600;
                    const double hPad = 14;
                    const double spacing = 12;
                    final cardWidth = isWide
                        ? (constraints.maxWidth - hPad * 2 - spacing) / 2
                        : (constraints.maxWidth - hPad * 2);

                    return SingleChildScrollView(
                      padding: EdgeInsets.fromLTRB(
                        hPad,
                        4,
                        hPad,
                        20 + gFFI.canvasModel.singleAppDockHeight,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Banner status if minimized/closed
                          if (!RemotePage.showFullScreenAppPicker.value)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Text(
                                isZh
                                    ? '当前程序已关闭或最小化，点击下方窗口切换'
                                    : 'App closed or minimized, tap a window to switch',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                    color: Colors.white54, fontSize: 12),
                              ),
                            ),
                          // Full-width "Whole Desktop" banner card
                          InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () async {
                              RemotePage.showFullScreenAppPicker.value = false;
                              await bind.sessionPeerOption(
                                  sessionId: gFFI.sessionId,
                                  name: 'select_window',
                                  value: '0');
                              gFFI.ffiModel.pi
                                  .platformAdditions['selected_window'] = 0;
                              gFFI.canvasModel.isSingleAppMode = false;
                              gFFI.canvasModel.selectedAppMinimized.value =
                                  false;
                              gFFI.canvasModel.selectedAppClosed.value = false;
                              await bind.sessionPeerOption(
                                  sessionId: gFFI.sessionId,
                                  name: 'is_single_app_mode',
                                  value: 'N');
                              await gFFI.canvasModel.updateViewStyle();
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 12),
                              decoration: BoxDecoration(
                                color: const Color(0xFF181C24),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                    color: const Color(0xFF282E3A), width: 1),
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.desktop_windows_outlined,
                                      color: Colors.white70, size: 22),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          isZh ? '整台桌面' : 'Whole Desktop',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          isZh
                                              ? '镜像完整远端主显示器画面'
                                              : 'Mirror full remote primary display',
                                          style: const TextStyle(
                                              color: Colors.white54,
                                              fontSize: 11),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8, left: 2),
                            child: Text(
                              isZh
                                  ? '运行中 (${filtered.length})'
                                  : 'Running (${filtered.length})',
                              style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (appEntries.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 36),
                              child: Center(
                                child: TextButton.icon(
                                  icon: const Icon(Icons.refresh,
                                      size: 18, color: Colors.white60),
                                  label: Text(
                                    isZh
                                        ? '暂无匹配的运行窗口，点击刷新'
                                        : 'No matching windows, tap to refresh',
                                    style: const TextStyle(
                                        color: Colors.white60, fontSize: 13),
                                  ),
                                  onPressed: () {
                                    bind.sessionPeerOption(
                                      sessionId: gFFI.sessionId,
                                      name: 'get_window_list',
                                      value: '',
                                    );
                                  },
                                ),
                              ),
                            )
                          else
                            Wrap(
                              spacing: spacing,
                              runSpacing: spacing,
                              children: appEntries.map((entry) {
                                final rawName = entry.key;
                                final windows = entry.value;
                                final first = windows.first;
                                final displayName = rawName.replaceAll(
                                    RegExp(r'\.exe$', caseSensitive: false),
                                    '');
                                final firstTitle =
                                    first['title']?.toString() ?? '';
                                final iconData =
                                    _resolveAppIcon(rawName, firstTitle);
                                final iconBase64 =
                                    first['icon']?.toString() ?? '';
                                Widget iconWidget = Icon(iconData,
                                    color: _resolveAppColor(rawName), size: 32);
                                if (iconBase64.isNotEmpty) {
                                  try {
                                    final provider =
                                        _appIconMemoryCache.putIfAbsent(
                                      iconBase64,
                                      () =>
                                          MemoryImage(base64Decode(iconBase64)),
                                    );
                                    iconWidget = ClipRRect(
                                      borderRadius: BorderRadius.circular(8),
                                      child: Image(
                                        image: provider,
                                        width: 32,
                                        height: 32,
                                        fit: BoxFit.contain,
                                        filterQuality: FilterQuality.high,
                                        errorBuilder: (c, e, s) => Icon(
                                            iconData,
                                            color: _resolveAppColor(rawName),
                                            size: 32),
                                      ),
                                    );
                                  } catch (_) {}
                                }
                                return Container(
                                  width: cardWidth,
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF181C24),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                        color: const Color(0xFF282E3A),
                                        width: 1),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          iconWidget,
                                          const SizedBox(width: 10),
                                          Expanded(
                                            child: Row(
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    displayName,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 14,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 6),
                                                Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                      horizontal: 6,
                                                      vertical: 1),
                                                  decoration: BoxDecoration(
                                                    color:
                                                        const Color(0xFF262C38),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            8),
                                                  ),
                                                  child: Text(
                                                    '${windows.length}',
                                                    style: const TextStyle(
                                                      color: Colors.white70,
                                                      fontSize: 11,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          IconButton(
                                            visualDensity:
                                                VisualDensity.compact,
                                            padding: EdgeInsets.zero,
                                            constraints: const BoxConstraints(
                                                minWidth: 28, minHeight: 28),
                                            icon: const Icon(Icons.more_vert,
                                                color: Colors.white54,
                                                size: 18),
                                            onPressed: () {
                                              _showSingleAppAdjustSheet(
                                                  context);
                                            },
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 8),
                                      ...windows.map((w) {
                                        final wTitle =
                                            w['title']?.toString() ?? '';
                                        final wHwnd = int.tryParse(
                                                w['hwnd']?.toString() ?? '0') ??
                                            0;
                                        final vMin = w['is_minimized'];
                                        final minimized = vMin == true ||
                                            vMin == 1 ||
                                            vMin == 'true';
                                        return Padding(
                                          padding:
                                              const EdgeInsets.only(top: 6),
                                          child: InkWell(
                                            borderRadius:
                                                BorderRadius.circular(8),
                                            onTap: () async {
                                              if (wHwnd == 0) return;
                                              RemotePage.showFullScreenAppPicker.value =
                                                  false;
                                              _isStartMenuPushed = false;
                                              if (_showEdit ||
                                                  keyboardVisibilityController
                                                      .isVisible) {
                                                _closeSoftKeyboard();
                                              }
                                              gFFI.canvasModel
                                                  .selectedAppMinimized
                                                  .value = false;
                                              gFFI.canvasModel.selectedAppClosed
                                                  .value = false;
                                              await gFFI.canvasModel
                                                  .switchToApp(wHwnd, rawName);
                                            },
                                            child: Container(
                                              width: double.infinity,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 9),
                                              decoration: BoxDecoration(
                                                color: const Color(0xFF222732),
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                              ),
                                              child: Row(
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      wTitle.isNotEmpty
                                                          ? wTitle
                                                          : displayName,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        color: Colors.white70,
                                                        fontSize: 12,
                                                      ),
                                                    ),
                                                  ),
                                                  if (minimized) ...[
                                                    const SizedBox(width: 6),
                                                    Container(
                                                      padding: const EdgeInsets
                                                          .symmetric(
                                                          horizontal: 5,
                                                          vertical: 1),
                                                      decoration: BoxDecoration(
                                                        color: const Color(
                                                            0x33FFB74D),
                                                        borderRadius:
                                                            BorderRadius
                                                                .circular(4),
                                                      ),
                                                      child: Text(
                                                        isZh ? '最小化' : 'Min',
                                                        style: const TextStyle(
                                                          color:
                                                              Color(0xFFFFB74D),
                                                          fontSize: 10,
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ],
                                              ),
                                            ),
                                          ),
                                        );
                                      }),
                                    ],
                                  ),
                                );
                              }).toList(),
                            ),
                        ],
                      ),
                    );
                  },
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSingleAppDockBar(BuildContext context) {
    return Obx(() {
      final rawList = gFFI.canvasModel.appWindowList.value;
      // Fixed deterministic order: sort by process name (then hwnd) and collapse
      // multiple windows of the same program under one dock icon.
      final sorted = List<Map<String, dynamic>>.from(rawList)
        ..sort((a, b) {
          final na = (a['name']?.toString() ?? '').toLowerCase();
          final nb = (b['name']?.toString() ?? '').toLowerCase();
          final cmp = na.compareTo(nb);
          if (cmp != 0) return cmp;
          final ha = int.tryParse(a['hwnd']?.toString() ?? '0') ?? 0;
          final hb = int.tryParse(b['hwnd']?.toString() ?? '0') ?? 0;
          return ha.compareTo(hb);
        });
      final Map<String, List<Map<String, dynamic>>> grouped = {};
      final List<String> groupKeys = [];
      for (final item in sorted) {
        final rawName = (item['name']?.toString() ?? '').trim().toLowerCase();
        final key = rawName.isNotEmpty
            ? rawName
            : (item['hwnd']?.toString() ?? '');
        if (!grouped.containsKey(key)) {
          grouped[key] = [];
          groupKeys.add(key);
        }
        grouped[key]!.add(item);
      }
      final savedOrder = gFFI.ffiModel.dockAppOrder.toList();
      if (savedOrder.isNotEmpty) {
        final orderIndex = <String, int>{
          for (int i = 0; i < savedOrder.length; i++) savedOrder[i]: i,
        };
        final defaultIndex = <String, int>{
          for (int i = 0; i < groupKeys.length; i++) groupKeys[i]: i,
        };
        groupKeys.sort((a, b) {
          final ia = orderIndex[a];
          final ib = orderIndex[b];
          if (ia != null && ib != null) return ia.compareTo(ib);
          if (ia != null) return -1;
          if (ib != null) return 1;
          return defaultIndex[a]!.compareTo(defaultIndex[b]!);
        });
      }
      final currentHwnd = gFFI.canvasModel.currentSelectedHwnd;
      final isSingleAppViewMode =
          gFFI.canvasModel.isSingleAppMode || widget.isMobileMode;
      final inSingleAppView =
          isSingleAppViewMode && !gFFI.canvasModel.isSingleAppTempFullScreen;

      return Container(
        height: gFFI.canvasModel.singleAppDockHeight,
        // 底部留出空白，把图标行整体上移，避开 Android 手势导航的误触区
        padding: EdgeInsets.only(
          bottom: gFFI.canvasModel.singleAppDockHeight -
              gFFI.canvasModel.singleAppDockContentHeight,
        ),
        decoration: BoxDecoration(
          color: const Color(0xEE161D28),
          border: const Border(
            top: BorderSide(color: Color(0x33FFFFFF), width: 0.8),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.4),
              blurRadius: 10,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        child: Row(
          children: [
            // Left Windows Start Button (with soft keyboard trigger)
            IconButton(
              padding: const EdgeInsets.all(6),
              icon: const Icon(
                Icons.grid_view_rounded,
                color: Colors.cyanAccent,
                size: 20,
              ),
              tooltip: localeName.startsWith('zh')
                  ? 'Windows 开始菜单 (呼出软键盘)'
                  : 'Start Menu (Open Keyboard)',
              onPressed: () {
                if (!gFFI.canvasModel.isSingleAppMode) {
                  bind.sessionPeerOption(
                    sessionId: gFFI.sessionId,
                    name: 'open_start_menu',
                    value: '',
                  );
                  return;
                }
                if (_isStartMenuPushed) {
                  // 再点一次等于取消：收起软键盘并回到开始菜单之前的程序，
                  // 远端那个开始菜单会随窗口切换一起关掉。
                  _isStartMenuPushed = false;
                  gFFI.canvasModel.startMenuOpen = false;
                  _closeSoftKeyboard();
                  gFFI.canvasModel.returnToSelectedApp();
                  return;
                }
                // The host clicks the Start button at the bottom-left of the
                // current (virtual) display, so the menu opens there instead of
                // on the primary monitor.
                bind.sessionPeerOption(
                  sessionId: gFFI.sessionId,
                  name: 'open_start_menu',
                  value: '',
                );
                _isStartMenuPushed = true;
                // 开始菜单当"整屏"看待：清掉窗口裁剪让菜单完整显示，
                // 期间也不再发 resize（模型里的 startMenuOpen 会拦住）。
                gFFI.canvasModel.startMenuOpen = true;
                gFFI.canvasModel.isSingleAppTempFullScreen = false;
                gFFI.canvasModel.appCropLeft = 0;
                gFFI.canvasModel.appCropTop = 0;
                gFFI.canvasModel.appCropRight = 0;
                gFFI.canvasModel.appCropBottom = 0;
                gFFI.canvasModel.updateViewStyle(force: true);
                openKeyboard();
                _pushCanvasAboveKeyboardWhenVisible();
              },
            ),
            // Horizontal scrollable app list (grouped by program, fixed order)
            Expanded(
              child: groupKeys.isEmpty
                  ? Center(
                      child: TextButton.icon(
                        icon: const Icon(Icons.refresh,
                            size: 15, color: Colors.white70),
                        label: Text(
                          localeName.startsWith('zh')
                              ? '点击刷新程序列表'
                              : 'Refresh App List',
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white70),
                        ),
                        onPressed: () {
                          bind.sessionPeerOption(
                            sessionId: gFFI.sessionId,
                            name: 'get_window_list',
                            value: '',
                          );
                        },
                      ),
                    )
                  : ReorderableListView.builder(
                      scrollDirection: Axis.horizontal,
                      buildDefaultDragHandles: false,
                      onReorderStart: (_) =>
                          HapticFeedback.mediumImpact(),
                      proxyDecorator: (child, index, animation) {
                        return Material(
                          color: Colors.transparent,
                          elevation: 6,
                          borderRadius: BorderRadius.circular(8),
                          child: child,
                        );
                      },
                      onReorder: (oldIndex, newIndex) {
                        if (newIndex > oldIndex) newIndex -= 1;
                        if (oldIndex == newIndex ||
                            oldIndex < 0 ||
                            oldIndex >= groupKeys.length ||
                            newIndex < 0 ||
                            newIndex >= groupKeys.length) {
                          return;
                        }
                        final updated = List<String>.from(groupKeys);
                        final moved = updated.removeAt(oldIndex);
                        updated.insert(newIndex, moved);
                        for (final k in savedOrder) {
                          if (!updated.contains(k)) {
                            updated.add(k);
                          }
                        }
                        gFFI.ffiModel.saveDockAppOrder(updated);
                      },
                      itemCount: groupKeys.length,
                      itemBuilder: (ctx, idx) {
                        final groupKey = groupKeys[idx];
                        final groupItems = grouped[groupKey]!;
                        final item = groupItems.firstWhere(
                          (e) =>
                              (int.tryParse(e['hwnd']?.toString() ?? '0') ?? 0) ==
                              currentHwnd,
                          orElse: () => groupItems.first,
                        );
                        final title = item['title']?.toString() ?? '';
                        final name = item['name']?.toString() ?? '';
                        final hwnd =
                            int.tryParse(item['hwnd']?.toString() ?? '0') ?? 0;
                        final isSelected =
                            !gFFI.canvasModel.isSingleAppTempFullScreen &&
                                groupItems.any((e) =>
                                    (int.tryParse(
                                            e['hwnd']?.toString() ?? '0') ??
                                        0) ==
                                    currentHwnd);

                        final displayName = name.replaceAll(
                            RegExp(r'\.exe$', caseSensitive: false), '');
                        final iconData = _resolveAppIcon(name, title);
                        final iconColor = _resolveAppColor(name);

                        final iconBase64 = item['icon']?.toString() ?? '';
                        Widget appIconWidget;
                        if (iconBase64.isNotEmpty) {
                          try {
                            final imageProvider = _appIconMemoryCache.putIfAbsent(
                              iconBase64,
                              () => MemoryImage(base64Decode(iconBase64)),
                            );
                            appIconWidget = ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: Image(
                                image: imageProvider,
                                width: 26,
                                height: 26,
                                fit: BoxFit.contain,
                                filterQuality: FilterQuality.high,
                                errorBuilder: (ctx, err, stack) => Icon(iconData,
                                    color: isSelected
                                        ? Colors.cyanAccent
                                        : iconColor,
                                    size: 20),
                              ),
                            );
                          } catch (_) {
                            appIconWidget = Icon(iconData,
                                color:
                                    isSelected ? Colors.cyanAccent : iconColor,
                                size: 20);
                          }
                        } else {
                          appIconWidget = Icon(iconData,
                              color: isSelected ? Colors.cyanAccent : iconColor,
                              size: 20);
                        }

                        Future<void> activateWindow(
                            int targetHwnd, String targetName) async {
                          if (!gFFI.canvasModel.isSingleAppMode) {
                            gFFI.canvasModel.currentSelectedHwnd = targetHwnd;
                            gFFI.canvasModel.currentSelectedAppName =
                                targetName;
                            await bind.sessionPeerOption(
                              sessionId: gFFI.sessionId,
                              name: 'focus_window',
                              value: targetHwnd.toString(),
                            );
                            if (mounted) setState(() {});
                            return;
                          }
                          final wasTempFullScreen =
                              gFFI.canvasModel.isSingleAppTempFullScreen;
                          if (!wasTempFullScreen &&
                              gFFI.canvasModel.currentSelectedHwnd ==
                                  targetHwnd) {
                            return;
                          }
                          _isStartMenuPushed = false;
                          if (_showEdit ||
                              keyboardVisibilityController.isVisible) {
                            _closeSoftKeyboard();
                          }
                          if (wasTempFullScreen) {
                            gFFI.canvasModel.isSingleAppTempFullScreen = false;
                            gFFI.ffiModel.touchMode = true;
                            bind.mainSetLocalOption(
                              key: kOptionTouchMode,
                              value: 'Y',
                            );
                          }
                          await gFFI.canvasModel
                              .switchToApp(targetHwnd, targetName);
                          final dims = gFFI.canvasModel
                              .calculateRemoteWindowTargetSize();
                          final targetW = dims['targetW'] ?? 700;
                          final targetH = dims['targetH'] ?? 1300;
                          BotToast.showText(
                            text: localeName.startsWith('zh')
                                ? '已切至: $displayName (${targetW}x$targetH)'
                                : 'Switched to $displayName (${targetW}x$targetH)',
                          );
                          if (mounted) setState(() {});
                        }

                        return ReorderableDelayedDragStartListener(
                          key: ValueKey(groupKey),
                          index: idx,
                          child: Builder(
                            builder: (itemCtx) => GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () async {
                                if (groupItems.length == 1) {
                                  await activateWindow(hwnd, name);
                                  return;
                                }
                                final box = itemCtx.findRenderObject()
                                    as RenderBox?;
                                final overlayBox = Overlay.of(itemCtx)
                                    .context
                                    .findRenderObject() as RenderBox?;
                                if (box == null || overlayBox == null) {
                                  await activateWindow(hwnd, name);
                                  return;
                                }
                                final topLeft = box.localToGlobal(Offset.zero,
                                    ancestor: overlayBox);
                                final bottomRight = box.localToGlobal(
                                    box.size.bottomRight(Offset.zero),
                                    ancestor: overlayBox);
                                final estHeight =
                                    (groupItems.length * 42.0 + 12.0)
                                        .clamp(54.0, 280.0);
                                final chosen = await showMenu<int>(
                                  context: itemCtx,
                                  color: const Color(0xF01C2432),
                                  position: RelativeRect.fromLTRB(
                                    topLeft.dx,
                                    (topLeft.dy - estHeight)
                                        .clamp(8.0, overlayBox.size.height),
                                    overlayBox.size.width - bottomRight.dx,
                                    overlayBox.size.height - topLeft.dy + 4.0,
                                  ),
                                  items: groupItems.map((win) {
                                    final wHwnd = int.tryParse(
                                            win['hwnd']?.toString() ?? '0') ??
                                        0;
                                    final wTitle =
                                        win['title']?.toString() ?? '';
                                    final wName =
                                        win['name']?.toString() ?? name;
                                    final isWinSel = wHwnd == currentHwnd;
                                    return PopupMenuItem<int>(
                                      value: wHwnd,
                                      height: 40,
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(
                                            maxWidth: 260),
                                        child: Row(
                                          children: [
                                            Icon(
                                              isWinSel
                                                  ? Icons.check_circle
                                                  : Icons.window_outlined,
                                              size: 16,
                                              color: isWinSel
                                                  ? Colors.cyanAccent
                                                  : Colors.white70,
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Text(
                                                wTitle.isNotEmpty
                                                    ? wTitle
                                                    : wName,
                                                maxLines: 1,
                                                overflow:
                                                    TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  color: isWinSel
                                                      ? Colors.cyanAccent
                                                      : Colors.white,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                );
                                if (chosen != null && chosen != 0) {
                                  final picked = groupItems.firstWhere(
                                    (e) =>
                                        (int.tryParse(
                                                e['hwnd']?.toString() ?? '0') ??
                                            0) ==
                                        chosen,
                                    orElse: () => item,
                                  );
                                  await activateWindow(
                                      chosen,
                                      picked['name']?.toString() ?? name);
                                }
                              },
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                width: 36,
                                height: 36,
                                margin: const EdgeInsets.symmetric(
                                    horizontal: 3, vertical: 2),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? const Color(0x3D00E5FF)
                                      : const Color(0x1FFFFFFF),
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(
                                    color: isSelected
                                        ? Colors.cyanAccent
                                        : const Color(0x33FFFFFF),
                                    width: isSelected ? 1.4 : 0.6,
                                  ),
                                  boxShadow: isSelected
                                      ? [
                                          BoxShadow(
                                            color: Colors.cyanAccent
                                                .withOpacity(0.35),
                                            blurRadius: 5,
                                            offset: const Offset(0, 1),
                                          )
                                        ]
                                      : [
                                          const BoxShadow(
                                            color: Colors.black26,
                                            blurRadius: 2,
                                            offset: Offset(0, 1),
                                          )
                                        ],
                                ),
                                child: Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    appIconWidget,
                                    if (groupItems.length > 1)
                                      Positioned(
                                        top: 1,
                                        right: 1,
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 3, vertical: 0.5),
                                          decoration: BoxDecoration(
                                            color: Colors.black87,
                                            borderRadius:
                                                BorderRadius.circular(6),
                                            border: Border.all(
                                                color: Colors.cyanAccent,
                                                width: 0.6),
                                          ),
                                          child: Text(
                                            '${groupItems.length}',
                                            style: const TextStyle(
                                              fontSize: 8,
                                              color: Colors.cyanAccent,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ),
                                    if (isSelected)
                                      Positioned(
                                        bottom: 1,
                                        child: Container(
                                          width: 4,
                                          height: 4,
                                          decoration: const BoxDecoration(
                                            color: Colors.cyanAccent,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
            // Right compact action menu
            PopupMenuButton<String>(
              key: _dockMenuKey,
              icon:
                  const Icon(Icons.more_vert, color: Colors.white70, size: 20),
              tooltip: localeName.startsWith('zh') ? '更多选项' : 'More Options',
              color: const Color(0xEE1E2633),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0x33FFFFFF), width: 0.8),
              ),
              onSelected: (val) async {
                if (val == 'temp_full_screen') {
                  if (gFFI.canvasModel.isSingleAppTempFullScreen) {
                    await gFFI.canvasModel.returnToSelectedApp();
                    BotToast.showText(
                      text: localeName.startsWith('zh')
                          ? '已切回单程序视图 (触屏模式)'
                          : 'Returned to Single App View (Touch mode)',
                    );
                  } else {
                    await gFFI.canvasModel.setSingleAppTempFullScreen(true);
                    BotToast.showText(
                      text: localeName.startsWith('zh')
                          ? '已进入全屏桌面视图 (鼠标模式，双指自由缩放)'
                          : 'Entered Full Desktop View (Mouse mode, pinch zoom enabled)',
                    );
                  }
                  if (mounted) setState(() {});
                } else if (val == 'enter_single_app') {
                  RemotePage.appPickerSearch.value = '';
                  RemotePage.showFullScreenAppPicker.value = true;
                  bind.sessionPeerOption(
                    sessionId: gFFI.sessionId,
                    name: 'get_window_list',
                    value: '',
                  );
                } else if (val == 'toggle_bottom_dock') {
                  gFFI.ffiModel.toggleBottomAppDock();
                  BotToast.showText(
                    text: localeName.startsWith('zh')
                        ? '已关闭程序列表栏'
                        : 'Bottom app dock closed',
                  );
                } else if (val == 'refresh') {
                  bind.sessionPeerOption(
                    sessionId: gFFI.sessionId,
                    name: 'get_window_list',
                    value: '',
                  );
                } else if (val == 'tune') {
                  _showSingleAppAdjustSheet(context);
                } else if (val == 'force_floating_bar') {
                  _forceShowFloatingBar.value = !_forceShowFloatingBar.value;
                  bind.mainSetLocalOption(
                    key: 'force_show_floating_bar',
                    value: _forceShowFloatingBar.value ? 'Y' : 'N',
                  );
                  if (!_forceShowFloatingBar.value) _showBar.value = false;
                  if (mounted) setState(() {});
                } else if (val == 'display') {
                  setState(() => _showEdit = false);
                  showOptions(context, widget.id, gFFI.dialogManager);
                } else if (val == 'keyboard') {
                  if (_showEdit || keyboardVisibilityController.isVisible) {
                    _closeSoftKeyboard();
                  } else {
                    openKeyboard();
                  }
                } else if (val == 'shortcut_keys') {
                  _keyHelpCollapsed.value = !_keyHelpCollapsed.value;
                  bind.mainSetLocalOption(
                    key: 'key_help_tools_collapsed',
                    value: _keyHelpCollapsed.value ? 'Y' : 'N',
                  );
                  if (mounted) setState(() {});
                } else if (val == 'input_method') {
                  gFFI.invokeMethod("show_input_method_picker", null);
                } else if (val == 'mic') {
                  await _toggleRemoteMic();
                } else if (val == 'mouse_touch') {
                  gFFI.ffiModel.toggleTouchMode();
                  bind.mainSetLocalOption(
                    key: kOptionTouchMode,
                    value: gFFI.ffiModel.touchMode ? 'Y' : 'N',
                  );
                  if (mounted) setState(() {});
                } else if (val == 'close') {
                  clientClose(sessionId, gFFI);
                } else if (val == 'exit') {
                  await bind.sessionPeerOption(
                    sessionId: gFFI.sessionId,
                    name: 'select_window',
                    value: '0',
                  );
                  gFFI.ffiModel.pi.platformAdditions['selected_window'] = 0;
                  gFFI.canvasModel.isSingleAppMode = false;
                  gFFI.canvasModel.startMenuOpen = false;
                  gFFI.canvasModel.isSingleAppTempFullScreen = false;
                  await bind.sessionPeerOption(
                    sessionId: gFFI.sessionId,
                    name: 'is_single_app_mode',
                    value: 'N',
                  );
                  await gFFI.canvasModel.updateViewStyle(force: true);
                  BotToast.showText(
                    text: localeName.startsWith('zh')
                        ? '已退出单程序模式'
                        : 'Exited single app mode',
                  );
                }
              },
              itemBuilder: (ctx) => [
                PopupMenuItem(
                  value: 'temp_full_screen',
                  child: Row(
                    children: [
                      Icon(
                        gFFI.canvasModel.isSingleAppTempFullScreen
                            ? Icons.fullscreen_exit
                            : Icons.fullscreen,
                        color: Colors.greenAccent,
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        localeName.startsWith('zh')
                            ? (gFFI.canvasModel.isSingleAppTempFullScreen
                                ? '单程序视图'
                                : '全屏视图')
                            : (gFFI.canvasModel.isSingleAppTempFullScreen
                                ? 'Single App View'
                                : 'Full Screen View'),
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                      ),
                    ],
                  ),
                ),
                const PopupMenuDivider(height: 1),
                if (!isSingleAppViewMode)
                  PopupMenuItem(
                    value: 'enter_single_app',
                    child: _dockMenuRow(
                      Icons.apps,
                      localeName.startsWith('zh') ? '进入单程序' : 'Enter Single App',
                      color: Colors.greenAccent,
                    ),
                  ),
                PopupMenuItem(
                  value: 'refresh',
                  child: Row(
                    children: [
                      const Icon(Icons.refresh,
                          color: Colors.cyanAccent, size: 20),
                      const SizedBox(width: 10),
                      Text(
                        localeName.startsWith('zh') ? '刷新程序列表' : 'Refresh Apps',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'tune',
                  child: Row(
                    children: [
                      const Icon(Icons.tune,
                          color: Colors.amberAccent, size: 20),
                      const SizedBox(width: 10),
                      Text(
                        localeName.startsWith('zh')
                            ? '视口与裁剪微调'
                            : 'Edge Crop & Viewport',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13),
                      ),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'force_floating_bar',
                  child: _dockMenuRow(
                    _forceShowFloatingBar.value
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    localeName.startsWith('zh')
                        ? (_forceShowFloatingBar.value
                            ? '悬浮控制栏常驻: 开'
                            : '悬浮控制栏常驻: 关')
                        : (_forceShowFloatingBar.value
                            ? 'Pin Floating Bar: On'
                            : 'Pin Floating Bar: Off'),
                    color: _forceShowFloatingBar.value
                        ? Colors.greenAccent
                        : Colors.cyanAccent,
                  ),
                ),
                if (gFFI.ffiModel.keyboard) ...[
                  const PopupMenuDivider(height: 1),
                  // 原本浮动快捷控制栏里的按钮，单程序模式统一放到这里
                  PopupMenuItem(
                    value: 'display',
                    child: _dockMenuRow(
                        Icons.tv,
                        localeName.startsWith('zh') ? '显示与画质' : 'Display'),
                  ),
                  PopupMenuItem(
                    value: 'keyboard',
                    child: _dockMenuRow(
                        Icons.keyboard,
                        localeName.startsWith('zh') ? '软键盘' : 'Keyboard'),
                  ),
                  PopupMenuItem(
                    value: 'shortcut_keys',
                    child: _dockMenuRow(
                      Icons.keyboard_command_key,
                      localeName.startsWith('zh')
                          ? (_keyHelpCollapsed.value ? '显示快捷按键' : '隐藏快捷按键')
                          : (_keyHelpCollapsed.value
                              ? 'Show Shortcut Keys'
                              : 'Hide Shortcut Keys'),
                    ),
                  ),
                  if (isAndroid)
                    PopupMenuItem(
                      value: 'input_method',
                      child: _dockMenuRow(
                          Icons.language,
                          localeName.startsWith('zh')
                              ? '输入法'
                              : 'Input Method'),
                    ),
                  if (!isWeb)
                    PopupMenuItem(
                      value: 'mic',
                      child: _dockMenuRow(
                        gFFI.chatModel.voiceCallStatus.value ==
                                VoiceCallStatus.connected
                            ? Icons.mic_rounded
                            : Icons.mic_none_rounded,
                        gFFI.chatModel.voiceCallStatus.value ==
                                VoiceCallStatus.connected
                            ? '关闭远程麦克风'
                            : '开启远程麦克风',
                        color: gFFI.chatModel.voiceCallStatus.value ==
                                VoiceCallStatus.connected
                            ? Colors.greenAccent
                            : Colors.cyanAccent,
                      ),
                    ),
                  PopupMenuItem(
                    value: 'mouse_touch',
                    child: _dockMenuRow(
                      gFFI.ffiModel.touchMode ? Icons.mouse : Icons.touch_app,
                      localeName.startsWith('zh')
                          ? (gFFI.ffiModel.touchMode ? '切换为鼠标模式' : '切换为触屏模式')
                          : (gFFI.ffiModel.touchMode
                              ? 'Switch to Mouse Mode'
                              : 'Switch to Touch Mode'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'close',
                    child: _dockMenuRow(
                      Icons.clear,
                      localeName.startsWith('zh') ? '断开连接' : 'Disconnect',
                      color: Colors.redAccent,
                    ),
                  ),
                ],
                const PopupMenuDivider(height: 1),
                if (inSingleAppView)
                  PopupMenuItem(
                    value: 'exit',
                    child: Row(
                      children: [
                        const Icon(Icons.fullscreen,
                            color: Colors.redAccent, size: 20),
                        const SizedBox(width: 10),
                        Text(
                          localeName.startsWith('zh')
                              ? '退出单程序 (全屏桌面)'
                              : 'Exit Single App (Desktop)',
                          style: const TextStyle(
                              color: Colors.white, fontSize: 13),
                        ),
                      ],
                    ),
                  )
                else if (gFFI.ffiModel.showBottomAppDock.value)
                  PopupMenuItem(
                    value: 'toggle_bottom_dock',
                    child: _dockMenuRow(
                      Icons.dashboard_customize_rounded,
                      localeName.startsWith('zh')
                          ? '关闭程序列表栏'
                          : 'Close App Dock',
                      color: Colors.redAccent,
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    });
  }

  Widget _dockMenuRow(IconData icon, String label,
      {Color color = Colors.cyanAccent}) {
    return Row(
      children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 10),
        Text(label, style: const TextStyle(color: Colors.white, fontSize: 13)),
      ],
    );
  }

  IconData _resolveAppIcon(String name, String title) {
    final lower = (name + title).toLowerCase();
    if (lower.contains('wechat') || lower.contains('weixin')) {
      return Icons.chat_bubble_rounded;
    }
    if (lower.contains('code') ||
        lower.contains('studio') ||
        lower.contains('idea') ||
        lower.contains('pycharm')) {
      return Icons.code_rounded;
    }
    if (lower.contains('chrome') ||
        lower.contains('edge') ||
        lower.contains('firefox') ||
        lower.contains('browser')) {
      return Icons.public_rounded;
    }
    if (lower.contains('explorer') || lower.contains('file')) {
      return Icons.folder_rounded;
    }
    if (lower.contains('term') ||
        lower.contains('cmd') ||
        lower.contains('powershell') ||
        lower.contains('wt')) {
      return Icons.terminal_rounded;
    }
    if (lower.contains('qq')) {
      return Icons.forum_rounded;
    }
    if (lower.contains('music') ||
        lower.contains('spotify') ||
        lower.contains('cloudmusic')) {
      return Icons.music_note_rounded;
    }
    if (lower.contains('word') ||
        lower.contains('excel') ||
        lower.contains('powerpnt') ||
        lower.contains('wps')) {
      return Icons.description_rounded;
    }
    return Icons.laptop_chromebook_rounded;
  }

  Color _resolveAppColor(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('wechat') || lower.contains('weixin')) {
      return const Color(0xFF07C160);
    }
    if (lower.contains('code')) {
      return const Color(0xFF007ACC);
    }
    if (lower.contains('chrome') || lower.contains('edge')) {
      return const Color(0xFF4285F4);
    }
    if (lower.contains('qq')) {
      return const Color(0xFF12B7F5);
    }
    return Colors.white70;
  }

  void _showSingleAppAdjustSheet(BuildContext context) async {
    final cm = gFFI.canvasModel;
    final appName = cm.currentSelectedAppName;

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final cropL = cm.appCropLeft;
            final cropT = cm.appCropTop;
            final cropR = cm.appCropRight;
            final cropB = cm.appCropBottom;

            Widget buildCropRow(String label, IconData icon, int val,
                ValueChanged<int> onChanged) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Icon(icon, size: 18, color: Colors.black87),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 72,
                      child: Text(
                        label,
                        style: const TextStyle(
                            fontSize: 13,
                            color: Colors.black87,
                            fontWeight: FontWeight.w500),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.remove_circle_outline,
                          size: 20, color: Colors.black54),
                      onPressed: () {
                        final n = max(0, val - 1);
                        onChanged(n);
                      },
                    ),
                    SizedBox(
                      width: 52,
                      child: Text(
                        '$val px',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            fontSize: 13,
                            color: Colors.black87,
                            fontWeight: FontWeight.bold),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add_circle_outline,
                          size: 20, color: Colors.black54),
                      onPressed: () {
                        final n = min(300, val + 1);
                        onChanged(n);
                      },
                    ),
                    Expanded(
                      child: Slider(
                        value: val.toDouble().clamp(0.0, 300.0),
                        min: 0,
                        max: 300,
                        divisions: 300,
                        activeColor: const Color(0xFF0071FF),
                        inactiveColor: Colors.black12,
                        onChanged: (v) {
                          onChanged(v.round());
                        },
                      ),
                    ),
                  ],
                ),
              );
            }

            return Padding(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: 16,
                bottom: MediaQuery.of(sheetContext).viewInsets.bottom + 16,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Header
                    Row(
                      children: [
                        const Icon(Icons.tune,
                            color: Colors.black87, size: 22),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                localeName.startsWith('zh')
                                    ? '单程序微调与目标放大倍率'
                                    : 'Single App Scale & Crop',
                                style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.black87),
                              ),
                              Text(
                                appName.isEmpty
                                    ? (localeName.startsWith('zh')
                                        ? '全局/默认'
                                        : 'Global Default')
                                    : (localeName.startsWith('zh')
                                        ? '程序: $appName (独立记忆)'
                                        : 'App: $appName (Per-App Memory)'),
                                style: const TextStyle(
                                    fontSize: 12, color: Colors.black54),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, color: Colors.black54),
                          onPressed: () => Navigator.pop(sheetContext),
                        ),
                      ],
                    ),
                    const Divider(color: Colors.black12),

                    // Phone resolution & remote window size calculation
                    Text(
                      localeName.startsWith('zh')
                          ? '目标放大倍率 (全屏自动匹配)'
                          : 'Target Scale Factor (Fullscreen Auto-Fit)',
                      style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: Colors.black87),
                    ),
                    const SizedBox(height: 6),
                    // Auto-detected physical phone resolution & viewport card
                    Builder(builder: (context) {
                      final currentScale = cm.singleAppScaleOverride;
                      final dims = cm.calculateRemoteWindowTargetSize(
                          scaleOverride: currentScale);
                      final phoneW = dims['phoneW'] ?? 1260;
                      final phoneH = dims['phoneH'] ?? 2800;
                      final viewW = dims['viewW'] ?? 1260;
                      final viewH = dims['viewH'] ?? 2600;
                      final dockPx = dims['dockPx'] ?? 200;
                      final effectiveW = dims['effectiveW'] ?? 630;
                      final effectiveH = dims['effectiveH'] ?? 1300;
                      final targetW = dims['targetW'] ?? 700;
                      final targetH = dims['targetH'] ?? 1300;

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF5F7FA),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                  color: Colors.black12, width: 0.8),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.smartphone_rounded,
                                        color: Colors.black87, size: 16),
                                    const SizedBox(width: 6),
                                    Text(
                                      localeName.startsWith('zh')
                                          ? '手机物理屏幕: ${phoneW}x$phoneH'
                                          : 'Device Screen: ${phoneW}x$phoneH',
                                      style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.black87),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  localeName.startsWith('zh')
                                      ? '扣除底栏(${dockPx}px)可用视口: ${viewW}x$viewH'
                                      : 'Viewport (less dock ${dockPx}px): ${viewW}x$viewH',
                                  style: const TextStyle(
                                      fontSize: 11, color: Colors.black54),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          // Quick preset buttons for scale
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final s in [
                                1.0,
                                1.25,
                                1.5,
                                1.75,
                                2.0,
                                2.25,
                                2.5,
                                3.0
                              ]) ...[
                                InkWell(
                                  onTap: () async {
                                    setSheetState(() {
                                      cm.singleAppScaleOverride = s;
                                    });
                                    await cm.syncCurrentAppWindowSize(
                                        scaleOverride: s);
                                    await cm.updateViewStyle(force: true);
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 10, vertical: 5),
                                    decoration: BoxDecoration(
                                      color: (currentScale - s).abs() < 0.03
                                          ? const Color(0xFF0071FF)
                                          : const Color(0xFFF2F4F7),
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: (currentScale - s).abs() < 0.03
                                            ? const Color(0xFF0071FF)
                                            : Colors.black12,
                                        width: 0.8,
                                      ),
                                    ),
                                    child: Text(
                                      '${s}x',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: (currentScale - s).abs() < 0.03
                                            ? Colors.white
                                            : Colors.black87,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 8),
                          // Stepper for custom fine-tune scale
                          Row(
                            children: [
                              IconButton(
                                icon: const Icon(Icons.remove_circle_outline,
                                    color: Colors.black54, size: 22),
                                onPressed: () async {
                                  final newS =
                                      (currentScale - 0.1).clamp(0.8, 4.0);
                                  final roundedS =
                                      (newS * 10).round() / 10.0;
                                  setSheetState(() {
                                    cm.singleAppScaleOverride = roundedS;
                                  });
                                  await cm.syncCurrentAppWindowSize(
                                      scaleOverride: roundedS);
                                  await cm.updateViewStyle(force: true);
                                },
                              ),
                              Expanded(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      vertical: 5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF5F7FA),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                        color: Colors.black12, width: 0.6),
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    '当前放大: ${currentScale.toStringAsFixed(1)}x',
                                    style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.black87),
                                  ),
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.add_circle_outline,
                                    color: Colors.black54, size: 22),
                                onPressed: () async {
                                  final newS =
                                      (currentScale + 0.1).clamp(0.8, 4.0);
                                  final roundedS =
                                      (newS * 10).round() / 10.0;
                                  setSheetState(() {
                                    cm.singleAppScaleOverride = roundedS;
                                  });
                                  await cm.syncCurrentAppWindowSize(
                                      scaleOverride: roundedS);
                                  await cm.updateViewStyle(force: true);
                                },
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          // Formula explanation card
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF5F7FA),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '• 视口折算: ${viewW}x${viewH} ÷ ${currentScale.toStringAsFixed(1)}x = ${effectiveW}x${effectiveH}',
                                  style: const TextStyle(
                                      fontSize: 11, color: Colors.black54),
                                ),
                                Text(
                                  '• 加上裁切(左+${cropL} 右+${cropR} 上+${cropT} 下+${cropB}) ➔ 远端设为 ${targetW}x${targetH}',
                                  style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                      color: Colors.black87),
                                ),
                                Text(
                                  '• 裁切后为 ${effectiveW}x${effectiveH}，放大 ${currentScale.toStringAsFixed(1)}x 刚好铺满！',
                                  style: const TextStyle(
                                      fontSize: 11, color: Colors.black54),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 10),
                          // Action button to resize remote window
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF0071FF),
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8)),
                              ),
                              icon: const Icon(Icons.aspect_ratio, size: 18),
                              label: Text(
                                localeName.startsWith('zh')
                                    ? '🚀 同步调整远端窗口 (${targetW}x$targetH)'
                                    : 'Sync Remote Window (${targetW}x$targetH)',
                                style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold),
                              ),
                              onPressed: () async {
                                await cm.syncCurrentAppWindowSize();
                                await cm.updateViewStyle(force: true);
                                BotToast.showText(
                                  text: localeName.startsWith('zh')
                                      ? '已同步调整远端窗口为: ${targetW}x$targetH (放大 ${currentScale.toStringAsFixed(1)}x)'
                                      : 'Resized remote window to ${targetW}x$targetH (${currentScale.toStringAsFixed(1)}x)',
                                );
                              },
                            ),
                          ),
                        ],
                      );
                    }),
                    const Divider(color: Colors.black12, height: 24),

                    // Single App Remote Desktop Resolution
                    Text(
                      localeName.startsWith('zh')
                          ? '远端桌面分辨率 (单程序模式记忆)'
                          : 'Remote Desktop Resolution (Single App Memory)',
                      style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: Colors.black87),
                    ),
                    const SizedBox(height: 6),
                    Builder(builder: (context) {
                      final curRes = cm.singleAppResolution;
                      final resList = [
                        {'label': '2800x2160 (默认推荐)', 'val': '2800x2160', 'w': 2800, 'h': 2160},
                        {'label': '3840x2160 (4K超清)', 'val': '3840x2160', 'w': 3840, 'h': 2160},
                        {'label': '2560x1440 (2K宽屏)', 'val': '2560x1440', 'w': 2560, 'h': 1440},
                        {'label': '1920x1080 (1080P)', 'val': '1920x1080', 'w': 1920, 'h': 1080},
                        {'label': '2800x2800 (超大方屏)', 'val': '2800x2800', 'w': 2800, 'h': 2800},
                      ];

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF5F7FA),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: Colors.black12, width: 0.8),
                            ),
                            child: Row(
                              children: [
                                const Icon(Icons.desktop_windows, color: Colors.black87, size: 16),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    localeName.startsWith('zh')
                                        ? '当前记忆分辨率: $curRes'
                                        : 'Current Memory: $curRes',
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.black87),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final item in resList) ...[
                                InkWell(
                                  onTap: () async {
                                    final val = item['val'] as String;
                                    final w = item['w'] as int;
                                    final h = item['h'] as int;
                                    await cm.setSingleAppResolution(val);
                                    setSheetState(() {});
                                    bind.sessionChangeResolution(
                                      sessionId: gFFI.sessionId,
                                      display: gFFI.ffiModel.pi.currentDisplay,
                                      width: w,
                                      height: h,
                                    );
                                    final peerId = widget.id.isNotEmpty ? widget.id : cm.id;
                                    final savedDpi = bind.mainGetPeerOptionSync(id: peerId, key: 'custom-dpi-scale');
                                    if (savedDpi.isNotEmpty) {
                                      bind.sessionPeerOption(
                                        sessionId: gFFI.sessionId,
                                        name: 'set_display_dpi',
                                        value: savedDpi,
                                      );
                                    }
                                    await cm.syncCurrentAppWindowSize();
                                    await cm.updateViewStyle(force: true);
                                    BotToast.showText(
                                      text: localeName.startsWith('zh')
                                          ? '已切换并记忆单程序桌面分辨率: $val'
                                          : 'Switched & saved single app resolution: $val',
                                    );
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                    decoration: BoxDecoration(
                                      color: curRes == item['val'] ? const Color(0xFF0071FF) : const Color(0xFFF2F4F7),
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: curRes == item['val'] ? const Color(0xFF0071FF) : Colors.black12,
                                        width: 0.8,
                                      ),
                                    ),
                                    child: Text(
                                      item['label'] as String,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: curRes == item['val'] ? Colors.white : Colors.black87,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      );
                    }),
                    const Divider(color: Colors.black12, height: 24),

                    // Window Capture Mode
                    Text(
                      localeName.startsWith('zh')
                          ? '窗口获取方式 (可按程序独立指定)'
                          : 'Window Capture Mode (Per-App Configurable)',
                      style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: Colors.black87),
                    ),
                    const SizedBox(height: 6),
                    Builder(builder: (context) {
                      final appCfg = cm.getAppCaptureModeConfig(appName);
                      final globalDirect = bind.mainGetLocalOption(key: 'direct_window_capture') != 'N';

                      Widget buildModeOption({
                        required String title,
                        required String subtitle,
                        required String modeKey,
                        required IconData icon,
                      }) {
                        final isSelected = appCfg == modeKey;
                        return InkWell(
                          onTap: () async {
                            setSheetState(() {});
                            await cm.setAppCaptureModeConfig(modeKey, appName);
                            await cm.syncCurrentAppWindowSize();
                            await cm.updateViewStyle(force: true);
                            BotToast.showText(
                              text: localeName.startsWith('zh')
                                  ? (appName.isEmpty ? '已更新窗口获取方式' : '程序 $appName 已设为: $title')
                                  : 'Updated capture mode to $title',
                            );
                          },
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: isSelected ? const Color(0x140071FF) : const Color(0xFFF5F7FA),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: isSelected ? const Color(0xFF0071FF) : Colors.black12,
                                width: isSelected ? 1.2 : 0.6,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(icon, size: 20, color: isSelected ? const Color(0xFF0071FF) : Colors.black54),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        title,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                                          color: isSelected ? const Color(0xFF0071FF) : Colors.black87,
                                        ),
                                      ),
                                      const SizedBox(height: 1),
                                      Text(
                                        subtitle,
                                        style: const TextStyle(fontSize: 10, color: Colors.black54),
                                      ),
                                    ],
                                  ),
                                ),
                                if (isSelected)
                                  const Icon(Icons.check_circle, size: 18, color: Color(0xFF0071FF)),
                              ],
                            ),
                          ),
                        );
                      }

                      return Column(
                        children: [
                          if (appName.isNotEmpty)
                            buildModeOption(
                              title: localeName.startsWith('zh')
                                  ? '跟随统一设置 (默认: ${globalDirect ? "从程序直接获取" : "从桌面裁剪画面"})'
                                  : 'Inherit Global (${globalDirect ? "Direct" : "Crop"})',
                              subtitle: localeName.startsWith('zh')
                                  ? '未单独指定，使用全局默认设置'
                                  : 'Use global default setting',
                              modeKey: 'inherit',
                              icon: Icons.sync,
                            ),
                          buildModeOption(
                            title: localeName.startsWith('zh') ? '从程序直接获取窗口' : 'Direct Window Capture',
                            subtitle: localeName.startsWith('zh')
                                ? '独立隔离无遮挡，微调裁边时右侧平滑自适应延伸补齐（可能无法显示中文输入法候选词）'
                                : 'Isolated capture, smooth edge resizing (may not show Chinese IME candidate bar)',
                            modeKey: 'direct',
                            icon: Icons.crop_free,
                          ),
                          buildModeOption(
                            title: localeName.startsWith('zh') ? '从桌面裁剪画面 (虚拟屏整屏适配)' : 'Crop from Desktop',
                            subtitle: localeName.startsWith('zh')
                                ? '适合 Notepad++ 等限制高度的原生 Win32 窗口，无缝撑满全屏'
                                : 'Best for Win32 apps with fixed max-height constraints',
                            modeKey: 'crop',
                            icon: Icons.desktop_windows_outlined,
                          ),
                        ],
                      );
                    }),
                    const Divider(color: Colors.black12, height: 24),

                    // Edge crop sliders
                    Text(
                      localeName.startsWith('zh')
                          ? '四边微调裁剪 (实时生效并按程序记忆)'
                          : '4-Edge Crop (Live Preview & Per-App Memory)',
                      style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: Colors.black87),
                    ),
                    const SizedBox(height: 4),
                    buildCropRow(
                      localeName.startsWith('zh') ? '左边裁剪' : 'Left',
                      Icons.border_left,
                      cropL,
                      (n) async {
                        setSheetState(() {});
                        cm.saveAppCrop(appName, n, cropT, cropR, cropB);
                        await cm.syncCurrentAppWindowSize(customCropL: n);
                        await cm.updateViewStyle(force: true);
                      },
                    ),
                    buildCropRow(
                      localeName.startsWith('zh') ? '上边裁剪' : 'Top',
                      Icons.border_top,
                      cropT,
                      (n) async {
                        setSheetState(() {});
                        cm.saveAppCrop(appName, cropL, n, cropR, cropB);
                        await cm.syncCurrentAppWindowSize(customCropT: n);
                        await cm.updateViewStyle(force: true);
                      },
                    ),
                    buildCropRow(
                      localeName.startsWith('zh') ? '右边裁剪' : 'Right',
                      Icons.border_right,
                      cropR,
                      (n) async {
                        setSheetState(() {});
                        cm.saveAppCrop(appName, cropL, cropT, n, cropB);
                        await cm.syncCurrentAppWindowSize(customCropR: n);
                        await cm.updateViewStyle(force: true);
                      },
                    ),
                    buildCropRow(
                      localeName.startsWith('zh') ? '下边裁剪' : 'Bottom',
                      Icons.border_bottom,
                      cropB,
                      (n) async {
                        setSheetState(() {});
                        cm.saveAppCrop(appName, cropL, cropT, cropR, n);
                        await cm.syncCurrentAppWindowSize(customCropB: n);
                        await cm.updateViewStyle(force: true);
                      },
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        localeName.startsWith('zh')
                            ? '允许双指缩放画布'
                            : 'Allow Pinch Zoom Canvas',
                        style: const TextStyle(
                            fontSize: 13, color: Colors.black87),
                      ),
                      subtitle: Text(
                        localeName.startsWith('zh')
                            ? '默认关闭，触屏操作时防止手势误触画面收缩'
                            : 'Disabled by default to avoid accidental zooming',
                        style: const TextStyle(
                            fontSize: 11, color: Colors.black54),
                      ),
                      value: cm.allowSingleAppZoom,
                      activeColor: Colors.blue,
                      onChanged: (val) {
                        cm.allowSingleAppZoom = val;
                        setSheetState(() {});
                      },
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton.icon(
                          icon: const Icon(Icons.restart_alt,
                              size: 16, color: Colors.black54),
                          label: Text(
                            localeName.startsWith('zh') ? '重置微调' : 'Reset Crop',
                            style: const TextStyle(
                                color: Colors.black54, fontSize: 12),
                          ),
                          onPressed: () async {
                            cm.saveAppCrop(appName, 0, 0, 0, 0);
                            await cm.syncCurrentAppWindowSize(
                              customCropL: 0,
                              customCropT: 0,
                              customCropR: 0,
                              customCropB: 0,
                            );
                            await cm.updateViewStyle(force: true);
                            setSheetState(() {});
                          },
                        ),
                        const SizedBox(width: 8),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.cyanAccent,
                            foregroundColor: Colors.black,
                          ),
                          child: Text(
                            localeName.startsWith('zh') ? '完成' : 'Done',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          onPressed: () => Navigator.pop(sheetContext),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );

    if (isAndroid) {
      await gFFI.invokeMethod("enable_soft_keyboard", false);
    }
  }

  bool _isCurrentDisplayVdd() {
    final pi = gFFI.ffiModel.pi;
    if (pi.displays.isEmpty) return false;
    final cur = pi.currentDisplay;
    final vddName = pi.platformAdditions['vdd_display_name'] as String?;
    if (vddName != null && vddName.isNotEmpty) {
      if (cur >= 0 && cur < pi.displays.length) {
        return cur == pi.displays.length - 1 || cur != 0;
      }
      return true;
    }
    if (cur >= 0 && cur < pi.displays.length) {
      return pi.displays[cur].isVirtualDisplayResolution;
    }
    return false;
  }

  Future<void> _openReceivedFile(String filePath) async {
    try {
      if (isAndroid) {
        final ok = await gFFI.invokeMethod('open_file', {'path': filePath});
        if (ok != true) showToast('无法打开该文件: $filePath');
        return;
      }
      final uri = Uri.file(filePath);
      if (!await canLaunchUrl(uri)) {
        showToast('无法打开该文件: $filePath');
        return;
      }
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      showToast('打开文件失败: $e');
    }
  }

  Widget _buildFileThumbOrIcon(String filePath, {double size = 44}) {
    final lower = filePath.toLowerCase();
    final isImg = lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.heic') ||
        lower.endsWith('.heif');
    IconData fallbackIcon = Icons.insert_drive_file;
    Color iconColor = MyTheme.accent;
    if (isImg) {
      fallbackIcon = Icons.image;
      iconColor = Colors.lightBlueAccent;
    } else if (lower.endsWith('.mp4') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.avi')) {
      fallbackIcon = Icons.movie;
      iconColor = Colors.purpleAccent;
    } else if (lower.endsWith('.mp3') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.flac') ||
        lower.endsWith('.m4a')) {
      fallbackIcon = Icons.audiotrack;
      iconColor = Colors.orangeAccent;
    } else if (lower.endsWith('.pdf')) {
      fallbackIcon = Icons.picture_as_pdf;
      iconColor = Colors.redAccent;
    } else if (lower.endsWith('.apk')) {
      fallbackIcon = Icons.android;
      iconColor = Colors.greenAccent;
    } else if (lower.endsWith('.zip') ||
        lower.endsWith('.rar') ||
        lower.endsWith('.7z')) {
      fallbackIcon = Icons.folder_zip;
      iconColor = Colors.amber;
    }

    if (isImg && filePath.isNotEmpty) {
      final f = File(filePath);
      if (f.existsSync()) {
        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.file(
            f,
            width: size,
            height: size,
            fit: BoxFit.cover,
            cacheWidth: (size * 3).toInt(),
            errorBuilder: (_, __, ___) => Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                color: iconColor.withOpacity(0.18),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(fallbackIcon, color: iconColor, size: size * 0.55),
            ),
          ),
        );
      }
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: iconColor.withOpacity(0.18),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Icon(fallbackIcon, color: iconColor, size: size * 0.55),
    );
  }

  void _showOpenBubble(String filePath) {
    final overlayState = globalKey.currentState?.overlay;
    if (overlayState == null) return;
    final name = filePath.split(Platform.pathSeparator).last;
    late final OverlayEntry entry;
    bool removed = false;
    void dismiss() {
      if (removed) return;
      removed = true;
      try {
        entry.remove();
      } catch (_) {}
    }

    entry = OverlayEntry(builder: (ctx) {
      return Align(
        alignment: const Alignment(0.88, 0.72),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              dismiss();
              _openReceivedFile(filePath);
            },
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white24, width: 1),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black45,
                    blurRadius: 10,
                    offset: Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildFileThumbOrIcon(filePath, size: 44),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 130),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w600),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        const Text(
                          '点击打开',
                          style: TextStyle(
                              color: Color(0xFF64B5F6), fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  GestureDetector(
                    onTap: dismiss,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close, color: Colors.white54, size: 16),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    });
    overlayState.insert(entry);
    Future.delayed(const Duration(seconds: 10), dismiss);
  }

  void _showFileTransferSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.6,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                '文件传输',
                style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Theme.of(ctx).colorScheme.onSurface),
              ),
            ),
            Expanded(
              child: Obx(() {
                final jobs = gFFI.fileModel.jobController.jobTable
                    .where((j) =>
                        j.isRemoteToLocal || j.type == JobType.transfer)
                    .toList()
                    .reversed
                    .toList();
                if (jobs.isEmpty) {
                  return const Center(child: Text('暂无传输任务'));
                }
                return ListView.builder(
                  itemCount: jobs.length,
                  itemBuilder: (context, index) {
                    final job = jobs[index];
                    final speed = job.speed > 0
                        ? readableFileSize(job.speed) + '/s'
                        : '';
                    final canOpen = job.isRemoteToLocal &&
                        job.state == JobState.done &&
                        job.to.isNotEmpty;
                    final dirLabel = job.isRemoteToLocal ? '接收' : '发送';
                    final pct = job.state == JobState.done
                        ? 1.0
                        : job.percent.clamp(0.0, 1.0);
                    final pctText = job.state == JobState.done
                        ? '100%'
                        : job.percentText;
                    return ListTile(
                      dense: true,
                      onTap: canOpen ? () => _openReceivedFile(job.to) : null,
                      leading: canOpen
                          ? _buildFileThumbOrIcon(job.to, size: 36)
                          : Icon(
                              job.isRemoteToLocal
                                  ? Icons.file_download
                                  : Icons.file_upload,
                              color: MyTheme.accent,
                              size: 20,
                            ),
                      title: Text(
                        job.fileName.isNotEmpty ? job.fileName : job.jobName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 2),
                          LinearProgressIndicator(value: pct),
                          const SizedBox(height: 3),
                          Text(
                            '$dirLabel  $pctText  ${job.getStatus()}  $speed',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 10, color: Colors.grey),
                          ),
                        ],
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (job.state == JobState.inProgress)
                            IconButton(
                              icon: const Icon(Icons.pause, size: 18),
                              tooltip: '暂停',
                              onPressed: () =>
                                  gFFI.fileModel.jobController.pauseJob(job.id),
                            )
                          else if (job.state == JobState.paused)
                            IconButton(
                              icon: const Icon(Icons.play_arrow, size: 18),
                              tooltip: '继续',
                              onPressed: () => gFFI.fileModel.jobController
                                  .resumeJob(job.id),
                            ),
                          if (job.state == JobState.inProgress ||
                              job.state == JobState.paused ||
                              job.state == JobState.error)
                            IconButton(
                              icon: const Icon(Icons.close, size: 18),
                              tooltip: '终止',
                              onPressed: () => gFFI.fileModel.jobController
                                  .terminateJob(job.id),
                            ),
                          if (canOpen)
                            IconButton(
                              icon: const Icon(Icons.open_in_new, size: 18),
                              tooltip: '打开',
                              onPressed: () => _openReceivedFile(job.to),
                            ),
                        ],
                      ),
                    );
                  },
                );
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCollapsedFabIcon() {
    return Obx(() {
      final jobs = gFFI.fileModel.jobController.jobTable.toList();
      JobProgress? active;
      for (final j in jobs) {
        if (j.state == JobState.inProgress && j.isRemoteToLocal) {
          active = j;
          break;
        }
      }
      if (active == null) {
        return _buildHamburgerIcon(gFFI.qualityMonitorModel.isFastCap.value);
      }
      final doneCount = jobs
          .where((j) => j.isRemoteToLocal && j.state == JobState.done)
          .length;
      final speed = active.speed > 0
          ? readableFileSize(active.speed) + '/s'
          : '';
      return Stack(
        alignment: Alignment.center,
        children: [
          SizedBox(
            width: 40,
            height: 40,
            child: CircularProgressIndicator(
              value: active.percent.clamp(0.0, 1.0),
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
              strokeWidth: 3.5,
            ),
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                active.percentText,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold),
              ),
              if (speed.isNotEmpty)
                Text(
                  speed,
                  style: const TextStyle(color: Colors.white, fontSize: 7.5),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
          if (doneCount > 0)
            Positioned(
              right: 0,
              top: 0,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: const BoxDecoration(
                  color: Color(0xFF00E676),
                  shape: BoxShape.circle,
                ),
                constraints:
                    const BoxConstraints(minWidth: 16, minHeight: 16),
                child: Text(
                  '$doneCount',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 9,
                      fontWeight: FontWeight.bold),
                ),
              ),
            ),
        ],
      );
    });
  }

  Widget _buildHamburgerIcon(bool isVdd) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 17,
            height: 2.2,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(1.5),
            ),
          ),
          const SizedBox(height: 3.2),
          Container(
            width: 17,
            height: 2.2,
            decoration: BoxDecoration(
              color: isVdd ? const Color(0xFF00E676) : Colors.white,
              borderRadius: BorderRadius.circular(1.5),
              boxShadow: isVdd
                  ? const [
                      BoxShadow(
                        color: Color(0xCC00E676),
                        blurRadius: 4,
                        spreadRadius: 0.8,
                      )
                    ]
                  : null,
            ),
          ),
          const SizedBox(height: 3.2),
          Container(
            width: 17,
            height: 2.2,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(1.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRightQuickDot(Size size) {
    return Obx(() {
      if (gFFI.ffiModel.touchMode ||
          !gFFI.ffiModel.leftAnchorZone.value ||
          !gFFI.ffiModel.rightQuickDotEnabled.value ||
          !_showRightQuickDot.value) {
        return const SizedBox.shrink();
      }
      const double dotSize = 48.0;
      final double maxX = max(8.0, size.width - dotSize - 8.0);
      final double maxY = max(40.0, size.height - dotSize - 40.0);
      final double defaultX = max(8.0, size.width - dotSize - 14.0);
      final double defaultY = ((size.height - dotSize) / 2.0).clamp(40.0, maxY);
      final double savedRight = gFFI.ffiModel.rightQuickDotRight.value;
      final double savedBottom = gFFI.ffiModel.rightQuickDotBottom.value;
      final double curX = savedRight >= 0
          ? (size.width - dotSize - savedRight).clamp(8.0, maxX)
          : defaultX;
      final double curY = savedBottom >= 0
          ? (size.height - dotSize - savedBottom).clamp(40.0, maxY)
          : defaultY;

      final action = _quickDotSwipeAction.value;
      final touching = _quickDotTouching.value;
      final isZh = localeName.startsWith('zh');

      Widget hintPill(String text, bool active) {
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: active ? const Color(0xDD1976D2) : const Color(0xAA22262E),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: active ? Colors.white70 : Colors.white24,
              width: 1,
            ),
          ),
          child: Text(
            text,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 11,
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              decoration: TextDecoration.none,
            ),
          ),
        );
      }

      IconData dotIcon = Icons.circle_outlined;
      if (_quickDotDragging) {
        dotIcon = Icons.open_with_rounded;
      } else if (action == 'home') {
        dotIcon = Icons.vertical_align_top_rounded;
      } else if (action == 'end') {
        dotIcon = Icons.vertical_align_bottom_rounded;
      } else if (action == 'back') {
        dotIcon = Icons.arrow_back_rounded;
      }

      return Positioned(
        left: max(0.0, curX - 88.0),
        top: max(0.0, curY - 40.0),
        child: SizedBox(
          width: 88.0 + dotSize + 8.0,
          height: dotSize + 80.0,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              if (touching && _quickDotDragging)
                Positioned(
                  right: dotSize + 16.0,
                  top: 40.0 + (dotSize - 26.0) / 2.0,
                  child: IgnorePointer(
                    child: hintPill(isZh ? '拖动调整位置' : 'Drag to move', true),
                  ),
                ),
              if (touching && !_quickDotDragging) ...[
                Positioned(
                  right: 8.0,
                  top: 6.0,
                  child: IgnorePointer(
                    child: hintPill('↑ HOME', action == 'home'),
                  ),
                ),
                Positioned(
                  right: 8.0,
                  bottom: 6.0,
                  child: IgnorePointer(
                    child: hintPill('↓ END', action == 'end'),
                  ),
                ),
                Positioned(
                  right: dotSize + 16.0,
                  top: 40.0 + (dotSize - 26.0) / 2.0,
                  child: IgnorePointer(
                    child: hintPill(isZh ? '← 后退' : '← Back', action == 'back'),
                  ),
                ),
              ],
              Positioned(
                right: 8.0,
                top: 40.0,
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (event) {
                    if (event.kind == PointerDeviceKind.mouse) return;
                    _quickDotHideTimer?.cancel();
                    _quickDotTouching.value = true;
                    _quickDotDownPos = event.position;
                    _quickDotLastPos = event.position;
                    _quickDotInitPos = Offset(curX, curY);
                    _quickDotDragging = false;
                    _quickDotSwipeAction.value = '';
                    _quickDotDragTimer?.cancel();
                    _quickDotDragTimer =
                        Timer(const Duration(seconds: 3), () {
                      if (!mounted ||
                          !_quickDotTouching.value ||
                          _quickDotSwipeAction.value.isNotEmpty) {
                        return;
                      }
                      if ((_quickDotLastPos - _quickDotDownPos).distance < 14.0) {
                        _quickDotDragging = true;
                        HapticFeedback.mediumImpact();
                        setState(() {});
                      }
                    });
                  },
                  onPointerMove: (event) {
                    if (event.kind == PointerDeviceKind.mouse) return;
                    _quickDotLastPos = event.position;
                    final delta = event.position - _quickDotDownPos;
                    if (_quickDotDragging) {
                      final nextX =
                          (_quickDotInitPos.dx + delta.dx).clamp(8.0, maxX);
                      final nextY =
                          (_quickDotInitPos.dy + delta.dy).clamp(40.0, maxY);
                      gFFI.ffiModel.rightQuickDotRight.value =
                          max(0.0, size.width - dotSize - nextX);
                      gFFI.ffiModel.rightQuickDotBottom.value =
                          max(0.0, size.height - dotSize - nextY);
                      return;
                    }
                    if (delta.distance >= 20.0) {
                      _quickDotDragTimer?.cancel();
                      _quickDotDragTimer = null;
                      if (delta.dy < -20.0 && delta.dy.abs() > delta.dx.abs()) {
                        _quickDotSwipeAction.value = 'home';
                      } else if (delta.dy > 20.0 &&
                          delta.dy.abs() > delta.dx.abs()) {
                        _quickDotSwipeAction.value = 'end';
                      } else if (delta.dx < -20.0 &&
                          delta.dx.abs() > delta.dy.abs()) {
                        _quickDotSwipeAction.value = 'back';
                      } else {
                        _quickDotSwipeAction.value = '';
                      }
                    }
                  },
                  onPointerUp: (event) {
                    if (event.kind == PointerDeviceKind.mouse) return;
                    _quickDotDragTimer?.cancel();
                    _quickDotDragTimer = null;
                    _quickDotTouching.value = false;
                    if (_quickDotDragging) {
                      _quickDotDragging = false;
                      gFFI.ffiModel.saveRightQuickDotPos(
                        gFFI.ffiModel.rightQuickDotRight.value >= 0
                            ? gFFI.ffiModel.rightQuickDotRight.value
                            : max(0.0, size.width - dotSize - curX),
                        gFFI.ffiModel.rightQuickDotBottom.value >= 0
                            ? gFFI.ffiModel.rightQuickDotBottom.value
                            : max(0.0, size.height - dotSize - curY),
                      );
                      setState(() {});
                      if (_anchorPointerId == null) {
                        _scheduleQuickDotAutoHide();
                      }
                      return;
                    }
                    final act = _quickDotSwipeAction.value;
                    _quickDotSwipeAction.value = '';
                    final tapDist = (event.position - _quickDotDownPos).distance;
                    if (act.isNotEmpty &&
                        gFFI.inputModel.keyboardPerm &&
                        !gFFI.inputModel.isViewCamera) {
                      _lastQuickDotTapTime = null;
                      if (act == 'home') {
                        gFFI.inputModel.inputKey('VK_HOME');
                      } else if (act == 'end') {
                        gFFI.inputModel.inputKey('VK_END');
                      } else if (act == 'back') {
                        bind.sessionInputKey(
                          sessionId: gFFI.sessionId,
                          name: 'VK_LEFT',
                          down: false,
                          press: true,
                          alt: true,
                          ctrl: false,
                          shift: false,
                          command: false,
                        );
                      }
                    } else if (act.isEmpty && tapDist < 12.0) {
                      final now = DateTime.now();
                      if (_lastQuickDotTapTime != null &&
                          now.difference(_lastQuickDotTapTime!).inMilliseconds <=
                              350) {
                        _lastQuickDotTapTime = null;
                        if (gFFI.inputModel.keyboardPerm &&
                            !gFFI.inputModel.isViewCamera) {
                          gFFI.inputModel.inputKey('VK_F5');
                          HapticFeedback.lightImpact();
                          BotToast.showText(
                            text: isZh ? '已发送 F5 刷新' : 'Sent F5',
                          );
                        }
                      } else {
                        _lastQuickDotTapTime = now;
                      }
                    } else {
                      _lastQuickDotTapTime = null;
                    }
                    if (_anchorPointerId == null) {
                      _scheduleQuickDotAutoHide();
                    }
                  },
                  onPointerCancel: (event) {
                    _quickDotDragTimer?.cancel();
                    _quickDotDragTimer = null;
                    _quickDotTouching.value = false;
                    _quickDotDragging = false;
                    _quickDotSwipeAction.value = '';
                    if (_anchorPointerId == null) {
                      _scheduleQuickDotAutoHide();
                    }
                  },
                  child: Container(
                    width: dotSize,
                    height: dotSize,
                    decoration: BoxDecoration(
                      color: (action.isNotEmpty || _quickDotDragging)
                          ? const Color(0xBBFFFFFF)
                          : const Color(0x55FFFFFF),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: const Color(0xAAFFFFFF),
                        width: 1.5,
                      ),
                      boxShadow: const [
                        BoxShadow(
                          color: Colors.black26,
                          blurRadius: 8,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Icon(
                      dotIcon,
                      color: (action.isNotEmpty || _quickDotDragging)
                          ? const Color(0xFF1976D2)
                          : Colors.white,
                      size: 22,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    });
  }

  Widget _buildFloatingEscKeyContent() {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () {
          gFFI.inputModel.inputKey('VK_ESCAPE');
        },
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xBB000000),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.white24, width: 1.0),
            boxShadow: const [
              BoxShadow(
                color: Colors.black38,
                blurRadius: 4,
                offset: Offset(0, 2),
              ),
            ],
          ),
          child: const Center(
            child: Text(
              'Esc',
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.bold,
                letterSpacing: 0.5,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget getBodyForDesktopWithListener() {
    final ffiModel = Provider.of<FfiModel>(context);
    var paints = <Widget>[ImagePaint(ffiModel: ffiModel)];
    if (showCursorPaint) {
      final cursor = bind.sessionGetToggleOptionSync(
          sessionId: sessionId, arg: 'show-remote-cursor');
      if (ffiModel.keyboard || cursor) {
        paints.add(CursorPaint(widget.id));
      }
    }
    return Container(
        color: MyTheme.canvasColor, child: Stack(children: paints));
  }

  List<TTextMenu> _getMobileActionMenus() {
    if (gFFI.ffiModel.pi.platform != kPeerPlatformAndroid ||
        !gFFI.ffiModel.keyboard) {
      return [];
    }
    final enabled = versionCmp(gFFI.ffiModel.pi.version, '1.2.7') >= 0;
    if (!enabled) return [];
    return [
      TTextMenu(
        child: Text(translate('Back')),
        onPressed: () => gFFI.inputModel.onMobileBack(),
      ),
      TTextMenu(
        child: Text(translate('Home')),
        onPressed: () => gFFI.inputModel.onMobileHome(),
      ),
      TTextMenu(
        child: Text(translate('Apps')),
        onPressed: () => gFFI.inputModel.onMobileApps(),
      ),
      TTextMenu(
        child: Text(translate('Volume up')),
        onPressed: () => gFFI.inputModel.onMobileVolumeUp(),
      ),
      TTextMenu(
        child: Text(translate('Volume down')),
        onPressed: () => gFFI.inputModel.onMobileVolumeDown(),
      ),
      TTextMenu(
        child: Text(translate('Power')),
        onPressed: () => gFFI.inputModel.onMobilePower(),
      ),
    ];
  }

  void showActions(String id) async {
    final size = MediaQuery.of(context).size;
    final x = 120.0;
    final y = size.height;
    final mobileActionMenus = isRdp ? <TTextMenu>[] : _getMobileActionMenus();
    final menus = isRdp
        ? <TTextMenu>[
            TTextMenu(
              child: Text(localeName.startsWith('zh') ? '重置画布缩放' : 'Reset Canvas'),
              trailingIcon: Icon(Icons.fit_screen, color: MyTheme.accent),
              onPressed: () {
                RdpManager.instance.viewStyle.value = kRemoteViewStyleAdaptive;
                gFFI.canvasModel.updateViewStyle(force: true);
              },
            ),
            TTextMenu(
              child: Text('Ctrl + Alt + Del'),
              trailingIcon: Icon(Icons.security, color: MyTheme.accent),
              onPressed: () {
                final rdp = RdpManager.instance;
                rdp.sendVkKey('VK_CONTROL', down: true, press: false);
                rdp.sendVkKey('VK_MENU', down: true, press: false);
                rdp.sendVkKey('VK_DELETE', down: true, press: true);
                rdp.sendVkKey('VK_MENU', down: false, press: false);
                rdp.sendVkKey('VK_CONTROL', down: false, press: false);
              },
            ),
            TTextMenu(
              child: Text(localeName.startsWith('zh') ? '锁定远端屏幕 (Win+L)' : 'Lock Screen (Win+L)'),
              trailingIcon: Icon(Icons.lock_outline, color: MyTheme.accent),
              onPressed: () {
                final rdp = RdpManager.instance;
                rdp.sendVkKey('VK_LWIN', down: true, press: false);
                rdp.sendVkKey('L', down: true, press: true);
                rdp.sendVkKey('VK_LWIN', down: false, press: false);
              },
            ),
            TTextMenu(
              child: Text(localeName.startsWith('zh') ? '任务管理器 (Ctrl+Shift+Esc)' : 'Task Manager'),
              trailingIcon: Icon(Icons.monitor_heart_outlined, color: MyTheme.accent),
              onPressed: () {
                final rdp = RdpManager.instance;
                rdp.sendVkKey('VK_CONTROL', down: true, press: false);
                rdp.sendVkKey('VK_SHIFT', down: true, press: false);
                rdp.sendVkKey('VK_ESCAPE', down: true, press: true);
                rdp.sendVkKey('VK_SHIFT', down: false, press: false);
                rdp.sendVkKey('VK_CONTROL', down: false, press: false);
              },
            ),
            TTextMenu(
              child: Text(localeName.startsWith('zh') ? '同步剪贴板到远端' : 'Sync Clipboard'),
              trailingIcon: Icon(Icons.content_paste, color: MyTheme.accent),
              onPressed: () async {
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                final text = data?.text ?? '';
                if (text.isNotEmpty) {
                  RdpManager.instance.sendClipboardText(text);
                  showToast(localeName.startsWith('zh') ? '已发送剪贴板到远端' : 'Clipboard synced');
                }
              },
            ),
          ]
        : toolbarControls(context, id, gFFI);
    final quickMenus = <TTextMenu>[
      if (isAndroid && !isWebDesktop && !gFFI.ffiModel.viewOnly && gFFI.ffiModel.keyboard)
        TTextMenu(
          child: Text(translate('Input Method')),
          trailingIcon: Transform.scale(
            scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
            child: IgnorePointer(
              child: IconButton(
                onPressed: null,
                icon: Icon(Icons.language, color: MyTheme.accent),
              ),
            ),
          ),
          onPressed: () => gFFI.invokeMethod("show_input_method_picker", null),
        ),
      if (!isWebDesktop && !gFFI.ffiModel.viewOnly && gFFI.ffiModel.keyboard)
        TTextMenu(
          child: Text(localeName.startsWith('zh') ? '鼠标/触屏模式设置' : 'Mouse/Touch Settings'),
          trailingIcon: Transform.scale(
            scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
            child: IgnorePointer(
              child: IconButton(
                onPressed: null,
                icon: Icon(Icons.tune, color: MyTheme.accent),
              ),
            ),
          ),
          onPressed: () => setState(() => _showGestureHelp = !_showGestureHelp),
        ),
    ];
    final chatMenus = (!isWeb && !isRdp)
        ? [
            TTextMenu(
              child: Text(translate('Chat')),
              trailingIcon: Transform.scale(
                scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
                child: IgnorePointer(
                  child: IconButton(
                    onPressed: null,
                    icon: Icon(Icons.chat_outlined, color: MyTheme.accent),
                  ),
                ),
              ),
              onPressed: () => isAndroid
                  ? showChatOptions(widget.id)
                  : onPressedTextChat(widget.id),
            )
          ]
        : <TTextMenu>[];

    final allMenus = [
      ...quickMenus,
      ...mobileActionMenus,
      ...chatMenus,
      ...menus,
    ];

    final List<PopupMenuEntry<int>> more = [];
    int idx = 0;
    if (quickMenus.isNotEmpty) {
      for (final m in quickMenus) {
        more.add(PopupMenuItem<int>(child: m.getChild(), value: idx++));
      }
      more.add(const PopupMenuDivider());
    }
    if (mobileActionMenus.isNotEmpty) {
      for (final m in mobileActionMenus) {
        more.add(PopupMenuItem<int>(child: m.getChild(), value: idx++));
      }
      more.add(const PopupMenuDivider());
    }
    if (chatMenus.isNotEmpty) {
      for (final m in chatMenus) {
        more.add(PopupMenuItem<int>(child: m.getChild(), value: idx++));
      }
      more.add(const PopupMenuDivider());
    }
    for (final m in menus) {
      more.add(PopupMenuItem<int>(child: m.getChild(), value: idx++));
    }

    final selected = await showMenu<int>(
      context: context,
      position: RelativeRect.fromLTRB(x, y, x, y),
      items: more,
      elevation: 8,
    );
    if (selected != null && selected >= 0 && selected < allMenus.length) {
      allMenus[selected].onPressed?.call();
    }
  }

  onPressedTextChat(String id) {
    gFFI.chatModel.changeCurrentKey(MessageKey(id, ChatModel.clientModeID));
    gFFI.chatModel.toggleChatOverlay();
  }

  showChatOptions(String id) async {
    onPressVoiceCall() => bind.sessionRequestVoiceCall(sessionId: sessionId);
    onPressEndVoiceCall() => bind.sessionCloseVoiceCall(sessionId: sessionId);

    makeTextMenu(String label, Widget icon, VoidCallback onPressed,
            {TextStyle? labelStyle}) =>
        TTextMenu(
          child: Text(translate(label), style: labelStyle),
          trailingIcon: Transform.scale(
            scale: (isDesktop || isWebDesktop) ? 0.8 : 1,
            child: IgnorePointer(
              child: IconButton(
                onPressed: null,
                icon: icon,
              ),
            ),
          ),
          onPressed: onPressed,
        );

    final isInVoice = [
      VoiceCallStatus.waitingForResponse,
      VoiceCallStatus.connected
    ].contains(gFFI.chatModel.voiceCallStatus.value);
    final menus = [
      makeTextMenu('Text chat', Icon(Icons.message, color: MyTheme.accent),
          () => onPressedTextChat(widget.id)),
      isInVoice
          ? makeTextMenu(
              'End voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter:
                    ColorFilter.mode(Colors.redAccent, BlendMode.srcIn),
              ),
              onPressEndVoiceCall,
              labelStyle: TextStyle(color: Colors.redAccent))
          : makeTextMenu(
              'Voice call',
              SvgPicture.asset(
                'assets/call_wait.svg',
                colorFilter: ColorFilter.mode(MyTheme.accent, BlendMode.srcIn),
              ),
              onPressVoiceCall),
    ];

    final menuItems = menus
        .asMap()
        .entries
        .map((e) => PopupMenuItem<int>(child: e.value.getChild(), value: e.key))
        .toList();
    Future.delayed(Duration.zero, () async {
      final size = MediaQuery.of(context).size;
      final x = 120.0;
      final y = size.height;
      var index = await showMenu(
        context: context,
        position: RelativeRect.fromLTRB(x, y, x, y),
        items: menuItems,
        elevation: 8,
      );
      if (index != null && index < menus.length) {
        menus[index].onPressed?.call();
      }
    });
  }

  /// aka changeTouchMode
  BottomAppBar getGestureHelp() {
    return BottomAppBar(
        child: SingleChildScrollView(
            controller: ScrollController(),
            padding: EdgeInsets.symmetric(vertical: 10),
            child: GestureHelp(
              touchMode: gFFI.ffiModel.touchMode,
              onClose: () => setState(() => _showGestureHelp = false),
              onTouchModeChange: (t) {
                if (gFFI.ffiModel.touchMode != t) {
                  gFFI.ffiModel.toggleTouchMode();
                  final v = gFFI.ffiModel.touchMode ? 'Y' : 'N';
                  bind.mainSetLocalOption(key: kOptionTouchMode, value: v);
                }
              },
              virtualMouseMode: gFFI.ffiModel.virtualMouseMode,
              inputModel: gFFI.inputModel,
            )));
  }

  // * Currently mobile does not enable map mode
  // void changePhysicalKeyboardInputMode() async {
  //   var current = await bind.sessionGetKeyboardMode(id: widget.id) ?? "legacy";
  //   gFFI.dialogManager.show((setState, close) {
  //     void setMode(String? v) async {
  //       await bind.sessionSetKeyboardMode(id: widget.id, value: v ?? "");
  //       setState(() => current = v ?? '');
  //       Future.delayed(Duration(milliseconds: 300), close);
  //     }
  //
  //     return CustomAlertDialog(
  //         title: Text(translate('Physical Keyboard Input Mode')),
  //         content: Column(mainAxisSize: MainAxisSize.min, children: [
  //           getRadio('Legacy mode', 'legacy', current, setMode),
  //           getRadio('Map mode', 'map', current, setMode),
  //         ]));
  //   }, clickMaskDismiss: true);
  // }
}

class KeyHelpTools extends StatefulWidget {
  final bool isTablet;
  final bool showBar;
  final bool keyboardIsVisible;
  final bool showGestureHelp;
  final bool embedded;
  final bool? collapsed;
  final ValueChanged<bool>? onCollapseToggle;
  final ValueChanged<bool>? onExpandToggle;

  KeyHelpTools({
    this.isTablet = false,
    this.showBar = true,
    required this.keyboardIsVisible,
    required this.showGestureHelp,
    this.embedded = false,
    this.collapsed,
    this.onCollapseToggle,
    this.onExpandToggle,
  });

  @override
  State<KeyHelpTools> createState() => _KeyHelpToolsState();
}

class _KeyHelpToolsState extends State<KeyHelpTools> {
  var _fn = false;
  late bool _collapsed;
  final _key = GlobalKey();

  // Collapsed floating button position
  Offset _collapsedPos = Offset.zero;
  bool _isCollapsedPosInit = false;
  Offset _preSavedCollapsedPos = Offset.zero;
  bool _isCollapsedDragging = false;
  Offset _collapsedDragStartPos = Offset.zero;

  // Expanded floating panel position
  Offset? _panelPos;
  bool _isPanelDragging = false;
  Offset _panelDragStartFinger = Offset.zero;
  Offset _panelDragStartPos = Offset.zero;

  Orientation? _previousOrientation;

  @override
  void didUpdateWidget(KeyHelpTools oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.collapsed != null && widget.collapsed != oldWidget.collapsed) {
      _collapsed = widget.collapsed!;
    }
  }

  @override
  void initState() {
    super.initState();
    _collapsed = widget.collapsed ??
        (bind.mainGetLocalOption(key: 'key_help_tools_collapsed') == 'Y');
    if (widget.onExpandToggle != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        widget.onExpandToggle!(_fn);
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        final currentOrientation = MediaQuery.of(context).orientation;
        _previousOrientation = currentOrientation;
        _loadPositions(currentOrientation);
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final currentOrientation = MediaQuery.of(context).orientation;
    if (_previousOrientation == null ||
        _previousOrientation != currentOrientation) {
      _previousOrientation = currentOrientation;
      _loadPositions(currentOrientation);
    }
  }

  @override
  void dispose() {
    _trySaveCollapsedPos();
    _savePanelPos();
    super.dispose();
  }

  String _getCollapsedPosKey(Orientation ori) {
    final strOri = ori == Orientation.landscape ? 'l' : 'p';
    return 'kht-$strOri-pos';
  }

  String _getPanelPosKey(Orientation ori) {
    final strOri = ori == Orientation.landscape ? 'l' : 'p';
    return 'kht-panel-$strOri-pos';
  }

  static Offset? _loadOffset(String s) {
    if (s.isEmpty) return null;
    try {
      final parts = s.split(',');
      if (parts.length == 2) {
        return Offset(double.parse(parts[0]), double.parse(parts[1]));
      }
      final m = jsonDecode(s);
      return Offset((m['x'] as num).toDouble(), (m['y'] as num).toDouble());
    } catch (_) {
      return null;
    }
  }

  void _loadPositions(Orientation ori) {
    final cs = bind.getLocalFlutterOption(k: _getCollapsedPosKey(ori));
    final cp = _loadOffset(cs);
    if (cp != null) {
      _collapsedPos = cp;
      _preSavedCollapsedPos = cp;
      _isCollapsedPosInit = true;
    } else {
      final size = MediaQuery.of(context).size;
      _collapsedPos = Offset(max(0.0, size.width - 64 - 10), 10);
      _isCollapsedPosInit = true;
    }

    final ps = bind.getLocalFlutterOption(k: _getPanelPosKey(ori));
    _panelPos = _loadOffset(ps);
    setState(() {});
  }

  void _trySaveCollapsedPos() {
    if (_previousOrientation == null) return;
    if ((_collapsedPos - _preSavedCollapsedPos).distanceSquared < 0.1) return;
    bind.setLocalFlutterOption(
      k: _getCollapsedPosKey(_previousOrientation!),
      v: '${_collapsedPos.dx},${_collapsedPos.dy}',
    );
    _preSavedCollapsedPos = _collapsedPos;
  }

  void _savePanelPos() {
    if (_previousOrientation == null || _panelPos == null) return;
    bind.setLocalFlutterOption(
      k: _getPanelPosKey(_previousOrientation!),
      v: '${_panelPos!.dx},${_panelPos!.dy}',
    );
  }

  InputModel get inputModel => gFFI.inputModel;

  void _sendWinShiftArrow(bool left) {
    final oldWin = inputModel.command;
    final oldShift = inputModel.shift;
    inputModel.command = true;
    inputModel.shift = true;
    inputModel.inputKey(left ? 'VK_LEFT' : 'VK_RIGHT');
    inputModel.command = oldWin;
    inputModel.shift = oldShift;
  }

  Widget _moveToScreenIcon(bool left) {
    return Stack(
      alignment: Alignment.center,
      children: [
        const Icon(Icons.web_asset, size: 18, color: Colors.white70),
        Positioned(
          left: left ? 1 : null,
          right: left ? null : 1,
          child: Icon(
            left ? Icons.arrow_back_ios : Icons.arrow_forward_ios,
            size: 10,
            color: Colors.white,
          ),
        ),
      ],
    );
  }

  Widget _comboKeyChild(IconData icon, String sub) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: Colors.white),
        Text(
          sub,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 8,
            height: 1.0,
          ),
        ),
      ],
    );
  }

  Widget _buildKeycap({
    required double width,
    required double height,
    String? label,
    IconData? icon,
    Widget? customChild,
    required VoidCallback onTap,
    bool active = false,
    bool isDragHandle = false,
    Offset curPanelPos = Offset.zero,
    Size screenSize = Size.zero,
    double panelW = 0,
    double panelH = 0,
    String? tooltip,
  }) {
    final itemBody = Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: active ? const Color(0xFF1976D2) : const Color(0x38FFFFFF),
        borderRadius: BorderRadius.circular(4.0),
        border: Border.all(
          color: active ? Colors.lightBlueAccent : Colors.white24,
          width: 0.5,
        ),
      ),
      child: Center(
        child: customChild ??
            (icon != null
                ? Icon(icon, size: 17, color: Colors.white)
                : Text(
                    translate(label ?? ''),
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: (label?.length ?? 0) > 3 ? 10 : 12,
                      fontWeight: FontWeight.w600,
                    ),
                  )),
      ),
    );

    Widget result;
    if (isDragHandle) {
      result = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          _panelDragStartFinger = event.position;
          _panelDragStartPos = curPanelPos;
          _isPanelDragging = false;
        },
        onPointerMove: (event) {
          final delta = event.position - _panelDragStartFinger;
          if (!_isPanelDragging && delta.distance > 4.0) {
            _isPanelDragging = true;
          }
          if (_isPanelDragging) {
            final newPos = Offset(
              (_panelDragStartPos.dx + delta.dx)
                  .clamp(0.0, max(0.0, screenSize.width - panelW)),
              (_panelDragStartPos.dy + delta.dy)
                  .clamp(0.0, max(0.0, screenSize.height - panelH)),
            );
            setState(() {
              _panelPos = newPos;
            });
          }
        },
        onPointerUp: (event) {
          if (_isPanelDragging) {
            _savePanelPos();
            _isPanelDragging = false;
          } else {
            onTap();
          }
        },
        onPointerCancel: (_) {
          if (_isPanelDragging) _savePanelPos();
          _isPanelDragging = false;
        },
        child: itemBody,
      );
    } else {
      result = Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(4.0),
          onTap: onTap,
          child: itemBody,
        ),
      );
    }

    if (tooltip != null && tooltip.isNotEmpty) {
      return Tooltip(message: tooltip, child: result);
    }
    return result;
  }

  void _updateRect() {
    RenderObject? renderObject = _key.currentContext?.findRenderObject();
    if (renderObject is RenderBox && renderObject.hasSize) {
      final size = renderObject.size;
      Offset pos = renderObject.localToGlobal(Offset.zero);
      gFFI.cursorModel.keyHelpToolsVisibilityChanged(
        Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height),
        widget.keyboardIsVisible,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.embedded && _collapsed) {
      gFFI.cursorModel
          .keyHelpToolsVisibilityChanged(null, widget.keyboardIsVisible);
      return const SizedBox.shrink();
    }

    final size = MediaQuery.of(context).size;
    final isMac = gFFI.ffiModel.pi.platform == kPeerPlatformMacOS;
    final ctrlLabel = isMac ? 'Cmd' : 'Ctrl';

    const gap = 2.0;
    final isNarrow = size.width < (14 * 36.0 + 13 * gap + 24.0);
    final cols = isNarrow ? 7 : 14;
    final itemW = isNarrow
        ? ((min(size.width - 20.0, 420.0) - (cols - 1) * gap) / cols)
            .clamp(34.0, 48.0)
        : 36.0;
    const itemH = 34.0;
    final totalGridW = cols * itemW + (cols - 1) * gap;
    final rowsCount = isNarrow ? 4 : 2;
    final fnRowsCount = _fn ? 2 : 0;
    final ctrlRowsCount = inputModel.ctrl ? 3 : 0;
    final totalRows = rowsCount + fnRowsCount + ctrlRowsCount;
    final totalGridH = totalRows * itemH + (totalRows - 1) * gap;
    final totalPanelW = totalGridW + 12.0;
    final totalPanelH = totalGridH + 24.0;

    final defaultPos = Offset(
      max(0.0, (size.width - totalPanelW) / 2),
      max(0.0, size.height - totalPanelH - 65.0),
    );
    final curPos = _panelPos != null
        ? Offset(
            _panelPos!.dx.clamp(0.0, max(0.0, size.width - totalPanelW)),
            _panelPos!.dy.clamp(0.0, max(0.0, size.height - totalPanelH)),
          )
        : defaultPos;

    // Helper to build keycap passing dimensions and panel info
    Widget k({
      String? label,
      IconData? icon,
      Widget? customChild,
      required VoidCallback onTap,
      bool active = false,
      bool isDragHandle = false,
      String? tooltip,
    }) {
      return _buildKeycap(
        width: itemW,
        height: itemH,
        label: label,
        icon: icon,
        customChild: customChild,
        onTap: onTap,
        active: active,
        isDragHandle: isDragHandle,
        curPanelPos: curPos,
        screenSize: size,
        panelW: totalPanelW,
        panelH: totalPanelH,
        tooltip: tooltip,
      );
    }

    // Key definitions
    final kEsc = k(label: 'Esc', onTap: () => inputModel.inputKey('VK_ESCAPE'));
    final kHome = k(
        icon: Icons.first_page,
        tooltip: 'Home',
        onTap: () => inputModel.inputKey('VK_HOME'));
    final kUp = k(
        icon: Icons.arrow_upward,
        tooltip: 'Up',
        onTap: () => inputModel.inputKey('VK_UP'));
    final kEnd = k(
        icon: Icons.last_page,
        tooltip: 'End',
        onTap: () => inputModel.inputKey('VK_END'));
    final kCtrlS = k(
        customChild: _comboKeyChild(Icons.save_outlined, '$ctrlLabel+S'),
        tooltip: '$ctrlLabel+S',
        onTap: () => sendPrompt(isMac, 'VK_S'));
    final kCtrlC = k(
        customChild: _comboKeyChild(Icons.copy_all, '$ctrlLabel+C'),
        tooltip: '$ctrlLabel+C',
        onTap: () => sendPrompt(isMac, 'VK_C'));
    final kCtrlX = k(
        customChild: _comboKeyChild(Icons.content_cut, '$ctrlLabel+X'),
        tooltip: '$ctrlLabel+X',
        onTap: () => sendPrompt(isMac, 'VK_X'));

    final kTab = k(
        icon: Icons.keyboard_tab,
        tooltip: 'Tab',
        onTap: () => inputModel.inputKey('VK_TAB'));
    final kLeft = k(
        icon: Icons.arrow_back,
        tooltip: 'Left',
        onTap: () => inputModel.inputKey('VK_LEFT'));
    final kDown = k(
        icon: Icons.arrow_downward,
        tooltip: 'Down',
        onTap: () => inputModel.inputKey('VK_DOWN'));
    final kRight = k(
        icon: Icons.arrow_forward,
        tooltip: 'Right',
        onTap: () => inputModel.inputKey('VK_RIGHT'));
    final kEnter = k(
        icon: Icons.keyboard_return,
        tooltip: 'Enter',
        onTap: () => inputModel.inputKey('VK_ENTER'));
    final kCtrlEnter = k(
        customChild: _comboKeyChild(Icons.keyboard_return, '^Enter'),
        tooltip: '$ctrlLabel+Enter',
        onTap: () => sendPrompt(isMac, 'VK_ENTER'));
    final kCtrlV = k(
        customChild: _comboKeyChild(Icons.content_paste, '$ctrlLabel+V'),
        tooltip: '$ctrlLabel+V',
        onTap: () => sendPrompt(isMac, 'VK_V'));

    final kPgUp = k(
        icon: Icons.keyboard_double_arrow_up,
        tooltip: 'Page up',
        onTap: () => inputModel.inputKey('VK_PRIOR'));
    final kAlt = k(
        label: 'Alt',
        active: inputModel.alt,
        onTap: () => setState(() => inputModel.alt = !inputModel.alt));
    final kShift = k(
        label: 'Shift',
        active: inputModel.shift,
        onTap: () => setState(() => inputModel.shift = !inputModel.shift));
    final kIns = k(
        label: 'Ins',
        tooltip: 'Insert',
        onTap: () => inputModel.inputKey('VK_INSERT'));
    final kDel = k(
        icon: Icons.delete_outline,
        tooltip: 'Delete',
        onTap: () => inputModel.inputKey('VK_DELETE'));
    final kPrint = k(
        customChild: _comboKeyChild(Icons.camera_alt_outlined, 'Print'),
        tooltip: 'PrintScreen',
        onTap: () => inputModel.inputKey('VK_SNAPSHOT'));

    final kPgDn = k(
        icon: Icons.keyboard_double_arrow_down,
        tooltip: 'Page down',
        onTap: () => inputModel.inputKey('VK_NEXT'));
    final kCtrl = k(
        label: 'Ctrl',
        active: inputModel.ctrl,
        onTap: () => setState(() => inputModel.ctrl = !inputModel.ctrl));
    final kWin = k(
        icon: Icons.window,
        active: inputModel.command,
        tooltip: 'Win',
        onTap: () => setState(() => inputModel.command = !inputModel.command));
    final kFn = k(
        label: 'Fn',
        active: _fn,
        tooltip: 'Fn (F1-F12)',
        onTap: () => setState(() {
              _fn = !_fn;
              widget.onExpandToggle?.call(_fn);
            }));
    final kBack = k(
        icon: Icons.backspace_outlined,
        tooltip: 'Backspace',
        onTap: () => inputModel.inputKey('VK_BACK'));

    final kMoveScreenLeft = k(
      customChild: _moveToScreenIcon(true),
      tooltip: 'Win + Shift + Left',
      onTap: () => _sendWinShiftArrow(true),
    );
    final kMoveScreenRight = k(
      customChild: _moveToScreenIcon(false),
      tooltip: 'Win + Shift + Right',
      onTap: () => _sendWinShiftArrow(false),
    );

    final kHide = k(
      icon: Icons.keyboard_hide,
      tooltip: 'Hide (Drag to move)',
      isDragHandle: true,
      onTap: () {
        setState(() {
          _collapsed = true;
          widget.onCollapseToggle?.call(true);
          bind.mainSetLocalOption(key: 'key_help_tools_collapsed', value: 'Y');
        });
      },
    );

    final List<List<Widget>> gridRows;
    if (isNarrow) {
      gridRows = [
        [kEsc, kHome, kUp, kEnd, kCtrlS, kCtrlC, kCtrlX],
        [kTab, kLeft, kDown, kRight, kEnter, kCtrlEnter, kCtrlV],
        [kPgUp, kAlt, kShift, kIns, kDel, kPrint, kMoveScreenLeft],
        [kPgDn, kCtrl, kWin, kFn, kBack, kMoveScreenRight, kHide],
      ];
    } else {
      gridRows = [
        [
          kEsc,
          kHome,
          kUp,
          kEnd,
          kCtrlS,
          kCtrlC,
          kCtrlX,
          kPgUp,
          kAlt,
          kShift,
          kIns,
          kDel,
          kPrint,
          kMoveScreenLeft
        ],
        [
          kTab,
          kLeft,
          kDown,
          kRight,
          kEnter,
          kCtrlEnter,
          kCtrlV,
          kPgDn,
          kCtrl,
          kWin,
          kFn,
          kBack,
          kMoveScreenRight,
          kHide
        ],
      ];
    }

    final fnKeys = <Widget>[
      for (var i = 1; i <= 12; ++i)
        k(label: 'F$i', onTap: () => inputModel.inputKey('VK_F$i')),
    ];

    final qwertyKeyW =
        isNarrow ? ((totalGridW - 9 * gap) / 10).clamp(24.0, itemW) : itemW;
    Widget qKey(String letter) {
      return _buildKeycap(
        width: qwertyKeyW,
        height: itemH,
        label: letter,
        onTap: () => inputModel.inputKey('VK_$letter'),
        curPanelPos: curPos,
        screenSize: size,
        panelW: totalPanelW,
        panelH: totalPanelH,
      );
    }

    const qwertyRow1 = ['Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P'];
    const qwertyRow2 = ['A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L'];
    const qwertyRow3 = ['Z', 'X', 'C', 'V', 'B', 'N', 'M'];

    Future.delayed(const Duration(milliseconds: 500), () {
      _updateRect();
    });

    final isHighRes = size.width > 2560;
    final panel = Container(
      key: _key,
      width: totalPanelW,
      decoration: BoxDecoration(
        color: (isHighRes || widget.embedded)
            ? Colors.transparent
            : const Color(0xE61E1E26),
        borderRadius: BorderRadius.circular(8.0),
        border: Border.all(color: Colors.white24, width: 0.8),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 10.0,
            offset: Offset(0, 3),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 5.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!widget.embedded)
            Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (event) {
                _panelDragStartFinger = event.position;
                _panelDragStartPos = curPos;
                _isPanelDragging = false;
              },
              onPointerMove: (event) {
                final delta = event.position - _panelDragStartFinger;
                if (!_isPanelDragging && delta.distance > 4.0) {
                  _isPanelDragging = true;
                }
                if (_isPanelDragging) {
                  final newPos = Offset(
                    (_panelDragStartPos.dx + delta.dx)
                        .clamp(0.0, max(0.0, size.width - totalPanelW)),
                    (_panelDragStartPos.dy + delta.dy)
                        .clamp(0.0, max(0.0, size.height - totalPanelH)),
                  );
                  setState(() {
                    _panelPos = newPos;
                  });
                }
              },
              onPointerUp: (event) {
                if (_isPanelDragging) {
                  _savePanelPos();
                  _isPanelDragging = false;
                }
              },
              onPointerCancel: (_) {
                if (_isPanelDragging) _savePanelPos();
                _isPanelDragging = false;
              },
              child: Container(
                width: double.infinity,
                height: 10.0,
                alignment: Alignment.center,
                child: Container(
                  width: 32.0,
                  height: 3.0,
                  decoration: BoxDecoration(
                    color: Colors.white38,
                    borderRadius: BorderRadius.circular(2.0),
                  ),
                ),
              ),
            ),
          if (!widget.embedded) const SizedBox(height: 3.0),
          for (var r = 0; r < gridRows.length; r++) ...[
            if (r > 0) const SizedBox(height: gap),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var c = 0; c < gridRows[r].length; c++) ...[
                  if (c > 0) const SizedBox(width: gap),
                  gridRows[r][c],
                ],
              ],
            ),
          ],
          if (inputModel.ctrl) ...[
            const SizedBox(height: gap),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < qwertyRow1.length; i++) ...[
                  if (i > 0) const SizedBox(width: gap),
                  qKey(qwertyRow1[i]),
                ],
              ],
            ),
            const SizedBox(height: gap),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < qwertyRow2.length; i++) ...[
                  if (i > 0) const SizedBox(width: gap),
                  qKey(qwertyRow2[i]),
                ],
              ],
            ),
            const SizedBox(height: gap),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < qwertyRow3.length; i++) ...[
                  if (i > 0) const SizedBox(width: gap),
                  qKey(qwertyRow3[i]),
                ],
              ],
            ),
          ],
          if (_fn) ...[
            const SizedBox(height: gap),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < 6; i++) ...[
                  if (i > 0) const SizedBox(width: gap),
                  fnKeys[i],
                ],
              ],
            ),
            const SizedBox(height: gap),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 6; i < 12; i++) ...[
                  if (i > 6) const SizedBox(width: gap),
                  fnKeys[i],
                ],
              ],
            ),
          ],
        ],
      ),
    );

    if (widget.embedded) return panel;

    return Positioned(
      left: curPos.dx,
      top: curPos.dy,
      child: panel,
    );
  }
}

class ImagePaint extends StatelessWidget {
  final FfiModel ffiModel;
  ImagePaint({Key? key, required this.ffiModel}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<ImageModel>(context);
    final c = Provider.of<CanvasModel>(context);
    var s = c.scale;
    if (s <= 0 || s.isNaN || s.isInfinite) {
      s = 1.0;
    }
    if (ffiModel.isPeerLinux) {
      final displays = ffiModel.pi.getCurDisplays();
      if (displays.isNotEmpty && displays[0].scale > 0) {
        s = s / displays[0].scale;
      }
    }
    final adjust = c.getAdjustY();
    final applyCrop = c.isSingleAppMode && !c.isSingleAppTempFullScreen;
    return Obx(() {
      final rdp = RdpManager.instance;
      final texId = rdp.textureId.value;
      if (rdp.isActive.value && texId != null) {
        final w = rdp.desktopWidth.value.toDouble();
        final h = rdp.desktopHeight.value.toDouble();
        final drawW = (w * s).clamp(1.0, 16384.0);
        final drawH = (h * s).clamp(1.0, 16384.0);
        return Container(
          color: Colors.black,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: c.x,
                top: c.y + adjust,
                width: drawW,
                height: drawH,
                child: ColoredBox(
                  color: Colors.black,
                  child: Texture(
                    textureId: texId,
                    filterQuality: FilterQuality.low,
                  ),
                ),
              ),
            ],
          ),
        );
      }
      return CustomPaint(
        painter: ImagePainter(
          image: m.image,
          x: c.x / s,
          y: (c.y + adjust) / s,
          scale: s,
          cropLeft: applyCrop ? c.appCropLeft : 0,
          cropTop: applyCrop ? c.appCropTop : 0,
          cropRight: applyCrop ? c.appCropRight : 0,
          cropBottom: applyCrop ? c.appCropBottom : 0,
        ),
      );
    });
  }
}

class CursorPaint extends StatelessWidget {
  late final String id;
  CursorPaint(this.id);

  @override
  Widget build(BuildContext context) {
    final m = Provider.of<CursorModel>(context);
    if (RdpManager.instance.isActive.value && m.isRdpCursorHidden) {
      return const Offstage();
    }
    final c = Provider.of<CanvasModel>(context);
    final ffiModel = Provider.of<FfiModel>(context);
    final s = c.scale;
    double hotx = m.hotx;
    double hoty = m.hoty;
    var image = m.image;
    if (image == null) {
      if (preDefaultCursor.image != null) {
        image = preDefaultCursor.image;
        hotx = preDefaultCursor.image!.width / 2;
        hoty = preDefaultCursor.image!.height / 2;
      }
    }
    if (preForbiddenCursor.image != null &&
        !ffiModel.viewOnly &&
        !ffiModel.keyboard &&
        !ShowRemoteCursorState.find(id).value) {
      image = preForbiddenCursor.image;
      hotx = preForbiddenCursor.image!.width / 2;
      hoty = preForbiddenCursor.image!.height / 2;
    }
    if (image == null) {
      return Offstage();
    }

    final minSize = 12.0;
    double mins =
        minSize / (image.width > image.height ? image.width : image.height);
    double factor = 1.0;
    if (s < mins) {
      factor = s / mins;
    }
    final s2 = s < mins ? mins : s;
    final adjust = c.getAdjustY();
    return CustomPaint(
      painter: ImagePainter(
          image: image,
          x: (m.x - hotx) * factor + c.x / s2,
          y: (m.y - hoty) * factor + (c.y + adjust) / s2,
          scale: s2),
    );
  }
}

void showOptions(
    BuildContext context, String id, OverlayDialogManager dialogManager) async {
  final isZh = localeName.startsWith('zh');
  _autoPopupKeyboardOnText.value =
      bind.mainGetLocalOption(key: 'auto_popup_keyboard_on_text') == 'true';
  _keyboardPopupMode.value =
      bind.mainGetLocalOption(key: 'keyboard_popup_mode');
  if (_keyboardPopupMode.value.isEmpty) {
    _keyboardPopupMode.value = 'tap';
  }
  _keyboardCursorMargin.value = (double.tryParse(
              bind.mainGetLocalOption(key: 'keyboard_cursor_margin')) ??
          40.0)
      .clamp(40.0, 240.0)
      .toDouble();
  _keyboardDismissMode.value =
      bind.mainGetLocalOption(key: 'keyboard_dismiss_mode');
  if (_keyboardDismissMode.value.isEmpty) {
    _keyboardDismissMode.value = 'any';
  }
  _keyboardPopupDelayMs.value =
      (int.tryParse(bind.mainGetLocalOption(key: 'keyboard_popup_delay_ms')) ??
          200);
  var displays = <Widget>[];
  final pi = gFFI.ffiModel.pi;
  if (RdpManager.instance.isActive.value) {
    final rdp = RdpManager.instance;
    final p = rdp.activeProfile.value;
    final gfxLabel = switch (p?.graphicsMode ?? 0) {
      1 => isZh ? '文字锐利 (RFX)' : 'RFX Sharp',
      2 => isZh ? '流畅视频 (H.264)' : 'H.264 Video',
      3 => isZh ? '传统兼容 (GDI)' : 'Legacy GDI',
      _ => isZh ? '智能混合 (AVC444)' : 'AVC444 Hybrid',
    };
    final transportLabel = p == null
        ? 'RDP'
        : (p.useAviTunnel
            ? (p.useDnsTxt ? 'AVI 伪装通道 + DNS TXT' : 'AVI 伪装通道')
            : (p.useDnsTxt ? '直连 + DNS TXT' : 'TCP 直连'));
    final targetAddr = p == null
        ? id
        : (p.useDnsTxt ? p.host : '${p.host}:${p.port}');
    displays.add(
      Obx(() => Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 4, bottom: 4),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.primary.withOpacity(0.08),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: Theme.of(context).colorScheme.primary.withOpacity(0.25),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.desktop_windows,
                        size: 16,
                        color: Theme.of(context).colorScheme.primary),
                    const SizedBox(width: 6),
                    Text(
                      isZh ? 'RDP 连接信息' : 'RDP Connection Info',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: Colors.green.withOpacity(0.16),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        transportLabel,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Colors.green.shade700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '${isZh ? '地址' : 'Host'}: $targetAddr',
                  style: const TextStyle(fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  '${isZh ? '分辨率' : 'Resolution'}: ${rdp.desktopWidth.value} × ${rdp.desktopHeight.value}  •  DPI ${p?.dpiScale ?? 200}%',
                  style: const TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 2),
                Text(
                  '${isZh ? '图像' : 'Graphics'}: $gfxLabel  •  ${isZh ? '麦克风' : 'Mic'}: ${(p?.enableMic ?? false) ? (isZh ? '已开启' : 'On') : (isZh ? '关闭' : 'Off')}',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
          )),
    );
  } else {
    final image = gFFI.ffiModel.getConnectionImageText();
    if (image != null) {
      displays.add(Padding(padding: const EdgeInsets.only(top: 8), child: image));
    }
  }
  if (pi.displays.length > 1 && pi.currentDisplay != kAllDisplayValue) {
    final cur = pi.currentDisplay;
    final children = <Widget>[];
    final isDarkTheme = MyTheme.currentThemeMode() == ThemeMode.dark;
    final numColorSelected = Colors.white;
    final numColorUnselected = isDarkTheme ? Colors.grey : Colors.black87;
    // We can't use `Theme.of(context).primaryColor` here, the color is:
    // - light theme: 0xff2196f3 (Colors.blue)
    // - dark theme: 0xff212121 (the canvas color?)
    final numBgSelected =
        Theme.of(context).colorScheme.primary.withOpacity(0.6);
    for (var i = 0; i < pi.displays.length; ++i) {
      children.add(InkWell(
          onTap: () {
            if (i == cur) return;
            openMonitorInTheSameTab(i, gFFI, pi);
            gFFI.dialogManager.dismissAll();
          },
          child: Ink(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  border: Border.all(color: Theme.of(context).hintColor),
                  borderRadius: BorderRadius.circular(2),
                  color: i == cur ? numBgSelected : null),
              child: Center(
                  child: Text((i + 1).toString(),
                      style: TextStyle(
                          color:
                              i == cur ? numColorSelected : numColorUnselected,
                          fontWeight: FontWeight.bold))))));
    }
    displays.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          children: children,
        )));
  }
  if (displays.isNotEmpty) {
    displays.add(const Divider(color: MyTheme.border));
  }

  List<TRadioMenu<String>> viewStyleRadios =
      await toolbarViewStyle(context, id, gFFI);
  List<TRadioMenu<String>> imageQualityRadios =
      await toolbarImageQuality(context, id, gFFI);
  List<TRadioMenu<String>> codecRadios = await toolbarCodec(context, id, gFFI);
  List<TToggleMenu> cursorToggles = await toolbarCursor(context, id, gFFI);
  List<TToggleMenu> displayToggles =
      await toolbarDisplayToggle(context, id, gFFI);
  displayToggles.add(TToggleMenu(
    child: Text(isZh ? '底部显示程序列表栏' : 'Bottom App List Bar'),
    value: gFFI.ffiModel.showBottomAppDock.value,
    onChanged: (v) {
      gFFI.ffiModel.toggleBottomAppDock();
      if (gFFI.ffiModel.showBottomAppDock.value) {
        bind.sessionPeerOption(
          sessionId: gFFI.sessionId,
          name: 'get_window_list',
          value: '',
        );
      }
    },
  ));

  List<TToggleMenu> privacyModeList = [];
  // privacy mode
  final privacyModeState = PrivacyModeState.find(id);
  if ((gFFI.ffiModel.pi.features.privacyMode && gFFI.ffiModel.keyboard) ||
      privacyModeState.isNotEmpty) {
    privacyModeList = toolbarPrivacyMode(privacyModeState, context, id, gFFI);
    if (privacyModeList.length == 1) {
      displayToggles.add(privacyModeList[0]);
    }
  }

  dialogManager.show((setState, close, context) {
    final isRdpActive = RdpManager.instance.isActive.value;
    final resolution = getResolutionMenu(context, gFFI, id);
    final phonePortraitMenu = isRdpActive
        ? null
        : getPhonePortraitVirtualDisplayMenu(context, gFFI, id);
    final virtualDisplayMenu =
        isRdpActive ? null : getVirtualDisplayMenu(gFFI, id);

    var viewStyle = (isRdpActive
            ? RdpManager.instance.viewStyle.value
            : (viewStyleRadios.isNotEmpty ? viewStyleRadios[0].groupValue : ''))
        .obs;
    var imageQuality =
        (imageQualityRadios.isNotEmpty ? imageQualityRadios[0].groupValue : '')
            .obs;
    var codec = (codecRadios.isNotEmpty ? codecRadios[0].groupValue : '').obs;
    final isI444Enabled = (bind.sessionGetToggleOptionSync(
                sessionId: gFFI.sessionId, arg: 'i444') ||
            bind.mainGetPeerOptionSync(id: id, key: 'i444') == 'Y')
        .obs;

    TRadioMenu<String>? findRadio(List<TRadioMenu<String>> list, String val) {
      for (final e in list) {
        if (e.value == val) return e;
      }
      return null;
    }

    Widget buildSegmentButton({
      required String text,
      required bool selected,
      bool enabled = true,
      required VoidCallback onTap,
    }) {
      final isDarkTheme = MyTheme.currentThemeMode() == ThemeMode.dark;
      final primary = Theme.of(context).colorScheme.primary;
      final numColorSelected = Colors.white;
      final numColorUnselected = isDarkTheme ? Colors.white70 : Colors.black87;
      final numColorDisabled = isDarkTheme ? Colors.white24 : Colors.black26;

      final numBgSelected = primary.withOpacity(0.85);
      final numBgUnselected = isDarkTheme
          ? Colors.white.withOpacity(0.06)
          : Colors.black.withOpacity(0.04);

      return InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(4),
        child: Ink(
          height: 34,
          decoration: BoxDecoration(
            border: Border.all(
              color: selected
                  ? primary
                  : Theme.of(context).dividerColor.withOpacity(0.3),
            ),
            borderRadius: BorderRadius.circular(4),
            color: selected ? numBgSelected : numBgUnselected,
          ),
          child: Center(
            child: Text(
              text,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                color: !enabled
                    ? numColorDisabled
                    : (selected ? numColorSelected : numColorUnselected),
                fontWeight: selected ? FontWeight.bold : FontWeight.normal,
              ),
            ),
          ),
        ),
      );
    }

    Widget buildSectionTitle(String title) {
      return Align(
        alignment: Alignment.centerLeft,
        child: Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 4),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).hintColor,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      );
    }

    final scaleButtons = [
      buildSectionTitle(translate('Scale')),
      Obx(() => Row(
            children: [
              Expanded(
                child: buildSegmentButton(
                  text: translate('Original'),
                  selected: viewStyle.value == kRemoteViewStyleOriginal,
                  onTap: () {
                    viewStyle.value = kRemoteViewStyleOriginal;
                    if (isRdpActive) {
                      RdpManager.instance.viewStyle.value =
                          kRemoteViewStyleOriginal;
                      gFFI.canvasModel.updateViewStyle(force: true);
                      return;
                    }
                    final r =
                        findRadio(viewStyleRadios, kRemoteViewStyleOriginal);
                    r?.onChanged?.call(kRemoteViewStyleOriginal);
                    bind.mainSetPeerOptionSync(
                        id: id,
                        key: 'view_style',
                        value: kRemoteViewStyleOriginal);
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Adaptive'),
                  selected: viewStyle.value == kRemoteViewStyleAdaptive,
                  onTap: () {
                    viewStyle.value = kRemoteViewStyleAdaptive;
                    if (isRdpActive) {
                      RdpManager.instance.viewStyle.value =
                          kRemoteViewStyleAdaptive;
                      gFFI.canvasModel.updateViewStyle(force: true);
                      return;
                    }
                    final r =
                        findRadio(viewStyleRadios, kRemoteViewStyleAdaptive);
                    r?.onChanged?.call(kRemoteViewStyleAdaptive);
                    bind.mainSetPeerOptionSync(
                        id: id,
                        key: 'view_style',
                        value: kRemoteViewStyleAdaptive);
                  },
                ),
              ),
              if (!isRdpActive) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: buildSegmentButton(
                    text: translate('Custom'),
                    selected: viewStyle.value == kRemoteViewStyleCustom,
                    onTap: () {
                      final r =
                          findRadio(viewStyleRadios, kRemoteViewStyleCustom);
                      r?.onChanged?.call(kRemoteViewStyleCustom);
                      viewStyle.value = kRemoteViewStyleCustom;
                      bind.mainSetPeerOptionSync(
                          id: id,
                          key: 'view_style',
                          value: kRemoteViewStyleCustom);
                    },
                  ),
                ),
              ],
            ],
          )),
      Obx(() => viewStyle.value == kRemoteViewStyleCustom
          ? MobileCustomScaleControls(ffi: gFFI)
          : const SizedBox.shrink()),
    ];

    final qualityButtons = [
      buildSectionTitle(translate('Image Quality')),
      Obx(() => Row(
            children: [
              Expanded(
                child: buildSegmentButton(
                  text: translate('Quality'),
                  selected: imageQuality.value == kRemoteImageQualityBest,
                  onTap: () {
                    final r =
                        findRadio(imageQualityRadios, kRemoteImageQualityBest);
                    r?.onChanged?.call(kRemoteImageQualityBest);
                    imageQuality.value = kRemoteImageQualityBest;
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Balanced'),
                  selected: imageQuality.value == kRemoteImageQualityBalanced,
                  onTap: () {
                    final r = findRadio(
                        imageQualityRadios, kRemoteImageQualityBalanced);
                    r?.onChanged?.call(kRemoteImageQualityBalanced);
                    imageQuality.value = kRemoteImageQualityBalanced;
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Speed'),
                  selected: imageQuality.value == kRemoteImageQualityLow,
                  onTap: () {
                    final r =
                        findRadio(imageQualityRadios, kRemoteImageQualityLow);
                    r?.onChanged?.call(kRemoteImageQualityLow);
                    imageQuality.value = kRemoteImageQualityLow;
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Custom'),
                  selected: imageQuality.value == kRemoteImageQualityCustom,
                  onTap: () {
                    final r = findRadio(
                        imageQualityRadios, kRemoteImageQualityCustom);
                    r?.onChanged?.call(kRemoteImageQualityCustom);
                    imageQuality.value = kRemoteImageQualityCustom;
                  },
                ),
              ),
            ],
          )),
    ];

    Widget buildCodecBtn(String label, String val) {
      final r = findRadio(codecRadios, val);
      final enabled = r != null && r.onChanged != null;
      return buildSegmentButton(
        text: label,
        selected: codec.value == val,
        enabled: enabled,
        onTap: () async {
          if (enabled) {
            if (val == 'h264' || val == 'h265' || val == 'auto') {
              if (isI444Enabled.value) {
                isI444Enabled.value = false;
                await bind.sessionPeerOption(
                    sessionId: gFFI.sessionId, name: 'i444', value: '');
                bind.mainSetPeerOptionSync(id: id, key: 'i444', value: '');
              }
            }
            r.onChanged?.call(val);
            codec.value = val;
          }
        },
      );
    }

    final savedPeerFps = bind.mainGetPeerOptionSync(id: id, key: 'custom-fps');
    final currentFps = (savedPeerFps.isNotEmpty ? savedPeerFps : '60').obs;

    final fpsButtons = [
      buildSectionTitle(
          localeName.startsWith('zh') ? '帧率 (FPS)' : 'Framerate (FPS)'),
      Obx(() => Row(
            children: [
              Expanded(
                child: buildSegmentButton(
                  text: '30 FPS',
                  selected: currentFps.value == '30',
                  onTap: () async {
                    currentFps.value = '30';
                    await bind.sessionSetCustomFps(
                        sessionId: gFFI.sessionId, fps: 30);
                    bind.mainSetPeerOptionSync(
                        id: id, key: 'custom-fps', value: '30');
                    BotToast.showText(text: '30 FPS');
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: '60 FPS',
                  selected:
                      currentFps.value == '60' || currentFps.value.isEmpty,
                  onTap: () async {
                    currentFps.value = '60';
                    await bind.sessionSetCustomFps(
                        sessionId: gFFI.sessionId, fps: 60);
                    bind.mainSetPeerOptionSync(
                        id: id, key: 'custom-fps', value: '60');
                    BotToast.showText(text: '60 FPS');
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: '120 FPS',
                  selected: currentFps.value == '120',
                  onTap: () async {
                    currentFps.value = '120';
                    await bind.sessionSetCustomFps(
                        sessionId: gFFI.sessionId, fps: 120);
                    bind.mainSetPeerOptionSync(
                        id: id, key: 'custom-fps', value: '120');
                    BotToast.showText(text: '120 FPS');
                  },
                ),
              ),
            ],
          )),
    ];
    final rH264 = findRadio(codecRadios, 'h264');
    final rH265 = findRadio(codecRadios, 'h265');
    final colorModeButtons = [
      buildSectionTitle(
          localeName.startsWith('zh') ? '色彩与延时模式' : 'Display Mode & Latency'),
      Obx(() {
        final is444 = isI444Enabled.value;
        return Row(
          children: [
            Expanded(
              child: buildSegmentButton(
                text: localeName.startsWith('zh')
                    ? '⚡ 低延时 (4:2:0 硬解)'
                    : '⚡ Low Latency (4:2:0)',
                selected: !is444,
                onTap: () async {
                  isI444Enabled.value = false;
                  await bind.sessionPeerOption(
                      sessionId: gFFI.sessionId, name: 'i444', value: '');
                  bind.mainSetPeerOptionSync(id: id, key: 'i444', value: '');
                  await bind.sessionPeerOption(
                      sessionId: gFFI.sessionId,
                      name: 'codec-preference',
                      value: 'auto');
                  bind.mainSetPeerOptionSync(
                      id: id, key: 'codec-preference', value: 'auto');
                  final r = findRadio(codecRadios, 'auto');
                  r?.onChanged?.call('auto');
                  codec.value = 'auto';
                  bind.sessionChangePreferCodec(sessionId: gFFI.sessionId);
                  BotToast.showText(
                    text: localeName.startsWith('zh')
                        ? '已开启低延时硬解模式 (H.264/H.265)'
                        : 'Switched to Low Latency (H.264/H.265 HW decode)',
                  );
                },
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: buildSegmentButton(
                text: localeName.startsWith('zh')
                    ? '🎨 真彩 (VP9 4:4:4)'
                    : '🎨 True Color (VP9 4:4:4)',
                selected: is444,
                onTap: () async {
                  isI444Enabled.value = true;
                  await bind.sessionPeerOption(
                      sessionId: gFFI.sessionId, name: 'i444', value: 'Y');
                  bind.mainSetPeerOptionSync(id: id, key: 'i444', value: 'Y');
                  await bind.sessionPeerOption(
                      sessionId: gFFI.sessionId,
                      name: 'codec-preference',
                      value: 'vp9');
                  bind.mainSetPeerOptionSync(
                      id: id, key: 'codec-preference', value: 'vp9');
                  final r = findRadio(codecRadios, 'vp9');
                  r?.onChanged?.call('vp9');
                  codec.value = 'vp9';
                  bind.sessionChangePreferCodec(sessionId: gFFI.sessionId);
                  BotToast.showText(
                    text: localeName.startsWith('zh')
                        ? '已开启真彩模式 (VP9 4:4:4 软解，色彩无损)'
                        : 'Switched to True Color (VP9 4:4:4)',
                  );
                },
              ),
            ),
          ],
        );
      }),
    ];

    final codecButtons = [
      buildSectionTitle(translate('Codec')),
      Obx(() => Column(
            children: [
              Row(
                children: [
                  Expanded(child: buildCodecBtn(translate('Auto'), 'auto')),
                  const SizedBox(width: 6),
                  Expanded(child: buildCodecBtn('VP8', 'vp8')),
                  const SizedBox(width: 6),
                  Expanded(child: buildCodecBtn('VP9', 'vp9')),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(child: buildCodecBtn('AV1', 'av1')),
                  const SizedBox(width: 6),
                  Expanded(child: buildCodecBtn('H264', 'h264')),
                  const SizedBox(width: 6),
                  Expanded(child: buildCodecBtn('H265', 'h265')),
                ],
              ),
            ],
          )),
    ];

    final resolutionButtons = [
      buildSectionTitle(translate('Resolution')),
      Row(
        children: [
          Expanded(
            child: buildSegmentButton(
              text: translate('Resolution'),
              selected: false,
              enabled: resolution != null,
              onTap: () {
                close();
                resolution?.onPressed?.call();
              },
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: buildSegmentButton(
              text: translate('Fit Phone'),
              selected: false,
              enabled: phonePortraitMenu != null,
              onTap: () {
                close();
                phonePortraitMenu?.onPressed?.call();
              },
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: buildSegmentButton(
              text: translate('Virtual Display'),
              selected: false,
              enabled: virtualDisplayMenu != null,
              onTap: () {
                close();
                virtualDisplayMenu?.onPressed?.call();
              },
            ),
          ),
        ],
      ),
    ];

    final savedOrientation =
        bind.mainGetPeerOptionSync(id: id, key: 'custom-display-orientation');
    final currentOrientation =
        (savedOrientation.isNotEmpty ? savedOrientation : 'auto').obs;

    final orientationButtons = [
      buildSectionTitle(localeName.startsWith('zh')
          ? '屏幕方向 (自动记忆)'
          : 'Orientation (Memorized)'),
      Obx(() => Row(
            children: [
              Expanded(
                child: buildSegmentButton(
                  text: localeName.startsWith('zh') ? '自动跟随' : 'Auto',
                  selected: currentOrientation.value == 'auto' ||
                      currentOrientation.value.isEmpty,
                  onTap: () async {
                    currentOrientation.value = 'auto';
                    bind.mainSetPeerOptionSync(
                        id: id,
                        key: 'custom-display-orientation',
                        value: 'auto');
                    sendPhysicalResolutionToServer(
                      peerId: id,
                      sessionId: gFFI.sessionId,
                      forcedOrientation: 'auto',
                    );
                    BotToast.showText(
                      text: localeName.startsWith('zh')
                          ? '已记忆屏幕方向: 自动跟随设备'
                          : 'Orientation: Auto follow device',
                    );
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: localeName.startsWith('zh') ? '横向' : 'Landscape',
                  selected: currentOrientation.value == 'landscape',
                  onTap: () async {
                    currentOrientation.value = 'landscape';
                    bind.mainSetPeerOptionSync(
                        id: id,
                        key: 'custom-display-orientation',
                        value: 'landscape');
                    sendPhysicalResolutionToServer(
                      peerId: id,
                      sessionId: gFFI.sessionId,
                      forcedOrientation: 'landscape',
                    );
                    BotToast.showText(
                      text: localeName.startsWith('zh')
                          ? '已记忆屏幕方向: 横向'
                          : 'Orientation memorized: Landscape',
                    );
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: localeName.startsWith('zh') ? '纵向' : 'Portrait',
                  selected: currentOrientation.value == 'portrait',
                  onTap: () async {
                    currentOrientation.value = 'portrait';
                    bind.mainSetPeerOptionSync(
                        id: id,
                        key: 'custom-display-orientation',
                        value: 'portrait');
                    sendPhysicalResolutionToServer(
                      peerId: id,
                      sessionId: gFFI.sessionId,
                      forcedOrientation: 'portrait',
                    );
                    BotToast.showText(
                      text: localeName.startsWith('zh')
                          ? '已记忆屏幕方向: 纵向'
                          : 'Orientation memorized: Portrait',
                    );
                  },
                ),
              ),
            ],
          )),
    ];

    final isSingleApp = gFFI.canvasModel.isSingleAppMode.obs;
    final appModeButtons = [
      buildSectionTitle(translate('Program selection')),
      Obx(() => Row(
            children: [
              Expanded(
                child: buildSegmentButton(
                  text: translate('Full Screen'),
                  selected: !isSingleApp.value,
                  onTap: () async {
                    if (isSingleApp.value) {
                      isSingleApp.value = false;
                      await bind.sessionPeerOption(
                          sessionId: gFFI.sessionId,
                          name: 'select_window',
                          value: '0');
                      gFFI.ffiModel.pi.platformAdditions['selected_window'] = 0;
                      gFFI.canvasModel.isSingleAppMode = false;
                      gFFI.canvasModel.startMenuOpen = false;
                      gFFI.canvasModel.isSingleAppTempFullScreen = false;
                      await bind.sessionPeerOption(
                          sessionId: gFFI.sessionId,
                          name: 'is_single_app_mode',
                          value: 'N');
                      await gFFI.canvasModel.updateViewStyle();
                    }
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Single App'),
                  selected: isSingleApp.value,
                  onTap: () async {
                    close();
                    RemotePage.appPickerSearch.value = '';
                    RemotePage.showFullScreenAppPicker.value = true;
                    await bind.sessionPeerOption(
                        sessionId: gFFI.sessionId,
                        name: 'get_window_list',
                        value: '');
                  },
                ),
              ),
            ],
          )),
      Obx(() => isSingleApp.value
          ? StatefulBuilder(
              builder: (context, setSwState) => SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(
                  localeName.startsWith('zh')
                      ? '允许双指缩放画布'
                      : 'Allow Pinch Zoom Canvas',
                  style: const TextStyle(fontSize: 13),
                ),
                subtitle: Text(
                  localeName.startsWith('zh')
                      ? '默认关闭，触屏操作时防止手势误触画面收缩'
                      : 'Disabled by default to avoid accidental zooming',
                  style: const TextStyle(fontSize: 11, color: Colors.white54),
                ),
                value: gFFI.canvasModel.allowSingleAppZoom,
                activeColor: MyTheme.accent,
                onChanged: (val) {
                  setSwState(() {
                    gFFI.canvasModel.allowSingleAppZoom = val;
                  });
                },
              ),
            )
          : const SizedBox.shrink()),
    ];

    final rawKbdMode =
        bind.mainGetLocalOption(key: kOptionMobileKeyboardLayoutMode);
    final kbdMode = (rawKbdMode.isEmpty ? 'auto' : rawKbdMode).obs;
    final keyboardLayoutButtons = [
      buildSectionTitle(translate('Keyboard layout')),
      Obx(() => Row(
            children: [
              Expanded(
                child: buildSegmentButton(
                  text: translate('Auto'),
                  selected: kbdMode.value == 'auto' || kbdMode.value.isEmpty,
                  onTap: () async {
                    kbdMode.value = 'auto';
                    await bind.mainSetLocalOption(
                        key: kOptionMobileKeyboardLayoutMode, value: 'auto');
                    gFFI.canvasModel.updateViewStyle();
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Squeeze screen'),
                  selected: kbdMode.value == 'phone',
                  onTap: () async {
                    kbdMode.value = 'phone';
                    await bind.mainSetLocalOption(
                        key: kOptionMobileKeyboardLayoutMode, value: 'phone');
                    gFFI.canvasModel.updateViewStyle();
                  },
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: buildSegmentButton(
                  text: translate('Float above screen'),
                  selected: kbdMode.value == 'tablet',
                  onTap: () async {
                    kbdMode.value = 'tablet';
                    await bind.mainSetLocalOption(
                        key: kOptionMobileKeyboardLayoutMode, value: 'tablet');
                    gFFI.canvasModel.updateViewStyle();
                  },
                ),
              ),
            ],
          )),
    ];

    final rxCursorToggleValues = cursorToggles.map((e) => e.value.obs).toList();
    final cursorTogglesList = cursorToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxCursorToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxCursorToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();

    final rxToggleValues = displayToggles.map((e) => e.value.obs).toList();
    final displayTogglesList = displayToggles
        .asMap()
        .entries
        .map((e) => Obx(() => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            value: rxToggleValues[e.key].value,
            onChanged: e.value.onChanged != null
                ? (v) {
                    e.value.onChanged?.call(v);
                    if (v != null) rxToggleValues[e.key].value = v;
                  }
                : null,
            title: e.value.child)))
        .toList();
    final toggles = [
      ...cursorTogglesList,
      if (cursorToggles.isNotEmpty) const Divider(color: MyTheme.border),
      ...displayTogglesList,
    ];

    Widget privacyModeWidget = const Offstage();
    if (privacyModeList.length > 1) {
      privacyModeWidget = ListTile(
        contentPadding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        title: Text(translate('Privacy mode')),
        onTap: () => setPrivacyModeDialog(
            dialogManager, privacyModeList, privacyModeState),
      );
    }

    return CustomAlertDialog(
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ...displays,
          ...scaleButtons,
          if (!isRdpActive) ...[
            const SizedBox(height: 4),
            ...qualityButtons,
            const SizedBox(height: 4),
            ...fpsButtons,
            const SizedBox(height: 4),
            ...colorModeButtons,
            const SizedBox(height: 4),
            ...codecButtons,
          ],
          const SizedBox(height: 4),
          ...resolutionButtons,
          if (!isRdpActive) ...[
            const SizedBox(height: 4),
            ...orientationButtons,
            const SizedBox(height: 4),
            ...appModeButtons,
          ],
          const SizedBox(height: 4),
          ...keyboardLayoutButtons,
          if (isAndroid && isRdpActive)
            Obx(() => SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    translate('Show quality monitor'),
                    style: const TextStyle(fontSize: 14),
                  ),
                  value: RdpManager.instance.showQualityMonitor.value,
                  onChanged: (val) {
                    RdpManager.instance
                        .setShowQualityMonitor(val, gFFI.qualityMonitorModel);
                  },
                )),
          if (isAndroid)
            Obx(() => SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    isZh ? '文字输入感应弹出软键盘' : 'Auto popup keyboard on text cursor',
                    style: const TextStyle(fontSize: 14),
                  ),
                  value: _autoPopupKeyboardOnText.value,
                  onChanged: (val) async {
                    _autoPopupKeyboardOnText.value = val;
                    await bind.mainSetLocalOption(
                        key: 'auto_popup_keyboard_on_text',
                        value: val ? 'true' : 'false');
                  },
                )),
          if (isAndroid)
            Obx(() {
              if (!_autoPopupKeyboardOnText.value)
                return const SizedBox.shrink();
              final marginVal = _keyboardCursorMargin.value;
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 4.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          isZh ? '软键盘弹出触发方式' : 'Popup trigger',
                          style: const TextStyle(fontSize: 14),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2.0),
                    Row(
                      children: [
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6.0),
                            onTap: () async {
                              _keyboardPopupMode.value = 'tap';
                              await bind.mainSetLocalOption(
                                key: 'keyboard_popup_mode',
                                value: 'tap',
                              );
                            },
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 2.0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Radio<String>(
                                    value: 'tap',
                                    groupValue: _keyboardPopupMode.value,
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    visualDensity: VisualDensity.compact,
                                    onChanged: (val) async {
                                      if (val != null) {
                                        _keyboardPopupMode.value = val;
                                        await bind.mainSetLocalOption(
                                          key: 'keyboard_popup_mode',
                                          value: val,
                                        );
                                      }
                                    },
                                  ),
                                  const SizedBox(width: 2.0),
                                  Flexible(
                                    child: Text(
                                      isZh ? '点击屏幕才弹出' : 'Tap screen',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: _keyboardPopupMode.value == 'tap'
                                            ? Colors.blue
                                            : null,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6.0),
                            onTap: () async {
                              _keyboardPopupMode.value = 'auto';
                              await bind.mainSetLocalOption(
                                key: 'keyboard_popup_mode',
                                value: 'auto',
                              );
                            },
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 2.0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Radio<String>(
                                    value: 'auto',
                                    groupValue: _keyboardPopupMode.value,
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    visualDensity: VisualDensity.compact,
                                    onChanged: (val) async {
                                      if (val != null) {
                                        _keyboardPopupMode.value = val;
                                        await bind.mainSetLocalOption(
                                          key: 'keyboard_popup_mode',
                                          value: val,
                                        );
                                      }
                                    },
                                  ),
                                  const SizedBox(width: 2.0),
                                  Flexible(
                                    child: Text(
                                      isZh ? '自动弹出' : 'Automatic',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color:
                                            _keyboardPopupMode.value == 'auto'
                                                ? Colors.blue
                                                : null,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4.0),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          isZh ? '软键盘光标安全间距' : 'Keyboard cursor margin',
                          style: const TextStyle(fontSize: 14),
                        ),
                        Text(
                          '${marginVal.round()} px',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            color: Colors.blue,
                          ),
                        ),
                      ],
                    ),
                    SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 3.0,
                        thumbShape:
                            const RoundSliderThumbShape(enabledThumbRadius: 7.0),
                      ),
                      child: Slider(
                        value: marginVal.clamp(40.0, 240.0),
                        min: 40.0,
                        max: 240.0,
                        divisions: 40,
                        label: '${marginVal.round()} px',
                        onChanged: (val) {
                          _keyboardCursorMargin.value = val;
                        },
                        onChangeEnd: (val) async {
                          await bind.mainSetLocalOption(
                            key: 'keyboard_cursor_margin',
                            value: val.round().toString(),
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 4.0),
                    if (_keyboardPopupMode.value == 'auto') ...[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            isZh ? '软键盘弹出延迟' : 'Popup delay',
                            style: const TextStyle(fontSize: 14),
                          ),
                          Text(
                            '${_keyboardPopupDelayMs.value} ms',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                              color: Colors.blue,
                            ),
                          ),
                        ],
                      ),
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3.0,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 7.0),
                        ),
                        child: Slider(
                          value: _keyboardPopupDelayMs.value
                              .toDouble()
                              .clamp(0.0, 1000.0),
                          min: 0.0,
                          max: 1000.0,
                          divisions: 20,
                          label: '${_keyboardPopupDelayMs.value} ms',
                          onChanged: (val) {
                            _keyboardPopupDelayMs.value = val.round();
                          },
                          onChangeEnd: (val) async {
                            await bind.mainSetLocalOption(
                              key: 'keyboard_popup_delay_ms',
                              value: val.round().toString(),
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 4.0),
                    ],
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          isZh ? '非文本光标收回方式' : 'Dismiss trigger',
                          style: const TextStyle(fontSize: 14),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2.0),
                    Row(
                      children: [
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6.0),
                            onTap: () async {
                              _keyboardDismissMode.value = 'any';
                              await bind.mainSetLocalOption(
                                key: 'keyboard_dismiss_mode',
                                value: 'any',
                              );
                            },
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 2.0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Radio<String>(
                                    value: 'any',
                                    groupValue: _keyboardDismissMode.value,
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    visualDensity: VisualDensity.compact,
                                    onChanged: (val) async {
                                      if (val != null) {
                                        _keyboardDismissMode.value = val;
                                        await bind.mainSetLocalOption(
                                          key: 'keyboard_dismiss_mode',
                                          value: val,
                                        );
                                      }
                                    },
                                  ),
                                  const SizedBox(width: 2.0),
                                  Flexible(
                                    child: Text(
                                      isZh ? '触摸/滑动收回' : 'Touch/Slide',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color:
                                            _keyboardDismissMode.value == 'any'
                                                ? Colors.blue
                                                : null,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6.0),
                            onTap: () async {
                              _keyboardDismissMode.value = 'tap';
                              await bind.mainSetLocalOption(
                                key: 'keyboard_dismiss_mode',
                                value: 'tap',
                              );
                            },
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 2.0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Radio<String>(
                                    value: 'tap',
                                    groupValue: _keyboardDismissMode.value,
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    visualDensity: VisualDensity.compact,
                                    onChanged: (val) async {
                                      if (val != null) {
                                        _keyboardDismissMode.value = val;
                                        await bind.mainSetLocalOption(
                                          key: 'keyboard_dismiss_mode',
                                          value: val,
                                        );
                                      }
                                    },
                                  ),
                                  const SizedBox(width: 2.0),
                                  Flexible(
                                    child: Text(
                                      isZh ? '仅点击才收回' : 'Tap only',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color:
                                            _keyboardDismissMode.value == 'tap'
                                                ? Colors.blue
                                                : null,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            }),
          if (!isRdpActive) ...[
            const Divider(color: MyTheme.border),
            ...toggles,
            privacyModeWidget,
          ],
        ],
      ),
    );
  }, clickMaskDismiss: true, backDismiss: true).then((value) {
    _disableAndroidSoftKeyboard();
  });
}

Resolution _getClientResolution(BuildContext context,
    {double scale = 1.0, bool? forcePortrait}) {
  try {
    final media = MediaQuery.of(context);
    var rawW = (media.size.width * media.devicePixelRatio).round();
    var rawH = (media.size.height * media.devicePixelRatio).round();
    if (forcePortrait == true && rawW > rawH) {
      final tmp = rawW;
      rawW = rawH;
      rawH = tmp;
    } else if (forcePortrait == false && rawW < rawH) {
      final tmp = rawW;
      rawW = rawH;
      rawH = tmp;
    }
    final s = scale > 0 ? scale : 1.0;
    final w = ((rawW / s).round() ~/ 2) * 2;
    final h = ((rawH / s).round() ~/ 2) * 2;
    if (w > 0 && h > 0) {
      return Resolution(w, h);
    }
  } catch (e) {
    debugPrint('Failed to get client resolution: $e');
  }
  final s = scale > 0 ? scale : 1.0;
  return Resolution((1080 / s).round() ~/ 2 * 2, (2400 / s).round() ~/ 2 * 2);
}

Resolution _getPhonePortraitDimensions(BuildContext context,
    [double scale = 1.0]) {
  return _getClientResolution(context, scale: scale, forcePortrait: true);
}

void sendPhysicalResolutionToServer({
  required String peerId,
  required SessionID sessionId,
  bool forcePhysical = false,
  String? forcedOrientation,
}) {
  try {
    int targetW = 0;
    int targetH = 0;
    final scaleStr =
        bind.mainGetPeerOptionSync(id: peerId, key: 'custom-vdd-scale');
    final scale = double.tryParse(scaleStr) ?? 1.0;
    final s = scale > 0 ? scale : 1.0;

    if (!forcePhysical) {
      final savedRes =
          bind.mainGetPeerOptionSync(id: peerId, key: 'custom-resolution');
      if (savedRes.isNotEmpty && savedRes.contains('x')) {
        final parts = savedRes.split('x');
        targetW = int.tryParse(parts[0]) ?? 0;
        targetH = int.tryParse(parts[1]) ?? 0;
      }
    }
    if (targetW <= 0 || targetH <= 0) {
      if (WidgetsBinding.instance.platformDispatcher.views.isNotEmpty) {
        final view = WidgetsBinding.instance.platformDispatcher.views.first;
        final pSize = view.physicalSize;
        if (pSize.width > 0 && pSize.height > 0) {
          targetW = ((pSize.width / s).round() ~/ 2) * 2;
          targetH = ((pSize.height / s).round() ~/ 2) * 2;
        }
      }
    }
    if (targetW <= 0 || targetH <= 0) return;

    final orientationMode = forcedOrientation ??
        bind.mainGetPeerOptionSync(
            id: peerId, key: 'custom-display-orientation');
    final minDim = min(targetW, targetH);
    final maxDim = max(targetW, targetH);

    if (orientationMode == 'landscape') {
      targetW = maxDim;
      targetH = minDim;
    } else if (orientationMode == 'portrait') {
      targetW = minDim;
      targetH = maxDim;
    } else {
      bool isPortrait = false;
      if (WidgetsBinding.instance.platformDispatcher.views.isNotEmpty) {
        final view = WidgetsBinding.instance.platformDispatcher.views.first;
        isPortrait = view.physicalSize.aspectRatio < 1.0;
      }
      if (isPortrait) {
        targetW = minDim;
        targetH = maxDim;
      } else {
        targetW = maxDim;
        targetH = minDim;
      }
    }

    debugPrint(
        "Sending secondary display resolution to server: ${targetW}x$targetH (scale: $s, orientation: $orientationMode)");
    bind.sessionPeerOption(
      sessionId: sessionId,
      name: 'secondary_display',
      value: '${targetW}x$targetH',
    );
    final pi = gFFI.ffiModel.pi;
    if (pi.displays.isNotEmpty) {
      bind.sessionChangeResolution(
        sessionId: sessionId,
        display: pi.currentDisplay,
        width: targetW,
        height: targetH,
      );
    }
  } catch (e) {
    debugPrint("Error sending secondary display resolution: $e");
  }
}

Future<void> setupPhonePortraitVirtualDisplay({
  required BuildContext context,
  required FFI ffi,
  required int targetWidth,
  required int targetHeight,
}) async {
  final isZh = localeName.startsWith('zh');
  final pi = ffi.ffiModel.pi;
  final w = (targetWidth ~/ 2) * 2;
  final h = (targetHeight ~/ 2) * 2;

  BotToast.showText(
    text: isZh ? '正在配置手机专属竖屏...' : 'Setting up phone portrait display...',
  );

  final hasVirtual =
      pi.RustDeskVirtualDisplays.isNotEmpty || pi.amyuniVirtualDisplayCount > 0;
  if (!hasVirtual) {
    if (pi.isVddIdd) {
      await bind.sessionToggleVirtualDisplay(
          sessionId: ffi.sessionId, index: 0, on: true);
    } else if (pi.isRustDeskIdd) {
      await bind.sessionToggleVirtualDisplay(
          sessionId: ffi.sessionId, index: 1, on: true);
    } else if (pi.isAmyuniIdd) {
      await bind.sessionToggleVirtualDisplay(
          sessionId: ffi.sessionId, index: 0, on: true);
    } else {
      await bind.sessionToggleVirtualDisplay(
          sessionId: ffi.sessionId, index: 0, on: true);
    }
  }

  int targetDisplayIndex = -1;
  final initialCount = pi.displays.length;
  for (var i = 0; i < 15; i++) {
    for (var d = 0; d < pi.displays.length; d++) {
      if (pi.displays[d].isVirtualDisplayResolution) {
        targetDisplayIndex = d;
        break;
      }
    }
    if (targetDisplayIndex != -1) break;
    if (pi.displays.length > 1 && pi.displays.length > initialCount) {
      targetDisplayIndex = pi.displays.length - 1;
      break;
    }
    await Future.delayed(const Duration(milliseconds: 200));
  }

  if (targetDisplayIndex == -1) {
    targetDisplayIndex = pi.displays.isNotEmpty ? pi.displays.length - 1 : 0;
  }

  await bind.sessionChangeResolution(
    sessionId: ffi.sessionId,
    display: targetDisplayIndex,
    width: w,
    height: h,
  );
  bind.mainSetPeerOptionSync(
    id: ffi.id,
    key: 'custom-resolution',
    value: '${w}x$h',
  );
  bind.mainSetPeerOptionSync(
    id: ffi.id,
    key: 'custom-display-orientation',
    value: 'portrait',
  );

  if (pi.currentDisplay != targetDisplayIndex &&
      targetDisplayIndex < pi.displays.length) {
    openMonitorInTheSameTab(targetDisplayIndex, ffi, pi);
  }

  BotToast.showText(
    text: isZh
        ? '已切换至竖屏虚拟显示器 ($w x $h)'
        : 'Switched to portrait virtual display ($w x $h)',
  );
}

void showCustomResolutionInputDialog({
  required BuildContext context,
  required FFI ffi,
  required int initialWidth,
  required int initialHeight,
  required Function(int width, int height) onConfirm,
}) {
  final isZh = localeName.startsWith('zh');
  final widthController = TextEditingController(text: initialWidth.toString());
  final heightController =
      TextEditingController(text: initialHeight.toString());

  ffi.dialogManager.show((setState, close, ctx) {
    return CustomAlertDialog(
      title: Text(isZh ? '自定义分辨率' : 'Custom Resolution'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: widthController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: InputDecoration(
                    labelText: isZh ? '宽度' : 'Width',
                    hintText: '1080',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8),
                child: Text('×', style: TextStyle(fontSize: 18)),
              ),
              Expanded(
                child: TextField(
                  controller: heightController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: InputDecoration(
                    labelText: isZh ? '高度' : 'Height',
                    hintText: '2400',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            isZh
                ? '提示: 分辨率将自动调整为偶数以适配硬件编码'
                : 'Note: Dimensions will be adjusted to even numbers.',
            style: const TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => close(),
          child: Text(translate('Cancel')),
        ),
        ElevatedButton(
          onPressed: () {
            final w = int.tryParse(widthController.text.trim());
            final h = int.tryParse(heightController.text.trim());
            if (w == null || h == null || w <= 0 || h <= 0) {
              BotToast.showText(
                text: isZh ? '请输入有效的分辨率' : 'Please enter valid dimensions',
              );
              return;
            }
            final evenW = (w ~/ 2) * 2;
            final evenH = (h ~/ 2) * 2;
            close();
            onConfirm(evenW, evenH);
          },
          child: Text(translate('OK')),
        ),
      ],
    );
  }, clickMaskDismiss: true, backDismiss: true).then((value) {
    _disableAndroidSoftKeyboard();
  });
}

TTextMenu? getPhonePortraitVirtualDisplayMenu(
    BuildContext context, FFI ffi, String id) {
  if (!showVirtualDisplayMenu(ffi)) {
    return null;
  }
  final isZh = localeName.startsWith('zh');
  final res1x = _getPhonePortraitDimensions(context, 1.0);
  final res15x = _getPhonePortraitDimensions(context, 1.5);
  final res2x = _getPhonePortraitDimensions(context, 2.0);

  return TTextMenu(
    child: Text(isZh ? '手机专属竖屏 (虚拟屏)' : 'Phone Portrait Display'),
    onPressed: () {
      final pi = ffi.ffiModel.pi;
      final hasVirtual = pi.RustDeskVirtualDisplays.isNotEmpty ||
          pi.amyuniVirtualDisplayCount > 0;

      ffi.dialogManager.show((setState, close, ctx) {
        return CustomAlertDialog(
          title: Text(isZh ? '手机专属竖屏 (虚拟屏)' : 'Phone Portrait Display'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.stay_current_portrait),
                  title: Text(
                    isZh
                        ? '📱 匹配本机 1:1 原生 (${res1x.width}x${res1x.height})'
                        : '📱 Match phone 1:1 (${res1x.width}x${res1x.height})',
                  ),
                  onTap: () {
                    close();
                    bind.mainSetPeerOptionSync(
                        id: id, key: 'custom-vdd-scale', value: '1.0');
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: res1x.width,
                      targetHeight: res1x.height,
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.zoom_in),
                  title: Text(
                    isZh
                        ? '📱 匹配本机 1.5:1 舒适 (${res15x.width}x${res15x.height})'
                        : '📱 Match phone 1.5:1 (${res15x.width}x${res15x.height})',
                  ),
                  onTap: () {
                    close();
                    bind.mainSetPeerOptionSync(
                        id: id, key: 'custom-vdd-scale', value: '1.5');
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: res15x.width,
                      targetHeight: res15x.height,
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.touch_app),
                  title: Text(
                    isZh
                        ? '📱 匹配本机 2:1 大图标 (${res2x.width}x${res2x.height})'
                        : '📱 Match phone 2:1 (${res2x.width}x${res2x.height})',
                  ),
                  onTap: () {
                    close();
                    bind.mainSetPeerOptionSync(
                        id: id, key: 'custom-vdd-scale', value: '2.0');
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: res2x.width,
                      targetHeight: res2x.height,
                    );
                  },
                ),
                const Divider(color: MyTheme.border),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    isZh
                        ? '📐 1264 x 2800 (新型超清全面屏)'
                        : '📐 1264 x 2800 (1.5K Flagship)',
                  ),
                  onTap: () {
                    close();
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: 1264,
                      targetHeight: 2800,
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    isZh
                        ? '📐 1080 x 2400 (20:9 全面屏)'
                        : '📐 1080 x 2400 (20:9 Fullscreen)',
                  ),
                  onTap: () {
                    close();
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: 1080,
                      targetHeight: 2400,
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    isZh
                        ? '📐 1080 x 1920 (16:9 标准竖屏)'
                        : '📐 1080 x 1920 (16:9 Standard)',
                  ),
                  onTap: () {
                    close();
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: 1080,
                      targetHeight: 1920,
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  title: Text(
                    isZh
                        ? '⚡ 720 x 1600 (流畅省流)'
                        : '⚡ 720 x 1600 (Smooth / low bandwidth)',
                  ),
                  onTap: () {
                    close();
                    setupPhonePortraitVirtualDisplay(
                      context: context,
                      ffi: ffi,
                      targetWidth: 720,
                      targetHeight: 1600,
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  leading: const Icon(Icons.tune),
                  title: Text(
                    isZh
                        ? '✏️ 自定义竖屏分辨率...'
                        : '✏️ Custom portrait resolution...',
                  ),
                  onTap: () {
                    close();
                    showCustomResolutionInputDialog(
                      context: context,
                      ffi: ffi,
                      initialWidth: res1x.width,
                      initialHeight: res1x.height,
                      onConfirm: (w, h) {
                        setupPhonePortraitVirtualDisplay(
                          context: context,
                          ffi: ffi,
                          targetWidth: w,
                          targetHeight: h,
                        );
                      },
                    );
                  },
                ),
                if (hasVirtual) ...[
                  const Divider(color: MyTheme.border),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                    leading: const Icon(Icons.tv_off),
                    title: Text(
                      isZh
                          ? '🔌 拔出虚拟屏 (恢复默认显示)'
                          : '🔌 Plug out virtual display',
                    ),
                    onTap: () async {
                      close();
                      await bind.sessionToggleVirtualDisplay(
                        sessionId: ffi.sessionId,
                        index: kAllVirtualDisplay,
                        on: false,
                      );
                      if (pi.displays.isNotEmpty && pi.currentDisplay != 0) {
                        openMonitorInTheSameTab(0, ffi, pi);
                      }
                      BotToast.showText(
                        text:
                            isZh ? '已拔出虚拟显示器' : 'Virtual displays plugged out',
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

TTextMenu? getVirtualDisplayMenu(FFI ffi, String id) {
  if (!showVirtualDisplayMenu(ffi)) {
    return null;
  }
  return TTextMenu(
    child: Text(translate("Virtual display")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, context) {
        final children = getVirtualDisplayMenuChildren(ffi, id, close);
        return CustomAlertDialog(
          title: Text(translate('Virtual display')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: children,
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

TTextMenu? getResolutionMenu(BuildContext context, FFI ffi, String id) {
  final ffiModel = ffi.ffiModel;
  final pi = ffiModel.pi;
  final resolutions = pi.resolutions;
  final display = pi.tryGetDisplayIfNotAllDisplay(display: pi.currentDisplay);

  final visible = ffiModel.keyboard && display != null;
  if (!visible) return null;

  final isRdpActive = RdpManager.instance.isActive.value;
  final isZh = localeName.startsWith('zh');
  final isPortrait = display.height > display.width;
  final res1x =
      _getClientResolution(context, scale: 1.0, forcePortrait: isPortrait);
  final res15x =
      _getClientResolution(context, scale: 1.5, forcePortrait: isPortrait);
  final res2x =
      _getClientResolution(context, scale: 2.0, forcePortrait: isPortrait);

  return TTextMenu(
    child: Text(translate("Resolution")),
    onPressed: () {
      ffi.dialogManager.show((setState, close, ctx) {
        void sendSavedDpiIfAny() {
          if (isRdpActive) return;
          final savedDpi = bind.mainGetPeerOptionSync(id: id, key: 'custom-dpi-scale');
          if (savedDpi.isNotEmpty) {
            bind.sessionPeerOption(
              sessionId: ffi.sessionId,
              name: 'set_display_dpi',
              value: savedDpi,
            );
          }
        }

        void applyResolutionChange(int w, int h) {
          if (isRdpActive) {
            RdpManager.instance.updateResolution(w, h, manual: true);
            return;
          }
          bind.sessionChangeResolution(
            sessionId: ffi.sessionId,
            display: pi.currentDisplay,
            width: w,
            height: h,
          );
          bind.mainSetPeerOptionSync(
            id: id,
            key: 'custom-resolution',
            value: '${w}x$h',
          );
          if (ffi.canvasModel.isSingleAppMode) {
            ffi.canvasModel.setSingleAppResolution('${w}x$h');
          }
          sendSavedDpiIfAny();
        }

        final rdpPresets = isRdpActive
            ? <(int, int)>[
                (1920, 1080),
                (2560, 1440),
                (3000, 1920),
                (1280, 720),
              ]
            : const <(int, int)>[];

        final children = <Widget>[
          // Windows 屏幕缩放 (DPI) 滑块卡片（最顶上）
          StatefulBuilder(
            builder: (ctx, setDpiState) {
              int curDpi;
              if (isRdpActive) {
                curDpi = RdpManager.instance.activeProfile.value?.dpiScale ?? 200;
                if (curDpi < 100 || curDpi > 300) curDpi = 200;
              } else {
                final savedDpiStr = bind.mainGetPeerOptionSync(id: id, key: 'custom-dpi-scale');
                curDpi = int.tryParse(savedDpiStr) ?? 100;
                if (curDpi < 100 || curDpi > 250) curDpi = 100;
              }

              void applyDpi(int newDpi) {
                setDpiState(() {
                  curDpi = newDpi;
                });
                if (isRdpActive) {
                  final rdp = RdpManager.instance;
                  rdp.updateResolution(
                    rdp.desktopWidth.value,
                    rdp.desktopHeight.value,
                    dpiScale: newDpi,
                  );
                } else {
                  bind.mainSetPeerOptionSync(id: id, key: 'custom-dpi-scale', value: '$newDpi');
                  bind.sessionPeerOption(
                    sessionId: ffi.sessionId,
                    name: 'set_display_dpi',
                    value: '$newDpi',
                  );
                }
                BotToast.showText(
                  text: isZh ? '已将 Windows 系统 DPI 缩放设为 $newDpi%' : 'Set Windows DPI Scale to $newDpi%',
                );
              }

              return Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFF5F7FA),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.black12, width: 0.8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.display_settings, size: 18, color: Colors.black87),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            isZh ? 'Windows 屏幕缩放 (DPI)' : 'Windows DPI Scale',
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.black87),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0071FF),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '$curDpi%',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    // Quick preset buttons for 100%, 125%, 150%, 175%, 200% (plus 250% for RDP)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (final d in isRdpActive
                            ? [100, 150, 200, 250, 300]
                            : [100, 125, 150, 175, 200]) ...[
                          InkWell(
                            onTap: () => applyDpi(d),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                              decoration: BoxDecoration(
                                color: curDpi == d ? const Color(0xFF0071FF) : Colors.white,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(
                                  color: curDpi == d ? const Color(0xFF0071FF) : Colors.black12,
                                  width: 0.8,
                                ),
                              ),
                              child: Text(
                                '$d%',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: curDpi == d ? FontWeight.bold : FontWeight.normal,
                                  color: curDpi == d ? Colors.white : Colors.black87,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Slider(
                      value: curDpi.toDouble().clamp(100.0, isRdpActive ? 300.0 : 250.0),
                      min: 100,
                      max: isRdpActive ? 300 : 250,
                      divisions: isRdpActive ? 8 : 6,
                      activeColor: const Color(0xFF0071FF),
                      inactiveColor: Colors.black12,
                      onChanged: (val) {
                        final rounded = (val / 25).round() * 25;
                        applyDpi(rounded);
                      },
                    ),
                  ],
                ),
              );
            },
          ),
          const Divider(color: MyTheme.border),
          for (var p in rdpPresets)
            getRadio<String>(
              Text('${p.$1}x${p.$2}'),
              '${p.$1}x${p.$2}',
              '${display.width}x${display.height}',
              (value) {
                close();
                applyResolutionChange(p.$1, p.$2);
              },
            ),
          for (var e in resolutions)
            getRadio<String>(
              Text('${e.width}x${e.height}'),
              '${e.width}x${e.height}',
              '${display.width}x${display.height}',
              (value) {
                close();
                applyResolutionChange(e.width, e.height);
              },
            ),
          const Divider(color: MyTheme.border),
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            leading: const Icon(Icons.stay_current_portrait),
            title: Text(
              isZh
                  ? '📱 匹配本机 1:1 原生 (${res1x.width}x${res1x.height})'
                  : '📱 Match device 1:1 (${res1x.width}x${res1x.height})',
            ),
            onTap: () {
              close();
              if (!isRdpActive) {
                bind.mainSetPeerOptionSync(
                  id: id,
                  key: 'custom-vdd-scale',
                  value: '1.0',
                );
              }
              applyResolutionChange(res1x.width, res1x.height);
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            leading: const Icon(Icons.zoom_in),
            title: Text(
              isZh
                  ? '📱 匹配本机 1.5:1 舒适 (${res15x.width}x${res15x.height})'
                  : '📱 Match device 1.5:1 (${res15x.width}x${res15x.height})',
            ),
            onTap: () {
              close();
              if (!isRdpActive) {
                bind.mainSetPeerOptionSync(
                  id: id,
                  key: 'custom-vdd-scale',
                  value: '1.5',
                );
              }
              applyResolutionChange(res15x.width, res15x.height);
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            leading: const Icon(Icons.touch_app),
            title: Text(
              isZh
                  ? '📱 匹配本机 2:1 大图标 (${res2x.width}x${res2x.height})'
                  : '📱 Match device 2:1 (${res2x.width}x${res2x.height})',
            ),
            onTap: () {
              close();
              if (!isRdpActive) {
                bind.mainSetPeerOptionSync(
                  id: id,
                  key: 'custom-vdd-scale',
                  value: '2.0',
                );
              }
              applyResolutionChange(res2x.width, res2x.height);
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            title: Text(
              isPortrait ? '📐 1264 x 2800 (新型全面屏)' : '📐 2800 x 1264 (新型全面屏)',
            ),
            onTap: () {
              close();
              final w = isPortrait ? 1264 : 2800;
              final h = isPortrait ? 2800 : 1264;
              applyResolutionChange(w, h);
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            title: Text(
              isPortrait
                  ? '📐 1080 x 2400 (20:9 全面屏)'
                  : '📐 2400 x 1080 (20:9 全面屏)',
            ),
            onTap: () {
              close();
              final w = isPortrait ? 1080 : 2400;
              final h = isPortrait ? 2400 : 1080;
              applyResolutionChange(w, h);
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            leading: const Icon(Icons.tune),
            title: Text(
              isZh ? '✏️ 自定义分辨率...' : '✏️ Custom resolution...',
            ),
            onTap: () {
              close();
              showCustomResolutionInputDialog(
                context: context,
                ffi: ffi,
                initialWidth: res1x.width,
                initialHeight: res1x.height,
                onConfirm: (w, h) {
                  applyResolutionChange(w, h);
                },
              );
            },
          ),
        ];
        return CustomAlertDialog(
          title: Text(translate('Resolution')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: children,
            ),
          ),
        );
      }, clickMaskDismiss: true, backDismiss: true).then((value) {
        _disableAndroidSoftKeyboard();
      });
    },
  );
}

void sendPrompt(bool isMac, String key) {
  final old = isMac ? gFFI.inputModel.command : gFFI.inputModel.ctrl;
  if (isMac) {
    gFFI.inputModel.command = true;
  } else {
    gFFI.inputModel.ctrl = true;
  }
  gFFI.inputModel.inputKey(key);
  if (isMac) {
    gFFI.inputModel.command = old;
  } else {
    gFFI.inputModel.ctrl = old;
  }
}

class FABLocation extends FloatingActionButtonLocation {
  FloatingActionButtonLocation location;
  double offsetX;
  double offsetY;
  FABLocation(this.location, this.offsetX, this.offsetY);

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry scaffoldGeometry) {
    final offset = location.getOffset(scaffoldGeometry);
    return Offset(offset.dx + offsetX, offset.dy + offsetY);
  }
}
