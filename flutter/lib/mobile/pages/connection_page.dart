import 'dart:async';

import 'package:auto_size_text_field/auto_size_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/connection_page_title.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../../common.dart';
import '../../common/ota_service.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../common/widgets/autocomplete.dart';
import '../../consts.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../rdp/rdp_dialogs.dart';
import '../rdp/rdp_manager.dart';
import 'home_page.dart';

/// Connection page for connecting to a remote peer.
class ConnectionPage extends StatefulWidget implements PageShape {
  ConnectionPage({Key? key, required this.appBarActions}) : super(key: key);

  @override
  final icon = const Icon(Icons.connected_tv);

  @override
  final title = translate("Connection");

  @override
  final List<Widget> appBarActions;

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

/// State for the connection page.
class _ConnectionPageState extends State<ConnectionPage> {
  /// Controller for the id input bar.
  final _idController = IDTextEditingController();
  final RxBool _idEmpty = true.obs;

  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  final AllPeersLoader _allPeersLoader = AllPeersLoader();

  StreamSubscription? _uniLinksSubscription;

  // https://github.com/flutter/flutter/issues/157244
  Iterable<Peer> _autocompleteOpts = [];
  RdpProfile? _selectedPureRdpProfile;
  Worker? _lastConnectWorker;

  _ConnectionPageState() {
    if (!isWeb) _uniLinksSubscription = listenUniLinks();
    _idController.addListener(() {
      _idEmpty.value = _idController.text.isEmpty;
      if (mounted) setState(() {});
    });
    Get.put<IDTextEditingController>(_idController);
  }

  Future<void> _restoreLastConnectToInput() async {
    if (!isAndroid) {
      final lastRemoteId = await bind.mainGetLastRemoteId();
      if (mounted && lastRemoteId != _idController.id) {
        setState(() {
          _idController.id = lastRemoteId;
        });
      }
      return;
    }
    await RdpManager.instance.loadProfiles();
    final meta = await RdpManager.instance.loadLastConnectMeta();
    if (!mounted) return;
    if (meta != null && (meta['displayAddress'] ?? '').isNotEmpty) {
      final mode = meta['mode'] ?? '';
      final targetId = meta['targetId'] ?? '';
      final displayAddr = meta['displayAddress'] ?? '';
      if (mode == 'rdp') {
        final p = RdpManager.instance.findSavedProfileByPeerId(targetId) ??
            RdpManager.instance.findSavedProfileByInput(displayAddr);
        setState(() {
          _selectedPureRdpProfile = p;
          _idController.id = p?.addressDisplay ?? displayAddr;
        });
        return;
      } else if (targetId.isNotEmpty) {
        setState(() {
          _selectedPureRdpProfile = null;
          _idController.id = targetId;
        });
        return;
      }
    }
    final lastRemoteId = await bind.mainGetLastRemoteId();
    if (mounted && lastRemoteId != _idController.id) {
      setState(() {
        _selectedPureRdpProfile = null;
        _idController.id = lastRemoteId;
      });
    }
  }

  /// Resolve address bar button state for Android:
  /// returns (showRdpBtn, enableRustDeskArrow, matchedPureRdp, dualPeerId)
  (bool, bool, RdpProfile?, String?) _resolveAddressBarMode() {
    if (!isAndroid) return (false, true, null, null);
    final raw = _idController.text.trim();
    final lower = raw.toLowerCase();
    final cleanId = _idController.id.trim();

    // 1. Explicit RDP scheme prefix
    if (lower.startsWith('rdp://') ||
        lower.startsWith('rdptxt://') ||
        lower.startsWith('rdpavi://') ||
        lower.startsWith('rdp302://')) {
      final matched = _selectedPureRdpProfile ??
          RdpManager.instance.findSavedProfileByInput(raw);
      return (true, false, matched, null);
    }

    // 2. Explicitly selected pure-RDP profile still matching text
    if (_selectedPureRdpProfile != null &&
        (_selectedPureRdpProfile!.addressDisplay.toLowerCase() == lower ||
            _selectedPureRdpProfile!.host.toLowerCase() == lower ||
            _selectedPureRdpProfile!.displayTitle.toLowerCase() == lower)) {
      return (true, false, _selectedPureRdpProfile, null);
    }

    // 3. Input matches a saved pure-RDP profile
    final savedPure = RdpManager.instance.findSavedProfileByInput(raw);
    if (savedPure != null) {
      return (true, false, savedPure, null);
    }

    // 4. Input matches a RustDesk peer that also has RDP config (dual config)
    if (cleanId.isNotEmpty && RdpManager.instance.hasPeerRdpConfig(cleanId)) {
      return (true, true, null, cleanId);
    }

    // 5. Empty -> allow opening standalone RDP config dialog
    if (raw.isEmpty) {
      return (true, true, null, null);
    }
    // 6. Existing RustDesk peer or 9/10-digit/custom RustDesk ID -> dual peer / ID tunnel.
    final targetPeerId = cleanId.isNotEmpty ? cleanId : raw;
    final isKnownRustDeskPeer = _allPeersLoader.peers.any(
        (p) => p.id.replaceAll(' ', '') == targetPeerId.replaceAll(' ', ''));
    if (isKnownRustDeskPeer || RdpManager.isRustDeskIdPeer(targetPeerId)) {
      return (true, true, null, targetPeerId);
    }
    // 7. Brand-new direct IP / domain / txt: / 302: / avi: -> save as pure RDP profile
    //    so it is remembered in Recent and editable via three-dots menu.
    return (true, true, null, null);
  }

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(onFocusChanged);
    if (isAndroid) {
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
  }

  Widget _buildDisclaimerBanner() {
    return Container(
      margin: const EdgeInsets.only(top: 8, bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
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
    Provider.of<FfiModel>(context);
    return CustomScrollView(
      slivers: [
        SliverList(
            delegate: SliverChildListDelegate([
          if (!bind.isCustomClient() && !isIOS)
            Obx(() => _buildUpdateUI(stateGlobal.updateUrl.value)),
          _buildDisclaimerBanner(),
          _buildRemoteIDTextField(),
        ])),
        SliverFillRemaining(
          hasScrollBody: true,
          child: PeerTabPage(),
        )
      ],
    ).marginOnly(top: 2, left: 10, right: 10);
  }

  /// Callback for the connect button.
  /// Connects to the selected peer.
  void onConnect() {
    final (_, enableArrow, _, _) = _resolveAddressBarMode();
    if (!enableArrow) return;
    var id = _idController.id;
    if (isAndroid && id.trim().isNotEmpty) {
      RdpManager.instance.saveLastConnectMeta(
        mode: RdpManager.instance.hasPeerRdpConfig(id) ? 'dual' : 'rustdesk',
        targetId: id,
        displayAddress: id,
      );
    }
    connect(context, id);
  }

  Future<void> _onRdpAddressBarPressed() async {
    final (_, _, matchedPure, dualPeerId) = _resolveAddressBarMode();
    if (matchedPure != null) {
      await connectAndroidRdp(context, matchedPure);
      return;
    }
    if (dualPeerId != null) {
      final peer = _allPeersLoader.peers
          .firstWhereOrNull((p) => p.id == dualPeerId);
      final profile = await RdpManager.instance.loadPeerRdpProfile(
        dualPeerId,
        defaultName: peer != null && peer.alias.isNotEmpty
            ? peer.alias
            : (peer?.hostname ?? dualPeerId),
      );
      if (mounted) {
        await connectAndroidRdp(context, profile, peerId: dualPeerId);
      }
      return;
    }
    await _openRdpFromInput(_idEditingController.text);
  }

  Future<void> _openRdpFromInput(String rawInput,
      {bool? forceDnsTxt, bool? forceAvi}) async {
    var input = rawInput.trim();
    var useDnsTxt = forceDnsTxt ?? false;
    var useAvi = forceAvi ?? false;
    var port = 3389;
    final lower0 = input.toLowerCase();
    if (lower0.startsWith('rdpavi://')) {
      input = input.substring(9).trim();
      useAvi = true;
      port = 21120;
    } else if (lower0.startsWith('avi:')) {
      input = input.substring(4).trim();
      useAvi = true;
      port = 21120;
    } else if (lower0.startsWith('rdp://')) {
      input = input.substring(6).trim();
    }
    final lower1 = input.toLowerCase();
    if (lower1.startsWith('rdptxt://')) {
      input = input.substring(9).trim();
      useDnsTxt = true;
    } else if (lower1.startsWith('txt:') || lower1.startsWith('txt：')) {
      input = input.substring(4).trim();
      useDnsTxt = true;
    } else if (lower1.startsWith('dns:')) {
      input = input.substring(4).trim();
      useDnsTxt = true;
    } else if (lower1.startsWith('rdp302://')) {
      input = '302:${input.substring(9).trim()}';
    }
    final is302 = RdpManager.is302Address(input);
    if (!useDnsTxt && !is302 && input.contains(':') && !input.startsWith('[')) {
      final idx = input.lastIndexOf(':');
      final maybePort = int.tryParse(input.substring(idx + 1));
      if (maybePort != null && maybePort > 0 && maybePort <= 65535) {
        input = input.substring(0, idx);
        port = maybePort;
      }
    }
    // Check if an existing saved RDP profile matches this host
    final existing = RdpManager.instance.savedProfiles.firstWhereOrNull(
      (p) =>
          p.host.toLowerCase() == input.toLowerCase() &&
          (useDnsTxt || is302 ? p.useDnsTxt == useDnsTxt : p.port == port),
    );
    if (existing != null && input.isNotEmpty) {
      await connectAndroidRdp(context, existing);
      return;
    }
    final initial = RdpProfile(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      host: input,
      port: port,
      useDnsTxt: useDnsTxt,
      useAviTunnel: useAvi,
    );
    final res = await showRdpConfigDialog(
      context,
      initial: initial,
      title: 'RDP 连接 / 保存',
    );
    if (res == null) return;
    await RdpManager.instance.saveProfile(res.profile);
    if (res.connectNow && mounted) {
      await connectAndroidRdp(context, res.profile);
    }
  }

  Widget _buildRdpProfilesSection() {
    return Obx(() {
      final profiles = RdpManager.instance.savedProfiles;
      if (profiles.isEmpty) return const SizedBox.shrink();
      return Align(
        alignment: Alignment.topCenter,
        child: Container(
          constraints: kMobilePageConstraints,
          margin: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: profiles.map((p) {
              return Card(
                margin: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                child: ListTile(
                  dense: true,
                  leading: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade700,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: const Text(
                      'RDP',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  title: Text(
                    p.displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    '${p.useDnsTxt ? 'DNS TXT: ${p.host}' : '${p.host}:${p.port}'}${p.useAviTunnel ? '  •  AVI' : ''}  •  DPI ${p.dpiScale}%',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                  onTap: () => connectAndroidRdp(context, p),
                  trailing: PopupMenuButton<String>(
                    onSelected: (action) async {
                      if (action == 'edit') {
                        final res = await showRdpConfigDialog(
                          context,
                          initial: p,
                          title: '编辑 RDP 主机',
                        );
                        if (res != null) {
                          await RdpManager.instance.saveProfile(res.profile);
                          if (res.connectNow && mounted) {
                            await connectAndroidRdp(context, res.profile);
                          }
                        }
                      } else if (action == 'delete') {
                        await RdpManager.instance.deleteProfile(p.id);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'edit', child: Text('编辑')),
                      PopupMenuItem(value: 'delete', child: Text('删除')),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
        ),
      );
    });
  }

  void onFocusChanged() {
    _idEmpty.value = _idEditingController.text.isEmpty;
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

  /// UI for self-hosted OTA update (non-intrusive banner, no modal dialog).
  Widget _buildUpdateUI(String updateUrl) {
    if (updateUrl.isEmpty) return const SizedBox.shrink();
    return Obx(() {
      final ota = OtaService.instance;
      final info = ota.latestInfo.value;
      final downloading = ota.isDownloading.value;
      final progress = ota.downloadProgress.value;
      final status = ota.downloadStatus.value;
      final error = ota.downloadError.value;
      final verText = info != null ? ' ${info.version}' : '';
      return Container(
        color: Colors.blue.shade700,
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: downloading ? null : () => ota.startUpdate(),
              child: Row(
                children: [
                  const Icon(Icons.system_update,
                      color: Colors.white, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      downloading
                          ? (status.isNotEmpty ? status : '正在下载$verText...')
                          : '发现新版本$verText · 点击下载更新',
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 14),
                    ),
                  ),
                  if (downloading)
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        minimumSize: const Size(40, 28),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: () => ota.cancelDownload(),
                      child: const Text('取消', style: TextStyle(fontSize: 12)),
                    ),
                ],
              ),
            ),
            if (downloading)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: LinearProgressIndicator(
                  value: progress > 0 ? progress : null,
                  backgroundColor: Colors.white24,
                  valueColor:
                      const AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              ),
            if (!downloading && status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(status,
                    style:
                        const TextStyle(color: Colors.white70, fontSize: 12)),
              ),
            if (error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('下载失败: $error（点击重试）',
                    style: const TextStyle(
                        color: Colors.amberAccent, fontSize: 12)),
              ),
            if (!downloading &&
                info != null &&
                info.changelog.isNotEmpty &&
                error.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  info.changelog,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ),
          ],
        ),
      );
    });
  }

  /// UI for the remote ID TextField.
  /// Search for a peer and connect to it if the id exists.
  Widget _buildRemoteIDTextField() {
    final w = SizedBox(
      height: 84,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
        child: Ink(
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            borderRadius: BorderRadius.all(Radius.circular(13)),
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Container(
                  padding: const EdgeInsets.only(left: 16, right: 16),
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

                        final rdpPeers = isAndroid
                            ? RdpManager.instance.savedProfiles
                                .map((p) => p.toPeer())
                                .toList()
                            : const <Peer>[];
                        final allCandidates = [
                          ...rdpPeers,
                          ..._allPeersLoader.peers,
                        ];
                        _autocompleteOpts = allCandidates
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
                    fieldViewBuilder: (BuildContext context,
                        TextEditingController fieldTextEditingController,
                        FocusNode fieldFocusNode,
                        VoidCallback onFieldSubmitted) {
                      updateTextAndPreserveSelection(
                          fieldTextEditingController, _idController.text);
                      return AutoSizeTextField(
                        controller: fieldTextEditingController,
                        focusNode: fieldFocusNode,
                        minFontSize: 18,
                        autocorrect: false,
                        enableSuggestions: false,
                        keyboardType: TextInputType.visiblePassword,
                        // keyboardType: TextInputType.number,
                        onChanged: (String text) {
                          _selectedPureRdpProfile = null;
                          _idController.id = text;
                        },
                        style: const TextStyle(
                          fontFamily: 'WorkSans',
                          fontWeight: FontWeight.bold,
                          fontSize: 30,
                          color: MyTheme.idColor,
                        ),
                        decoration: InputDecoration(
                          labelText: translate('Remote ID'),
                          // hintText: 'Enter your remote ID',
                          border: InputBorder.none,
                          helperStyle: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                            color: MyTheme.darkGray,
                          ),
                          labelStyle: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 16,
                            letterSpacing: 0.2,
                            color: MyTheme.darkGray,
                          ),
                        ),
                        inputFormatters: [IDTextInputFormatter()],
                        onSubmitted: (_) {
                          onConnect();
                        },
                      );
                    },
                    onSelected: (option) {
                      setState(() {
                        if (isAndroid && RdpManager.isPureRdpPeerId(option.id)) {
                          final p = RdpManager.instance
                              .findSavedProfileByPeerId(option.id);
                          _selectedPureRdpProfile = p;
                          _idController.id = p?.addressDisplay ?? option.hostname;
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
                                            maxWidth: 320,
                                          ),
                                          child: _allPeersLoader
                                                      .peers.isEmpty &&
                                                  !_allPeersLoader.isPeersLoaded
                                              ? Container(
                                                  height: 80,
                                                  child: Center(
                                                      child:
                                                          CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                  )))
                                              : ListView(
                                                  padding:
                                                      EdgeInsets.only(top: 5),
                                                  children: options
                                                      .map((peer) =>
                                                          AutocompletePeerTile(
                                                              onSelect: () =>
                                                                  onSelected(
                                                                      peer),
                                                              peer: peer))
                                                      .toList(),
                                                ))))));
                    },
                  ),
                ),
              ),
              Obx(() => Offstage(
                    offstage: _idEmpty.value,
                    child: IconButton(
                        onPressed: () {
                          setState(() {
                            _selectedPureRdpProfile = null;
                            _idController.clear();
                          });
                        },
                        icon: Icon(Icons.clear, color: MyTheme.darkGray)),
                  )),
              if (isAndroid)
                Obx(() {
                  // Subscribe to RDP config changes
                  RdpManager.instance.peerRdpRevision.value;
                  RdpManager.instance.savedProfiles.length;
                  final (enableRdp, enableRdk, _, _) = _resolveAddressBarMode();
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(48, 40),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            backgroundColor: enableRdk
                                ? Colors.teal.withOpacity(0.16)
                                : Colors.grey.withOpacity(0.12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                              side: BorderSide(
                                color: enableRdk
                                    ? Colors.teal.shade600
                                    : Colors.grey.withOpacity(0.32),
                                width: 0.9,
                              ),
                            ),
                          ),
                          onPressed: enableRdk ? onConnect : null,
                          child: buildRdeskLabel(
                            color: enableRdk
                                ? Colors.teal.shade700
                                : Colors.grey.withOpacity(0.55),
                            fontSize: 13,
                            iconSize: 16.5,
                          ),
                        ),
                        const SizedBox(width: 6),
                        TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(48, 40),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            backgroundColor: enableRdp
                                ? Colors.blue.withOpacity(0.16)
                                : Colors.grey.withOpacity(0.12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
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
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                })
              else
                SizedBox(
                  width: 60,
                  height: 60,
                  child: IconButton(
                    icon: const Icon(Icons.arrow_forward,
                        color: MyTheme.darkGray, size: 45),
                    onPressed: onConnect,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    final child = Column(children: [
      if (isWebDesktop)
        getConnectionPageTitle(context, true)
            .marginOnly(bottom: 10, top: 15, left: 12),
      w
    ]);
    return Align(
        alignment: Alignment.topCenter,
        child: Container(constraints: kMobilePageConstraints, child: child));
  }

  @override
  void dispose() {
    _lastConnectWorker?.dispose();
    _uniLinksSubscription?.cancel();
    _idController.dispose();
    _idFocusNode.removeListener(onFocusChanged);
    _allPeersLoader.clear();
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
}
