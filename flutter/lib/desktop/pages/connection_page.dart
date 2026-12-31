// main window right pane

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/connection_page_title.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/popup_menu.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../../common.dart';
import '../../common/formatter/id_formatter.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../common/widgets/autocomplete.dart';
import '../../models/platform_model.dart';
import '../../desktop/widgets/material_mod_popup_menu.dart' as mod_menu;
import '../../mobile/rdp/rdp_dialogs.dart';
import '../../mobile/rdp/rdp_manager.dart';

class OnlineStatusWidget extends StatefulWidget {
  const OnlineStatusWidget({Key? key, this.onSvcStatusChanged})
      : super(key: key);

  final VoidCallback? onSvcStatusChanged;

  @override
  State<OnlineStatusWidget> createState() => _OnlineStatusWidgetState();
}

/// State for the connection page.
class _OnlineStatusWidgetState extends State<OnlineStatusWidget> {
  final _svcStopped = Get.find<RxBool>(tag: 'stop-service');
  final _svcIsUsingPublicServer = true.obs;
  Timer? _updateTimer;

  double get em => 14.0;
  double? get height => bind.isIncomingOnly() ? null : em * 3;

  void onUsePublicServerGuide() {
    const url = "https://rustdesk.com/pricing";
    canLaunchUrlString(url).then((can) {
      if (can) {
        launchUrlString(url);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _updateTimer = periodic_immediate(Duration(seconds: 1), () async {
      updateStatus();
    });
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isIncomingOnly = bind.isIncomingOnly();
    startServiceWidget() => Offstage(
          offstage: !_svcStopped.value,
          child: InkWell(
                  onTap: () async {
                    if (!await showStartServiceSecurityWarning(context)) return;
                    await start_service(true);
                  },
                  child: Text(translate("Start service"),
                      style: TextStyle(
                          decoration: TextDecoration.underline, fontSize: em)))
              .marginOnly(left: em),
        );

    setupServerWidget() => Flexible(
          child: Offstage(
            offstage: !(!_svcStopped.value &&
                stateGlobal.svcStatus.value == SvcStatus.ready &&
                _svcIsUsingPublicServer.value),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Text(', ', style: TextStyle(fontSize: em)),
                Flexible(
                  child: InkWell(
                    onTap: onUsePublicServerGuide,
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            translate('setup_server_tip'),
                            style: TextStyle(
                                decoration: TextDecoration.underline,
                                fontSize: em),
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              ],
            ),
          ),
        );

    basicWidget() => Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              height: 8,
              width: 8,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                color: _svcStopped.value ||
                        stateGlobal.svcStatus.value == SvcStatus.connecting
                    ? kColorWarn
                    : (stateGlobal.svcStatus.value == SvcStatus.ready
                        ? Color.fromARGB(255, 50, 190, 166)
                        : Color.fromARGB(255, 224, 79, 95)),
              ),
            ).marginSymmetric(horizontal: em),
            Container(
              width: isIncomingOnly ? 226 : null,
              child: _buildConnStatusMsg(),
            ),
            // stop
            if (!isIncomingOnly) startServiceWidget(),
            // ready && public
            // No need to show the guide if is custom client.
            if (!isIncomingOnly) setupServerWidget(),
          ],
        );

    return Container(
      height: height,
      child: Obx(() => isIncomingOnly
          ? Column(
              children: [
                basicWidget(),
                Align(
                        child: startServiceWidget(),
                        alignment: Alignment.centerLeft)
                    .marginOnly(top: 2.0, left: 22.0),
              ],
            )
          : basicWidget()),
    ).paddingOnly(right: isIncomingOnly ? 8 : 0);
  }

  _buildConnStatusMsg() {
    widget.onSvcStatusChanged?.call();
    return Text(
      _svcStopped.value
          ? translate("Service is not running")
          : stateGlobal.svcStatus.value == SvcStatus.connecting
              ? translate("connecting_status")
              : stateGlobal.svcStatus.value == SvcStatus.notReady
                  ? translate("not_ready_status")
                  : translate('Ready'),
      style: TextStyle(fontSize: em),
    );
  }

  updateStatus() async {
    final status =
        jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
    final statusNum = status['status_num'] as int;
    if (statusNum == 0) {
      stateGlobal.svcStatus.value = SvcStatus.connecting;
    } else if (statusNum == -1) {
      stateGlobal.svcStatus.value = SvcStatus.notReady;
    } else if (statusNum == 1) {
      stateGlobal.svcStatus.value = SvcStatus.ready;
    } else {
      stateGlobal.svcStatus.value = SvcStatus.notReady;
    }
    _svcIsUsingPublicServer.value = await bind.mainIsUsingPublicServer();
    try {
      stateGlobal.videoConnCount.value = status['video_conn_count'] as int;
    } catch (_) {}
  }
}

/// Connection page for connecting to a remote peer.
class ConnectionPage extends StatefulWidget {
  const ConnectionPage({Key? key}) : super(key: key);

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

/// State for the connection page.
class _ConnectionPageState extends State<ConnectionPage>
    with SingleTickerProviderStateMixin, WindowListener {
  /// Controller for the id input bar.
  final _idController = IDTextEditingController();

  final RxBool _idInputFocused = false.obs;
  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  String selectedConnectionType = 'Connect';

  bool isWindowMinimized = false;

  final AllPeersLoader _allPeersLoader = AllPeersLoader();

  // https://github.com/flutter/flutter/issues/157244
  Iterable<Peer> _autocompleteOpts = [];

  final _menuOpen = false.obs;
  RdpProfile? _selectedPureRdpProfile;
  Worker? _lastConnectWorker;

  Future<void> _restoreLastConnectToInput() async {
    if (isRdpSupported) {
      await RdpManager.instance.loadProfiles();
      final meta = await RdpManager.instance.loadLastConnectMeta();
      if (meta != null && (meta['displayAddress'] ?? '').isNotEmpty) {
        final mode = meta['mode'] ?? '';
        final displayAddr = meta['displayAddress'] ?? '';
        final targetId = meta['targetId'] ?? '';
        if (mode == 'rdp') {
          final p = RdpManager.instance.findSavedProfileByPeerId(targetId) ??
              RdpManager.instance.findSavedProfileByInput(displayAddr);
          if (mounted) {
            setState(() {
              _selectedPureRdpProfile = p;
              _idController.text = displayAddr;
            });
          }
          return;
        }
        if (mounted) {
          setState(() {
            _selectedPureRdpProfile = null;
            _idController.id = displayAddr;
          });
        }
        return;
      }
    }
    final lastRemoteId = await bind.mainGetLastRemoteId();
    if (lastRemoteId != _idController.id && mounted) {
      setState(() {
        _selectedPureRdpProfile = null;
        _idController.id = lastRemoteId;
      });
    }
  }

  /// Resolve address bar button state for Windows/macOS (matching Android):
  /// returns (enableRdp, enableRdk, matchedPureRdp, dualPeerId)
  (bool, bool, RdpProfile?, String?) _resolveAddressBarMode() {
    if (!isRdpSupported) return (false, true, null, null);
    final raw = _idController.text.trim();
    final lower = raw.toLowerCase();
    final cleanId = _idController.id.trim();

    if (lower.startsWith('rdp://') ||
        lower.startsWith('rdptxt://') ||
        lower.startsWith('rdpavi://') ||
        lower.startsWith('rdp302://')) {
      final matched = _selectedPureRdpProfile ??
          RdpManager.instance.findSavedProfileByInput(raw);
      return (true, false, matched, null);
    }

    if (_selectedPureRdpProfile != null &&
        (_selectedPureRdpProfile!.addressDisplay.toLowerCase() == lower ||
            _selectedPureRdpProfile!.host.toLowerCase() == lower ||
            _selectedPureRdpProfile!.displayTitle.toLowerCase() == lower)) {
      return (true, false, _selectedPureRdpProfile, null);
    }

    final savedPure = RdpManager.instance.findSavedProfileByInput(raw);
    if (savedPure != null) {
      return (true, false, savedPure, null);
    }

    if (cleanId.isNotEmpty && RdpManager.instance.hasPeerRdpConfig(cleanId)) {
      return (true, true, null, cleanId);
    }

    if (raw.isEmpty) {
      return (true, true, null, null);
    }
    // Existing RustDesk peer or 9/10-digit/custom RustDesk ID -> dual peer / ID tunnel.
    final targetPeerId = cleanId.isNotEmpty ? cleanId : raw;
    final isKnownRustDeskPeer = _allPeersLoader.peers.any(
        (p) => p.id.replaceAll(' ', '') == targetPeerId.replaceAll(' ', ''));
    if (isKnownRustDeskPeer || RdpManager.isRustDeskIdPeer(targetPeerId)) {
      return (true, true, null, targetPeerId);
    }
    // Brand-new direct IP / domain / txt: / 302: / avi: -> save as pure RDP profile
    // so it is remembered in Recent and editable via three-dots menu.
    return (true, true, null, null);
  }

  Future<void> _onRdpAddressBarPressed() async {
    final (_, _, matchedPure, dualPeerId) = _resolveAddressBarMode();
    if (matchedPure != null) {
      await connectAndroidRdp(context, matchedPure);
      return;
    }
    if (dualPeerId != null) {
      final profile = await RdpManager.instance.loadPeerRdpProfile(dualPeerId);
      if (mounted) {
        await connectAndroidRdp(context, profile, peerId: dualPeerId);
      }
      return;
    }
    final raw = _idController.text.trim();
    RdpProfile initial;
    if (raw.isEmpty) {
      initial = RdpProfile(
        id: 'rdp_${DateTime.now().millisecondsSinceEpoch}',
        name: '',
        host: '',
      );
    } else {
      var stripped = raw;
      bool useAvi = false;
      bool useTxt = false;
      final lower0 = stripped.toLowerCase();
      if (lower0.startsWith('rdpavi://')) {
        stripped = stripped.substring(9).trim();
        useAvi = true;
      } else if (lower0.startsWith('avi:')) {
        stripped = stripped.substring(4).trim();
        useAvi = true;
      } else if (lower0.startsWith('rdp://')) {
        stripped = stripped.substring(6).trim();
      }
      final lower1 = stripped.toLowerCase();
      if (lower1.startsWith('rdptxt://')) {
        stripped = stripped.substring(9).trim();
        useTxt = true;
      } else if (lower1.startsWith('txt:') || lower1.startsWith('txt：')) {
        stripped = stripped.substring(4).trim();
        useTxt = true;
      } else if (lower1.startsWith('dns:')) {
        stripped = stripped.substring(4).trim();
        useTxt = true;
      } else if (lower1.startsWith('rdp302://')) {
        stripped = '302:${stripped.substring(9).trim()}';
      }
      String host = stripped;
      int port = useAvi ? 21120 : 3389;
      final is302 = RdpManager.is302Address(stripped);
      if (!useTxt && !is302) {
        final colonIdx = stripped.lastIndexOf(':');
        if (colonIdx > 0 && !stripped.endsWith(']')) {
          final p = int.tryParse(stripped.substring(colonIdx + 1));
          if (p != null && p > 0 && p <= 65535) {
            host = stripped.substring(0, colonIdx);
            port = p;
          }
        }
      }
      initial = RdpProfile(
        id: 'rdp_${DateTime.now().millisecondsSinceEpoch}',
        name: host,
        host: host,
        port: port,
        useDnsTxt: useTxt,
        useAviTunnel: useAvi,
      );
    }
    final res = await showRdpConfigDialog(
      context,
      initial: initial,
      title: 'RDP 连接 / 保存',
    );
    if (res == null || !mounted) return;
    await RdpManager.instance.saveProfile(res.profile);
    if (res.connectNow && mounted) {
      await connectAndroidRdp(context, res.profile);
    }
  }

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(onFocusChanged);
    if (isRdpSupported) {
      _lastConnectWorker = ever<int>(RdpManager.instance.lastConnectRevision, (_) {
        if (mounted) _restoreLastConnectToInput();
      });
    }
    if (_idController.text.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _restoreLastConnectToInput();
      });
    }
    Get.put<TextEditingController>(_idEditingController);
    Get.put<IDTextEditingController>(_idController);
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    _lastConnectWorker?.dispose();
    _idController.dispose();
    windowManager.removeListener(this);
    _allPeersLoader.clear();
    _idFocusNode.removeListener(onFocusChanged);
    _idFocusNode.dispose();
    _idEditingController.dispose();
    if (Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    super.dispose();
  }

  @override
  void onWindowEvent(String eventName) {
    super.onWindowEvent(eventName);
    if (eventName == 'minimize') {
      isWindowMinimized = true;
    } else if (eventName == 'maximize' || eventName == 'restore') {
      if (isWindowMinimized && isWindows) {
        // windows can't update when minimized.
        Get.forceAppUpdate();
      }
      isWindowMinimized = false;
    }
  }

  @override
  void onWindowEnterFullScreen() {
    // Remove edge border by setting the value to zero.
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    // Restore edge border to default edge size.
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  void onFocusChanged() {
    _idInputFocused.value = _idFocusNode.hasFocus;
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }

      final textLength = _idEditingController.value.text.length;
      // Select all to facilitate removing text, just following the behavior of address input of chrome.
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  Widget _buildDisclaimerBanner(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 10, right: 12, bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.amber.withOpacity(0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.amber.withOpacity(0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, color: Colors.amber[800], size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '本软件基于rustdesk官方源码用AI工具修改后编译而成，为个人自用，使用本软件造成的一切后果由使用者承担，如不接受请删除本软件。建议从官方拉取源码，根据功能说明自行修改编译。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).textTheme.bodyMedium?.color?.withOpacity(0.85),
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isOutgoingOnly = bind.isOutgoingOnly();
    return Column(
      children: [
        Expanded(
            child: Column(
          children: [
            _buildDisclaimerBanner(context),
            Row(
              children: [
                Flexible(child: _buildRemoteIDTextField(context)),
              ],
            ).marginOnly(top: 12),
            SizedBox(height: 12),
            Divider().paddingOnly(right: 12),
            Expanded(child: PeerTabPage()),
          ],
        ).paddingOnly(left: 12.0)),
        if (!isOutgoingOnly) const Divider(height: 1),
        if (!isOutgoingOnly) OnlineStatusWidget()
      ],
    );
  }

  /// Callback for the connect button.
  /// Connects to the selected peer.
  void onConnect(
      {bool isFileTransfer = false,
      bool isViewCamera = false,
      bool isTerminal = false}) {
    var id = _idController.id;
    connect(context, id,
        isFileTransfer: isFileTransfer,
        isViewCamera: isViewCamera,
        isTerminal: isTerminal);
  }

  /// UI for the remote ID TextField.
  /// Search for a peer.
  Widget _buildRemoteIDTextField(BuildContext context) {
    var w = Container(
      width: 320 + 20 * 2,
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 22),
      decoration: BoxDecoration(
          borderRadius: const BorderRadius.all(Radius.circular(13)),
          border: Border.all(color: Theme.of(context).colorScheme.background)),
      child: Ink(
        child: Column(
          children: [
            getConnectionPageTitle(context, false).marginOnly(bottom: 15),
            Row(
              children: [
                Expanded(
                    child: RawAutocomplete<Peer>(
                  optionsBuilder: (TextEditingValue textEditingValue) {
                    if (textEditingValue.text == '') {
                      _autocompleteOpts = const Iterable<Peer>.empty();
                    } else if (_allPeersLoader.peers.isEmpty &&
                        !_allPeersLoader.isPeersLoaded) {
                      Peer emptyPeer = Peer(
                        id: '',
                        username: '',
                        hostname: '',
                        alias: '',
                        platform: '',
                        tags: [],
                        hash: '',
                        password: '',
                        forceAlwaysRelay: false,
                        rdpPort: '',
                        rdpUsername: '',
                        loginName: '',
                        device_group_name: '',
                        note: '',
                      );
                      _autocompleteOpts = [emptyPeer];
                    } else {
                      String textWithoutSpaces =
                          textEditingValue.text.replaceAll(" ", "");
                      if (int.tryParse(textWithoutSpaces) != null) {
                        textEditingValue = TextEditingValue(
                          text: textWithoutSpaces,
                          selection: textEditingValue.selection,
                        );
                      }
                      String textToFind = textEditingValue.text.toLowerCase();
                      final rdpPeers = isRdpSupported
                          ? RdpManager.instance.savedProfiles
                              .map((p) => p.toPeer())
                              .toList()
                          : <Peer>[];
                      final combined = [...rdpPeers, ..._allPeersLoader.peers];
                      _autocompleteOpts = combined
                          .where((peer) =>
                              peer.id.toLowerCase().contains(textToFind) ||
                              peer.username
                                  .toLowerCase()
                                  .contains(textToFind) ||
                              peer.hostname
                                  .toLowerCase()
                                  .contains(textToFind) ||
                              peer.alias.toLowerCase().contains(textToFind))
                          .toList();
                    }
                    return _autocompleteOpts;
                  },
                  focusNode: _idFocusNode,
                  textEditingController: _idEditingController,
                  fieldViewBuilder: (
                    BuildContext context,
                    TextEditingController fieldTextEditingController,
                    FocusNode fieldFocusNode,
                    VoidCallback onFieldSubmitted,
                  ) {
                    updateTextAndPreserveSelection(
                        fieldTextEditingController, _idController.text);
                    return Obx(() => TextField(
                          autocorrect: false,
                          enableSuggestions: false,
                          keyboardType: TextInputType.visiblePassword,
                          focusNode: fieldFocusNode,
                          style: const TextStyle(
                            fontFamily: 'WorkSans',
                            fontSize: 22,
                            height: 1.4,
                          ),
                          maxLines: 1,
                          cursorColor:
                              Theme.of(context).textTheme.titleLarge?.color,
                          decoration: InputDecoration(
                              filled: false,
                              counterText: '',
                              hintText: _idInputFocused.value
                                  ? null
                                  : translate('Enter Remote ID'),
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 15, vertical: 13)),
                          controller: fieldTextEditingController,
                          inputFormatters: [IDTextInputFormatter()],
                          onChanged: (v) {
                            setState(() {
                              _selectedPureRdpProfile = null;
                              _idController.id = v;
                            });
                          },
                          onSubmitted: (_) {
                            final (_, enableRdk, _, _) = _resolveAddressBarMode();
                            if (enableRdk) {
                              onConnect();
                            } else {
                              _onRdpAddressBarPressed();
                            }
                          },
                        ).workaroundFreezeLinuxMint());
                  },
                  onSelected: (option) {
                    setState(() {
                      if (isRdpSupported && RdpManager.isPureRdpPeerId(option.id)) {
                        final p =
                            RdpManager.instance.findSavedProfileByPeerId(option.id);
                        _selectedPureRdpProfile = p;
                        _idController.text = p?.addressDisplay ?? option.alias;
                      } else {
                        _selectedPureRdpProfile = null;
                        _idController.id = option.id;
                      }
                      FocusScope.of(context).unfocus();
                    });
                  },
                  optionsViewBuilder: (BuildContext context,
                      AutocompleteOnSelected<Peer> onSelected,
                      Iterable<Peer> options) {
                    options = _autocompleteOpts;
                    double maxHeight = options.length * 50;
                    if (options.length == 1) {
                      maxHeight = 52;
                    } else if (options.length == 3) {
                      maxHeight = 146;
                    } else if (options.length == 4) {
                      maxHeight = 193;
                    }
                    maxHeight = maxHeight.clamp(0, 200);

                    return Align(
                      alignment: Alignment.topLeft,
                      child: Container(
                          decoration: BoxDecoration(
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.3),
                                blurRadius: 5,
                                spreadRadius: 1,
                              ),
                            ],
                          ),
                          child: ClipRRect(
                              borderRadius: BorderRadius.circular(5),
                              child: Material(
                                elevation: 4,
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxHeight: maxHeight,
                                    maxWidth: 319,
                                  ),
                                  child: _allPeersLoader.peers.isEmpty &&
                                          !_allPeersLoader.isPeersLoaded
                                      ? Container(
                                          height: 80,
                                          child: Center(
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          ))
                                      : Padding(
                                          padding:
                                              const EdgeInsets.only(top: 5),
                                          child: ListView(
                                            children: options
                                                .map((peer) =>
                                                    AutocompletePeerTile(
                                                        onSelect: () =>
                                                            onSelected(peer),
                                                        peer: peer))
                                                .toList(),
                                          ),
                                        ),
                                ),
                              ))),
                    );
                  },
                )),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 13.0),
              child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                if (isRdpSupported)
                  Obx(() {
                    RdpManager.instance.peerRdpRevision.value;
                    RdpManager.instance.savedProfiles.length;
                    final (enableRdp, enableRdk, _, _) = _resolveAddressBarMode();
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          height: 28.0,
                          child: TextButton(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(54, 28),
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              backgroundColor: enableRdk
                                  ? Colors.teal.withOpacity(0.16)
                                  : Colors.grey.withOpacity(0.12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(6),
                                side: BorderSide(
                                  color: enableRdk
                                      ? Colors.teal.shade600
                                      : Colors.grey.withOpacity(0.32),
                                  width: 0.9,
                                ),
                              ),
                            ),
                            onPressed: enableRdk ? () => onConnect() : null,
                            child: buildRdeskLabel(
                              color: enableRdk
                                  ? Colors.teal.shade700
                                  : Colors.grey.withOpacity(0.55),
                              fontSize: 12.5,
                              iconSize: 16,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          height: 28.0,
                          child: TextButton(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(54, 28),
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              backgroundColor: enableRdp
                                  ? Colors.blue.withOpacity(0.16)
                                  : Colors.grey.withOpacity(0.12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(6),
                                side: BorderSide(
                                  color: enableRdp
                                      ? Colors.blue.shade600
                                      : Colors.grey.withOpacity(0.32),
                                  width: 0.9,
                                ),
                              ),
                            ),
                            onPressed: enableRdp ? _onRdpAddressBarPressed : null,
                            child: Text(
                              'RDP',
                              style: TextStyle(
                                color: enableRdp
                                    ? Colors.blue.shade700
                                    : Colors.grey.withOpacity(0.55),
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  })
                else
                  SizedBox(
                    height: 28.0,
                    child: ElevatedButton(
                      onPressed: () {
                        onConnect();
                      },
                      child: Text(translate("Connect")),
                    ),
                  ),
                const SizedBox(width: 8),
                Container(
                  height: 28.0,
                  width: 28.0,
                  decoration: BoxDecoration(
                    border: Border.all(color: Theme.of(context).dividerColor),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Center(
                    child: StatefulBuilder(
                      builder: (context, setState) {
                        var offset = Offset(0, 0);
                        return Obx(() => InkWell(
                              child: _menuOpen.value
                                  ? Transform.rotate(
                                      angle: pi,
                                      child: Icon(IconFont.more, size: 14),
                                    )
                                  : Icon(IconFont.more, size: 14),
                              onTapDown: (e) {
                                offset = e.globalPosition;
                              },
                              onTap: () async {
                                _menuOpen.value = true;
                                final x = offset.dx;
                                final y = offset.dy;
                                await mod_menu
                                    .showMenu(
                                  context: context,
                                  position: RelativeRect.fromLTRB(x, y, x, y),
                                  items: [
                                    (
                                      'Transfer file',
                                      () => onConnect(isFileTransfer: true)
                                    ),
                                    (
                                      'View camera',
                                      () => onConnect(isViewCamera: true)
                                    ),
                                    (
                                      '${translate('Terminal')} (beta)',
                                      () => onConnect(isTerminal: true)
                                    ),
                                    if (isWindows)
                                      (
                                        localeName.startsWith('zh')
                                            ? 'USB 设备投屏'
                                            : 'USB Device Display',
                                        () async {
                                          showToast(localeName.startsWith('zh')
                                              ? '正在尝试唤醒平板...'
                                              : 'Waking up tablet...');
                                          final msg = await bind.mainGetCommon(
                                              key: 'wake-usb-display');
                                          showToast(msg);
                                        }
                                      ),
                                  ]
                                      .map((e) => MenuEntryButton<String>(
                                            childBuilder: (TextStyle? style) =>
                                                Text(
                                              translate(e.$1),
                                              style: style,
                                            ),
                                            proc: () => e.$2(),
                                            padding: EdgeInsets.symmetric(
                                                horizontal:
                                                    kDesktopMenuPadding.left),
                                            dismissOnClicked: true,
                                          ))
                                      .map((e) => e.build(
                                          context,
                                          const MenuConfig(
                                              commonColor: CustomPopupMenuTheme
                                                  .commonColor,
                                              height:
                                                  CustomPopupMenuTheme.height,
                                              dividerHeight:
                                                  CustomPopupMenuTheme
                                                      .dividerHeight)))
                                      .expand((i) => i)
                                      .toList(),
                                  elevation: 8,
                                )
                                    .then((_) {
                                  _menuOpen.value = false;
                                });
                              },
                            ));
                      },
                    ),
                  ),
                ),
              ]),
            ),
          ],
        ),
      ),
    );
    return Container(
        constraints: const BoxConstraints(maxWidth: 600), child: w);
  }
}
