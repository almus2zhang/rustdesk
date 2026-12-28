import 'package:flutter_hbb/common/widgets/oneyes_sync_dialog.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:flutter_hbb/common/widgets/setting_widgets.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_home_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart';
import 'package:flutter_hbb/mobile/widgets/dialog.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/printer_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/plugin/manager.dart';
import 'package:flutter_hbb/plugin/widgets/desktop_settings.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:url_launcher/url_launcher_string.dart';

import '../../common/widgets/dialog.dart';
import '../../common/widgets/login.dart';

const double _kTabWidth = 200;
const double _kTabHeight = 42;
const double _kCardFixedWidth = 540;
const double _kCardLeftMargin = 15;
const double _kContentHMargin = 15;
const double _kContentHSubMargin = _kContentHMargin + 33;
const double _kCheckBoxLeftMargin = 10;
const double _kRadioLeftMargin = 10;
const double _kListViewBottomMargin = 15;
const double _kTitleFontSize = 20;
const double _kContentFontSize = 15;
const Color _accentColor = MyTheme.accent;
const String _kSettingPageControllerTag = 'settingPageController';
const String _kSettingPageTabKeyTag = 'settingPageTabKey';

class _TabInfo {
  late final SettingsTabKey key;
  late final String label;
  late final IconData unselected;
  late final IconData selected;
  _TabInfo(this.key, this.label, this.unselected, this.selected);
}

enum SettingsTabKey {
  general,
  safety,
  network,
  display,
  plugin,
  account,
  printer,
  about,
}

class DesktopSettingPage extends StatefulWidget {
  final SettingsTabKey initialTabkey;
  static final List<SettingsTabKey> tabKeys = [
    SettingsTabKey.general,
    if (!isWeb &&
        !bind.isOutgoingOnly() &&
        !bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideSecuritySetting) != 'Y')
      SettingsTabKey.safety,
    if (!bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideNetworkSetting) != 'Y')
      SettingsTabKey.network,
    if (!bind.isIncomingOnly()) SettingsTabKey.display,
    if (!isWeb && !bind.isIncomingOnly() && bind.pluginFeatureIsEnabled())
      SettingsTabKey.plugin,
    if (!bind.isDisableAccount()) SettingsTabKey.account,
    if (isWindows &&
        bind.mainGetBuildinOption(key: kOptionHideRemotePrinterSetting) != 'Y')
      SettingsTabKey.printer,
    SettingsTabKey.about,
  ];

  DesktopSettingPage({Key? key, required this.initialTabkey}) : super(key: key);

  @override
  State<DesktopSettingPage> createState() =>
      _DesktopSettingPageState(initialTabkey);

  static void switch2page(SettingsTabKey page) {
    try {
      int index = tabKeys.indexOf(page);
      if (index == -1) {
        return;
      }
      if (Get.isRegistered<PageController>(tag: _kSettingPageControllerTag)) {
        DesktopTabPage.onAddSetting(initialPage: page);
        PageController controller =
            Get.find<PageController>(tag: _kSettingPageControllerTag);
        Rx<SettingsTabKey> selected =
            Get.find<Rx<SettingsTabKey>>(tag: _kSettingPageTabKeyTag);
        selected.value = page;
        controller.jumpToPage(index);
      } else {
        DesktopTabPage.onAddSetting(initialPage: page);
      }
    } catch (e) {
      debugPrintStack(label: '$e');
    }
  }
}

class _DesktopSettingPageState extends State<DesktopSettingPage>
    with
        TickerProviderStateMixin,
        AutomaticKeepAliveClientMixin,
        WidgetsBindingObserver {
  late PageController controller;
  late Rx<SettingsTabKey> selectedTab;

  @override
  bool get wantKeepAlive => true;

  final RxBool _block = false.obs;
  final RxBool _canBeBlocked = false.obs;
  Timer? _videoConnTimer;

  _DesktopSettingPageState(SettingsTabKey initialTabkey) {
    var initialIndex = DesktopSettingPage.tabKeys.indexOf(initialTabkey);
    if (initialIndex == -1) {
      initialIndex = 0;
    }
    selectedTab = DesktopSettingPage.tabKeys[initialIndex].obs;
    Get.put<Rx<SettingsTabKey>>(selectedTab, tag: _kSettingPageTabKeyTag);
    controller = PageController(initialPage: initialIndex);
    Get.put<PageController>(controller, tag: _kSettingPageControllerTag);
    controller.addListener(() {
      if (controller.page != null) {
        int page = controller.page!.toInt();
        if (page < DesktopSettingPage.tabKeys.length) {
          selectedTab.value = DesktopSettingPage.tabKeys[page];
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _videoConnTimer =
        periodic_immediate(Duration(milliseconds: 1000), () async {
      if (!mounted) {
        return;
      }
      _canBeBlocked.value = await canBeBlocked();
    });
  }

  @override
  void dispose() {
    super.dispose();
    Get.delete<PageController>(tag: _kSettingPageControllerTag);
    Get.delete<RxInt>(tag: _kSettingPageTabKeyTag);
    WidgetsBinding.instance.removeObserver(this);
    _videoConnTimer?.cancel();
  }

  List<_TabInfo> _settingTabs() {
    final List<_TabInfo> settingTabs = <_TabInfo>[];
    for (final tab in DesktopSettingPage.tabKeys) {
      switch (tab) {
        case SettingsTabKey.general:
          settingTabs.add(_TabInfo(
              tab, 'General', Icons.settings_outlined, Icons.settings));
          break;
        case SettingsTabKey.safety:
          settingTabs.add(_TabInfo(tab, 'Security',
              Icons.enhanced_encryption_outlined, Icons.enhanced_encryption));
          break;
        case SettingsTabKey.network:
          settingTabs
              .add(_TabInfo(tab, 'Network', Icons.link_outlined, Icons.link));
          break;
        case SettingsTabKey.display:
          settingTabs.add(_TabInfo(tab, 'Display',
              Icons.desktop_windows_outlined, Icons.desktop_windows));
          break;
        case SettingsTabKey.plugin:
          settingTabs.add(_TabInfo(
              tab, 'Plugin', Icons.extension_outlined, Icons.extension));
          break;
        case SettingsTabKey.account:
          settingTabs.add(
              _TabInfo(tab, 'Account', Icons.person_outline, Icons.person));
          break;
        case SettingsTabKey.printer:
          settingTabs
              .add(_TabInfo(tab, 'Printer', Icons.print_outlined, Icons.print));
          break;
        case SettingsTabKey.about:
          settingTabs
              .add(_TabInfo(tab, 'About', Icons.info_outline, Icons.info));
          break;
      }
    }
    return settingTabs;
  }

  List<Widget> _children() {
    final children = List<Widget>.empty(growable: true);
    for (final tab in DesktopSettingPage.tabKeys) {
      switch (tab) {
        case SettingsTabKey.general:
          children.add(const _General());
          break;
        case SettingsTabKey.safety:
          children.add(const _Safety());
          break;
        case SettingsTabKey.network:
          children.add(const _Network());
          break;
        case SettingsTabKey.display:
          children.add(const _Display());
          break;
        case SettingsTabKey.plugin:
          children.add(const _Plugin());
          break;
        case SettingsTabKey.account:
          children.add(const _Account());
          break;
        case SettingsTabKey.printer:
          children.add(const _Printer());
          break;
        case SettingsTabKey.about:
          children.add(const _About());
          break;
      }
    }
    return children;
  }

  final TextEditingController _unlockPwdCtrl = TextEditingController();

  Widget _buildBlock({required List<Widget> children}) {
    // check both mouseMoveTime and videoConnCount
    return Obx(() {
      if (stateGlobal.videoConnCount <= 0 &&
          stateGlobal.settingsUnlockedByPassword.value) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          stateGlobal.settingsUnlockedByPassword.value = false;
        });
      }
      final videoConnBlock = _canBeBlocked.value &&
          stateGlobal.videoConnCount > 0 &&
          !stateGlobal.settingsUnlockedByPassword.value;
      final hasUnlockPwd = bind
          .mainGetOptionSync(key: 'settings-unlock-password')
          .trim()
          .isNotEmpty;
      return Stack(children: [
        buildRemoteBlock(
          block: _block,
          mask: false,
          use: canBeBlocked,
          child: preventMouseKeyBuilder(
            child: Row(children: children),
            block: videoConnBlock,
          ),
        ),
        if (videoConnBlock)
          Container(
            color: Colors.black.withOpacity(0.55),
            alignment: Alignment.center,
            child: hasUnlockPwd
                ? Card(
                    elevation: 6,
                    child: Container(
                      width: 340,
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Text(
                            '远程连接中，设置已锁定',
                            style: TextStyle(
                                fontSize: 15, fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            '输入预先设置的「设置密码」后可解锁修改设置：',
                            style: TextStyle(fontSize: 12.5, color: Colors.grey),
                          ),
                          const SizedBox(height: 12),
                          TextField(
                            controller: _unlockPwdCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              border: OutlineInputBorder(),
                              isDense: true,
                              labelText: '设置密码',
                            ),
                            onSubmitted: (_) => _tryUnlockSettings(),
                          ),
                          const SizedBox(height: 12),
                          ElevatedButton(
                            onPressed: _tryUnlockSettings,
                            child: const Text('解锁设置'),
                          ),
                        ],
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          )
      ]);
    });
  }

  void _tryUnlockSettings() {
    final saved =
        bind.mainGetOptionSync(key: 'settings-unlock-password').trim();
    if (saved.isNotEmpty && _unlockPwdCtrl.text == saved) {
      _unlockPwdCtrl.clear();
      stateGlobal.settingsUnlockedByPassword.value = true;
      _canBeBlocked.value = false;
      _block.value = false;
      showToast('设置已解锁，当前会话可修改被控端设置');
    } else {
      showToast('设置密码错误');
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.background,
      body: _buildBlock(
        children: <Widget>[
          SizedBox(
            width: _kTabWidth,
            child: Column(
              children: [
                _header(context),
                Flexible(child: _listView(tabs: _settingTabs())),
              ],
            ),
          ),
          const VerticalDivider(width: 1),
          Expanded(
            child: Container(
              color: Theme.of(context).scaffoldBackgroundColor,
              child: PageView(
                controller: controller,
                physics: NeverScrollableScrollPhysics(),
                children: _children(),
              ),
            ),
          )
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    final settingsText = Text(
      translate('Settings'),
      textAlign: TextAlign.left,
      style: const TextStyle(
        color: _accentColor,
        fontSize: _kTitleFontSize,
        fontWeight: FontWeight.w400,
      ),
    );
    return Row(
      children: [
        if (isWeb)
          IconButton(
            onPressed: () {
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
            },
            icon: Icon(Icons.arrow_back),
          ).marginOnly(left: 5),
        if (isWeb)
          SizedBox(
            height: 62,
            child: Align(
              alignment: Alignment.center,
              child: settingsText,
            ),
          ).marginOnly(left: 20),
        if (!isWeb)
          SizedBox(
            height: 62,
            child: settingsText,
          ).marginOnly(left: 20, top: 10),
        const Spacer(),
      ],
    );
  }

  Widget _listView({required List<_TabInfo> tabs}) {
    final scrollController = ScrollController();
    return ListView(
      controller: scrollController,
      children: tabs.map((tab) => _listItem(tab: tab)).toList(),
    );
  }

  Widget _listItem({required _TabInfo tab}) {
    return Obx(() {
      bool selected = tab.key == selectedTab.value;
      return SizedBox(
        width: _kTabWidth,
        height: _kTabHeight,
        child: InkWell(
          onTap: () {
            if (selectedTab.value != tab.key) {
              int index = DesktopSettingPage.tabKeys.indexOf(tab.key);
              if (index == -1) {
                return;
              }
              controller.jumpToPage(index);
            }
            selectedTab.value = tab.key;
          },
          child: Row(children: [
            Container(
              width: 4,
              height: _kTabHeight * 0.7,
              color: selected ? _accentColor : null,
            ),
            Icon(
              selected ? tab.selected : tab.unselected,
              color: selected ? _accentColor : null,
              size: 20,
            ).marginOnly(left: 13, right: 10),
            Text(
              translate(tab.label),
              style: TextStyle(
                  color: selected ? _accentColor : null,
                  fontWeight: FontWeight.w400,
                  fontSize: _kContentFontSize),
            ),
          ]),
        ),
      );
    });
  }
}

//#region pages

class _General extends StatefulWidget {
  const _General({Key? key}) : super(key: key);

  @override
  State<_General> createState() => _GeneralState();
}

class _GeneralState extends State<_General> {
  final RxBool serviceStop =
      isWeb ? RxBool(false) : Get.find<RxBool>(tag: 'stop-service');
  RxBool serviceBtnEnabled = true.obs;

  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    return ListView(
      controller: scrollController,
      children: [
        if (!isWeb) service(),
        theme(),
        _Card(title: 'Language', children: [language()]),
        if (!isWeb) hwcodec(),
        if (!isWeb) audio(context),
        if (!isWeb) record(context),
        if (!isWeb) WaylandCard(),
        other()
      ],
    ).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget theme() {
    final current = MyTheme.getThemeModePreference().toShortString();
    onChanged(String value) async {
      await MyTheme.changeDarkMode(MyTheme.themeModeFromString(value));
      setState(() {});
    }

    final isOptFixed = isOptionFixed(kCommConfKeyTheme);
    return _Card(title: 'Theme', children: [
      _Radio<String>(context,
          value: 'light',
          groupValue: current,
          label: 'Light',
          onChanged: isOptFixed ? null : onChanged),
      _Radio<String>(context,
          value: 'dark',
          groupValue: current,
          label: 'Dark',
          onChanged: isOptFixed ? null : onChanged),
      _Radio<String>(context,
          value: 'system',
          groupValue: current,
          label: 'Follow System',
          onChanged: isOptFixed ? null : onChanged),
    ]);
  }

  Widget service() {
    if (bind.isOutgoingOnly()) {
      return const Offstage();
    }

    final hideStopService =
        bind.mainGetBuildinOption(key: kOptionHideStopService) == 'Y';

    return Obx(() {
      if (hideStopService && !serviceStop.value) {
        return const Offstage();
      }

      return _Card(title: 'Service', children: [
        _Button(serviceStop.value ? 'Start' : 'Stop', () {
          () async {
            if (serviceStop.value) {
              if (!await showStartServiceSecurityWarning(context)) return;
            }
            serviceBtnEnabled.value = false;
            await start_service(serviceStop.value);
            // enable the button after 1 second
            Future.delayed(const Duration(seconds: 1), () {
              serviceBtnEnabled.value = true;
            });
          }();
        }, enabled: serviceBtnEnabled.value)
      ]);
    });
  }

  Widget other() {
    final showAutoUpdate = isWindows && bind.mainIsInstalled();
    final children = <Widget>[
      if (!isWeb && !bind.isIncomingOnly())
        _OptionCheckBox(context, 'Confirm before closing multiple tabs',
            kOptionEnableConfirmClosingTabs,
            isServer: false),
      _OptionCheckBox(context, 'Adaptive bitrate', kOptionEnableAbr),
      if (!isWeb) wallpaper(),
      if (!isWeb && !bind.isIncomingOnly()) ...[
        _OptionCheckBox(
          context,
          'Open connection in new tab',
          kOptionOpenNewConnInTabs,
          isServer: false,
        ),
        // though this is related to GUI, but opengl problem affects all users, so put in config rather than local
        if (isLinux)
          Tooltip(
            message: translate('software_render_tip'),
            child: _OptionCheckBox(
              context,
              "Always use software rendering",
              kOptionAllowAlwaysSoftwareRender,
            ),
          ),
        if (!isWeb)
          Tooltip(
            message: translate('texture_render_tip'),
            child: _OptionCheckBox(
              context,
              "Use texture rendering",
              kOptionTextureRender,
              optGetter: bind.mainGetUseTextureRender,
              optSetter: (k, v) async =>
                  await bind.mainSetLocalOption(key: k, value: v ? 'Y' : 'N'),
            ),
          ),
        if (isWindows)
          Tooltip(
            message: translate('d3d_render_tip'),
            child: _OptionCheckBox(
              context,
              "Use D3D rendering",
              kOptionD3DRender,
              isServer: false,
            ),
          ),
        if (!isWeb && !bind.isCustomClient())
          _OptionCheckBox(
            context,
            'Check for software update on startup',
            kOptionEnableCheckUpdate,
            isServer: false,
          ),
        if (showAutoUpdate)
          _OptionCheckBox(
            context,
            'Auto update',
            kOptionAllowAutoUpdate,
            isServer: true,
          ),
        if (isWindows && !bind.isOutgoingOnly())
          _OptionCheckBox(
            context,
            'Capture screen using DirectX',
            kOptionDirectxCapture,
          ),
        if (!bind.isIncomingOnly()) ...[
          _OptionCheckBox(
            context,
            'Enable UDP hole punching',
            kOptionEnableUdpPunch,
            isServer: false,
          ),
          _OptionCheckBox(
            context,
            'Enable IPv6 P2P connection',
            kOptionEnableIpv6Punch,
            isServer: false,
          ),
        ],
      ],
    ];

    // Add client-side wakelock option for desktop platforms
    if (!bind.isIncomingOnly()) {
      children.add(_OptionCheckBox(
        context,
        'keep-awake-during-outgoing-sessions-label',
        kOptionKeepAwakeDuringOutgoingSessions,
        isServer: false,
      ));
    }

    if (!isWeb && bind.mainShowOption(key: kOptionAllowLinuxHeadless)) {
      children.add(_OptionCheckBox(
          context, 'Allow linux headless', kOptionAllowLinuxHeadless));
    }
    if (!bind.isDisableAccount()) {
      children.add(_OptionCheckBox(
        context,
        'note-at-conn-end-tip',
        kOptionAllowAskForNoteAtEndOfConnection,
        isServer: false,
        optSetter: (key, value) async {
          if (value && !gFFI.userModel.isLogin) {
            final res = await loginDialog();
            if (res != true) return;
          }
          await mainSetLocalBoolOption(key, value);
        },
      ));
    }
    if (isWindows) {
      const driverKeys = ['auto', 'vdd', 'amyuni'];
      final driver = bind.mainGetOptionSync(key: kOptionUsbDisplayDriver);
      final currentDriver =
          driverKeys.contains(driver) ? driver : driverKeys.first;
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: _kContentHMargin, vertical: 4),
          child: Row(
            children: [
              Text(translate('Virtual display driver')),
              const SizedBox(width: 12),
              ComboBox(
                keys: driverKeys,
                values: [translate('Auto'), 'VDD', 'Amyuni'],
                initialKey: currentDriver,
                onChanged: (key) async {
                  await bind.mainSetOption(
                      key: kOptionUsbDisplayDriver, value: key);
                  setState(() {});
                },
              ),
              if (currentDriver == 'vdd' || currentDriver == 'auto') ...[
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 6),
                    minimumSize: const Size(0, 32),
                    side: BorderSide(
                        color: Theme.of(context)
                            .colorScheme
                            .primary
                            .withOpacity(0.5)),
                  ),
                  icon: const Icon(Icons.help_outline, size: 16),
                  label: Text(
                    localeName.startsWith('zh') ? 'VDD 配置指南' : 'VDD Guide',
                    style: const TextStyle(fontSize: 12),
                  ),
                  onPressed: () => showVddGuideDialog(context),
                ),
                if (isWindows) ...[
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      minimumSize: const Size(0, 32),
                    ),
                    icon: const Icon(Icons.download_for_offline_outlined, size: 16),
                    label: Text(
                      localeName.startsWith('zh') ? '安装/更新驱动' : 'Install Driver',
                      style: const TextStyle(fontSize: 12),
                    ),
                    onPressed: () async {
                      await bind.mainSetCommon(key: 'install-vdd', value: '');
                    },
                  ),
                  if (currentDriver == 'vdd') ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        minimumSize: const Size(0, 32),
                      ),
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: Text(
                        localeName.startsWith('zh') ? '卸载驱动' : 'Uninstall Driver',
                        style: const TextStyle(fontSize: 12),
                      ),
                      onPressed: () async {
                        await bind.mainSetCommon(key: 'uninstall-vdd', value: '');
                      },
                    ),
                  ],
                ],
              ],
            ],
          ),
        ),
      );
      if (currentDriver == 'vdd') {
        final vddPath = bind.mainGetOptionSync(key: kOptionVddSettingsPath);
        final defaultVddPath = r'C:\VirtualDisplayDriver\vdd_settings.xml';
        final displayPath = vddPath.isNotEmpty ? vddPath : defaultVddPath;
        children.add(
          Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: _kContentHMargin, vertical: 4),
            child: Row(
              children: [
                Text(translate('VDD settings path')),
                const SizedBox(width: 12),
                Expanded(
                  child: Tooltip(
                    message: displayPath,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 6),
                      decoration: BoxDecoration(
                        border: Border.all(
                            color: Theme.of(context)
                                .colorScheme
                                .outline
                                .withOpacity(0.3)),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        displayPath,
                        style: const TextStyle(fontSize: 12),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: () async {
                    FilePickerResult? result =
                        await FilePicker.platform.pickFiles(
                      type: FileType.custom,
                      allowedExtensions: ['xml'],
                      dialogTitle: localeName.startsWith('zh')
                          ? '选择 vdd_settings.xml 文件'
                          : 'Select vdd_settings.xml',
                    );
                    if (result != null && result.files.single.path != null) {
                      await bind.mainSetOption(
                          key: kOptionVddSettingsPath,
                          value: result.files.single.path!);
                      setState(() {});
                    }
                  },
                  child: Text(translate('Browse file')),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: () async {
                    String? dir = await FilePicker.platform.getDirectoryPath(
                      dialogTitle: localeName.startsWith('zh')
                          ? '选择 VDD 驱动所在目录'
                          : 'Select VDD folder',
                    );
                    if (dir != null) {
                      await bind.mainSetOption(
                          key: kOptionVddSettingsPath, value: dir);
                      setState(() {});
                    }
                  },
                  child: Text(translate('Browse folder')),
                ),
                if (vddPath.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  TextButton(
                    onPressed: () async {
                      await bind.mainSetOption(
                          key: kOptionVddSettingsPath, value: '');
                      setState(() {});
                    },
                    child: Text(translate('Default')),
                  ),
                ],
              ],
            ),
          ),
        );
      }
    }
    return _Card(title: 'Other', children: children);
  }

  Widget wallpaper() {
    if (bind.isOutgoingOnly()) {
      return const Offstage();
    }

    return futureBuilder(future: () async {
      final support = await bind.mainSupportRemoveWallpaper();
      return support;
    }(), hasData: (data) {
      if (data is bool && data == true) {
        bool value = mainGetBoolOptionSync(kOptionAllowRemoveWallpaper);
        return Row(
          children: [
            Flexible(
              child: _OptionCheckBox(
                context,
                'Remove wallpaper during incoming sessions',
                kOptionAllowRemoveWallpaper,
                update: (bool v) {
                  setState(() {});
                },
              ),
            ),
            if (value)
              _CountDownButton(
                text: 'Test',
                second: 5,
                onPressed: () {
                  bind.mainTestWallpaper(second: 5);
                },
              )
          ],
        );
      }

      return Offstage();
    });
  }

  Widget hwcodec() {
    final hwcodec = bind.mainHasHwcodec();
    final vram = bind.mainHasVram();
    return Offstage(
      offstage: !(hwcodec || vram),
      child: _Card(title: 'Hardware Codec', children: [
        _OptionCheckBox(
          context,
          'Enable hardware codec',
          kOptionEnableHwcodec,
          update: (bool v) {
            if (v) {
              bind.mainCheckHwcodec();
            }
          },
        )
      ]),
    );
  }

  Widget audio(BuildContext context) {
    if (bind.isOutgoingOnly()) {
      return const Offstage();
    }

    builder(devices, currentDevice, setDevice) {
      final child = ComboBox(
        keys: devices,
        values: devices,
        initialKey: currentDevice,
        onChanged: (key) async {
          setDevice(key);
          setState(() {});
        },
      ).marginOnly(left: _kContentHMargin);
      return Column(
        children: [
          _Card(title: 'Audio Input Device', children: [child]),
          if (!isWeb)
            _Card(
              title: '远程麦克风 / 虚拟声卡',
              children: [
                _OptionCheckBox(
                  context,
                  '自动接听控制端麦克风（免确认直接接收语音输入）',
                  'auto-accept-voice-call',
                ),
                futureBuilder(
                  future: () async {
                    final raw = await bind.mainGetCommon(
                        key: 'audio-output-devices');
                    try {
                      return (jsonDecode(raw) as List<dynamic>)
                          .map((e) => e.toString())
                          .toList();
                    } catch (_) {
                      return <String>[];
                    }
                  }(),
                  hasData: (data) {
                    final outDevices = data as List<String>;
                    final curOut = bind
                        .mainGetOptionSync(key: 'voice-call-output-device');
                    final keys = <String>['', ...outDevices];
                    final values = <String>[
                      '系统默认播放设备',
                      ...outDevices,
                    ];
                    if (curOut.isNotEmpty && !keys.contains(curOut)) {
                      keys.add(curOut);
                      values.add(curOut);
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Padding(
                          padding: EdgeInsets.only(
                              left: _kContentHMargin, top: 4, bottom: 4),
                          child: Text(
                            '语音输入目标设备（选 CABLE Input 可直接转到虚拟麦克风）',
                            style:
                                TextStyle(fontSize: 12, color: Colors.grey),
                          ),
                        ),
                        ComboBox(
                          keys: keys,
                          values: values,
                          initialKey: curOut,
                          onChanged: (val) async {
                            await bind.mainSetOption(
                              key: 'voice-call-output-device',
                              value: val,
                            );
                            setState(() {});
                          },
                        ).marginOnly(left: _kContentHMargin),
                      ],
                    );
                  },
                ),
              ],
            ),
        ],
      );
    }

    return AudioInput(builder: builder, isCm: false, isVoiceCall: false);
  }

  Widget record(BuildContext context) {
    final showRootDir = isWindows && bind.mainIsInstalled();
    return futureBuilder(future: () async {
      String user_dir = bind.mainVideoSaveDirectory(root: false);
      String root_dir =
          showRootDir ? bind.mainVideoSaveDirectory(root: true) : '';
      bool user_dir_exists = await Directory(user_dir).exists();
      bool root_dir_exists =
          showRootDir ? await Directory(root_dir).exists() : false;
      return {
        'user_dir': user_dir,
        'root_dir': root_dir,
        'user_dir_exists': user_dir_exists,
        'root_dir_exists': root_dir_exists,
      };
    }(), hasData: (data) {
      Map<String, dynamic> map = data as Map<String, dynamic>;
      String user_dir = map['user_dir']!;
      String root_dir = map['root_dir']!;
      bool root_dir_exists = map['root_dir_exists']!;
      bool user_dir_exists = map['user_dir_exists']!;
      return _Card(title: 'Recording', children: [
        if (!bind.isOutgoingOnly())
          _OptionCheckBox(context, 'Automatically record incoming sessions',
              kOptionAllowAutoRecordIncoming),
        if (!bind.isIncomingOnly())
          _OptionCheckBox(context, 'Automatically record outgoing sessions',
              kOptionAllowAutoRecordOutgoing,
              isServer: false),
        if (showRootDir && !bind.isOutgoingOnly())
          Row(
            children: [
              Text(
                  '${translate(bind.isIncomingOnly() ? "Directory" : "Incoming")}:'),
              Expanded(
                child: GestureDetector(
                    onTap: root_dir_exists
                        ? () => launchUrl(Uri.file(root_dir))
                        : null,
                    child: Text(
                      root_dir,
                      softWrap: true,
                      style: root_dir_exists
                          ? const TextStyle(
                              decoration: TextDecoration.underline)
                          : null,
                    )).marginOnly(left: 10),
              ),
            ],
          ).marginOnly(left: _kContentHMargin),
        if (!(showRootDir && bind.isIncomingOnly()))
          Row(
            children: [
              Text(
                  '${translate((showRootDir && !bind.isOutgoingOnly()) ? "Outgoing" : "Directory")}:'),
              Expanded(
                child: GestureDetector(
                    onTap: user_dir_exists
                        ? () => launchUrl(Uri.file(user_dir))
                        : null,
                    child: Text(
                      user_dir,
                      softWrap: true,
                      style: user_dir_exists
                          ? const TextStyle(
                              decoration: TextDecoration.underline)
                          : null,
                    )).marginOnly(left: 10),
              ),
              ElevatedButton(
                      onPressed: isOptionFixed(kOptionVideoSaveDirectory)
                          ? null
                          : () async {
                              String? initialDirectory;
                              if (await Directory.fromUri(
                                      Uri.directory(user_dir))
                                  .exists()) {
                                initialDirectory = user_dir;
                              }
                              String? selectedDirectory =
                                  await FilePicker.platform.getDirectoryPath(
                                      initialDirectory: initialDirectory);
                              if (selectedDirectory != null) {
                                await bind.mainSetLocalOption(
                                    key: kOptionVideoSaveDirectory,
                                    value: selectedDirectory);
                                setState(() {});
                              }
                            },
                      child: Text(translate('Change')))
                  .marginOnly(left: 5),
            ],
          ).marginOnly(left: _kContentHMargin),
      ]);
    });
  }

  Widget language() {
    return futureBuilder(future: () async {
      String langs = await bind.mainGetLangs();
      return {'langs': langs};
    }(), hasData: (res) {
      Map<String, String> data = res as Map<String, String>;
      List<dynamic> langsList = jsonDecode(data['langs']!);
      Map<String, String> langsMap = {for (var v in langsList) v[0]: v[1]};
      List<String> keys = langsMap.keys.toList();
      List<String> values = langsMap.values.toList();
      keys.insert(0, defaultOptionLang);
      values.insert(0, translate('Default'));
      String currentKey = bind.mainGetLocalOption(key: kCommConfKeyLang);
      if (!keys.contains(currentKey)) {
        currentKey = defaultOptionLang;
      }
      final isOptFixed = isOptionFixed(kCommConfKeyLang);
      return ComboBox(
        keys: keys,
        values: values,
        initialKey: currentKey,
        onChanged: (key) async {
          await bind.mainSetLocalOption(key: kCommConfKeyLang, value: key);
          if (isWeb) reloadCurrentWindow();
          if (!isWeb) reloadAllWindows();
          if (!isWeb) bind.mainChangeLanguage(lang: key);
        },
        enabled: !isOptFixed,
      ).marginOnly(left: _kContentHMargin);
    });
  }
}

enum _AccessMode {
  custom,
  full,
  view,
}

class _Safety extends StatefulWidget {
  const _Safety({Key? key}) : super(key: key);

  @override
  State<_Safety> createState() => _SafetyState();
}

class _SafetyState extends State<_Safety> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  bool locked = bind.mainIsInstalled();
  final scrollController = ScrollController();

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return SingleChildScrollView(
        controller: scrollController,
        child: Column(
          children: [
            _lock(locked, 'Unlock Security Settings', () {
              locked = false;
              setState(() => {});
            }),
            preventMouseKeyBuilder(
              block: locked,
              child: Column(children: [
                permissions(context),
                password(context),
                _Card(title: '2FA', children: [tfa()]),
                if (!isChangeIdDisabled())
                  _Card(title: 'ID', children: [changeId()]),
                more(context),
              ]),
            ),
          ],
        )).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget tfa() {
    bool enabled = !locked;
    // Simple temp wrapper for PR check
    tmpWrapper() {
      RxBool has2fa = bind.mainHasValid2FaSync().obs;
      RxBool hasBot = bind.mainHasValidBotSync().obs;
      update() async {
        has2fa.value = bind.mainHasValid2FaSync();
        setState(() {});
      }

      onChanged(bool? checked) async {
        if (checked == false) {
          CommonConfirmDialog(
              gFFI.dialogManager, translate('cancel-2fa-confirm-tip'), () {
            change2fa(callback: update);
          });
        } else {
          change2fa(callback: update);
        }
      }

      final tfa = GestureDetector(
        child: InkWell(
          child: Obx(() => Row(
                children: [
                  Checkbox(
                          value: has2fa.value,
                          onChanged: enabled ? onChanged : null)
                      .marginOnly(right: 5),
                  Expanded(
                      child: Text(
                    translate('enable-2fa-title'),
                    style:
                        TextStyle(color: disabledTextColor(context, enabled)),
                  ))
                ],
              )),
        ),
        onTap: () {
          onChanged(!has2fa.value);
        },
      ).marginOnly(left: _kCheckBoxLeftMargin);
      if (!has2fa.value) {
        return tfa;
      }
      updateBot() async {
        hasBot.value = bind.mainHasValidBotSync();
        setState(() {});
      }

      onChangedBot(bool? checked) async {
        if (checked == false) {
          CommonConfirmDialog(
              gFFI.dialogManager, translate('cancel-bot-confirm-tip'), () {
            changeBot(callback: updateBot);
          });
        } else {
          changeBot(callback: updateBot);
        }
      }

      final bot = GestureDetector(
        child: Tooltip(
          waitDuration: Duration(milliseconds: 300),
          message: translate("enable-bot-tip"),
          child: InkWell(
              child: Obx(() => Row(
                    children: [
                      Checkbox(
                              value: hasBot.value,
                              onChanged: enabled ? onChangedBot : null)
                          .marginOnly(right: 5),
                      Expanded(
                          child: Text(
                        translate('Telegram bot'),
                        style: TextStyle(
                            color: disabledTextColor(context, enabled)),
                      ))
                    ],
                  ))),
        ),
        onTap: () {
          onChangedBot(!hasBot.value);
        },
      ).marginOnly(left: _kCheckBoxLeftMargin + 30);

      final trust = Row(
        children: [
          Flexible(
            child: Tooltip(
              waitDuration: Duration(milliseconds: 300),
              message: translate("enable-trusted-devices-tip"),
              child: _OptionCheckBox(context, "Enable trusted devices",
                  kOptionEnableTrustedDevices,
                  enabled: !locked, update: (v) {
                setState(() {});
              }),
            ),
          ),
          if (mainGetBoolOptionSync(kOptionEnableTrustedDevices))
            ElevatedButton(
                onPressed: locked
                    ? null
                    : () {
                        manageTrustedDeviceDialog();
                      },
                child: Text(translate('Manage trusted devices')))
        ],
      ).marginOnly(left: 30);

      return Column(
        children: [tfa, bot, trust],
      );
    }

    return tmpWrapper();
  }

  Widget changeId() {
    return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: Consumer<ServerModel>(builder: ((context, model, child) {
          return _Button('Change ID', changeIdDialog,
              enabled: !locked && model.connectStatus > 0);
        })));
  }

  Widget permissions(context) {
    bool enabled = !locked;
    // Simple temp wrapper for PR check
    tmpWrapper() {
      String accessMode = bind.mainGetOptionSync(key: kOptionAccessMode);
      _AccessMode mode;
      if (accessMode == 'full') {
        mode = _AccessMode.full;
      } else if (accessMode == 'view') {
        mode = _AccessMode.view;
      } else {
        mode = _AccessMode.custom;
      }
      String initialKey;
      bool? fakeValue;
      switch (mode) {
        case _AccessMode.custom:
          initialKey = '';
          fakeValue = null;
          break;
        case _AccessMode.full:
          initialKey = 'full';
          fakeValue = true;
          break;
        case _AccessMode.view:
          initialKey = 'view';
          fakeValue = false;
          break;
      }

      return _Card(title: 'Permissions', children: [
        ComboBox(
            keys: [
              defaultOptionAccessMode,
              'full',
              'view',
            ],
            values: [
              translate('Custom'),
              translate('Full Access'),
              translate('Screen Share'),
            ],
            enabled: enabled && !isOptionFixed(kOptionAccessMode),
            initialKey: initialKey,
            onChanged: (mode) async {
              await bind.mainSetOption(key: kOptionAccessMode, value: mode);
              setState(() {});
            }).marginOnly(left: _kContentHMargin),
        Column(
          children: [
            _OptionCheckBox(
                context, 'Enable keyboard/mouse', kOptionEnableKeyboard,
                enabled: enabled, fakeValue: fakeValue),
            if (isWindows)
              _OptionCheckBox(
                  context, 'Enable remote printer', kOptionEnableRemotePrinter,
                  enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(context, 'Enable clipboard', kOptionEnableClipboard,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable file transfer', kOptionEnableFileTransfer,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(context, 'Enable audio', kOptionEnableAudio,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(context, 'Enable camera', kOptionEnableCamera,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(context, 'Enable terminal', kOptionEnableTerminal,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable TCP tunneling', kOptionEnableTunnel,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable remote restart', kOptionEnableRemoteRestart,
                enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable recording session', kOptionEnableRecordSession,
                enabled: enabled, fakeValue: fakeValue),
            if (isWindows)
              _OptionCheckBox(context, 'Enable blocking user input',
                  kOptionEnableBlockInput,
                  enabled: enabled, fakeValue: fakeValue),
            if (bind.mainSupportedPrivacyModeImpls() != '[]')
              _OptionCheckBox(
                  context, 'Enable privacy mode', kOptionEnablePrivacyMode,
                  enabled: enabled, fakeValue: fakeValue),
            _OptionCheckBox(
                context, 'Enable remote configuration modification',
                kOptionAllowRemoteConfigModification,
                enabled: enabled,
                fakeValue: fakeValue, update: (v) async {
              if (v &&
                  bind.mainGetOptionSync(key: kSettingsUnlockPasswordOption)
                      .trim()
                      .isEmpty) {
                await showSetSettingsUnlockPasswordDialog(context);
                setState(() {});
              }
            }),
          ],
        ),
      ]);
    }

    return tmpWrapper();
  }

  Widget password(BuildContext context) {
    return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: Consumer<ServerModel>(builder: ((context, model, child) {
          List<String> passwordKeys = [
            kUseTemporaryPassword,
            kUsePermanentPassword,
            kUseBothPasswords,
          ];
          List<String> passwordValues = [
            translate('Use one-time password'),
            translate('Use permanent password'),
            translate('Use both passwords'),
          ];
          bool tmpEnabled = model.verificationMethod != kUsePermanentPassword;
          bool permEnabled = model.verificationMethod != kUseTemporaryPassword;
          String currentValue =
              passwordValues[passwordKeys.indexOf(model.verificationMethod)];
          List<Widget> radios = passwordValues
              .map((value) => _Radio<String>(
                    context,
                    value: value,
                    groupValue: currentValue,
                    label: value,
                    onChanged: locked
                        ? null
                        : ((value) async {
                            callback() async {
                              await model.setVerificationMethod(
                                  passwordKeys[passwordValues.indexOf(value)]);
                              await model.updatePasswordModel();
                            }

                            if (value ==
                                    passwordValues[passwordKeys
                                        .indexOf(kUsePermanentPassword)] &&
                                (await bind.mainGetCommon(
                                        key: "permanent-password-set")) !=
                                    "true") {
                              if (isChangePermanentPasswordDisabled()) {
                                await callback();
                                return;
                              }
                              setPasswordDialog(notEmptyCallback: callback);
                            } else {
                              await callback();
                            }
                          }),
                  ))
              .toList();

          var onChanged = tmpEnabled && !locked
              ? (value) {
                  if (value != null) {
                    () async {
                      await model.setTemporaryPasswordLength(value.toString());
                      await model.updatePasswordModel();
                    }();
                  }
                }
              : null;
          List<Widget> lengthRadios = ['6', '8', '10']
              .map((value) => GestureDetector(
                    child: Row(
                      children: [
                        Radio(
                            value: value,
                            groupValue: model.temporaryPasswordLength,
                            onChanged: onChanged),
                        Text(
                          value,
                          style: TextStyle(
                              color: disabledTextColor(
                                  context, onChanged != null)),
                        ),
                      ],
                    ).paddingOnly(right: 10),
                    onTap: () => onChanged?.call(value),
                  ))
              .toList();

          final isOptFixedNumOTP =
              isOptionFixed(kOptionAllowNumericOneTimePassword);
          final isNumOPTChangable = !isOptFixedNumOTP && tmpEnabled && !locked;
          final numericOneTimePassword = GestureDetector(
            child: InkWell(
                child: Row(
              children: [
                Checkbox(
                        value: model.allowNumericOneTimePassword,
                        onChanged: isNumOPTChangable
                            ? (bool? v) {
                                model.switchAllowNumericOneTimePassword();
                              }
                            : null)
                    .marginOnly(right: 5),
                Expanded(
                    child: Text(
                  translate('Numeric one-time password'),
                  style: TextStyle(
                      color: disabledTextColor(context, isNumOPTChangable)),
                ))
              ],
            )),
            onTap: isNumOPTChangable
                ? () => model.switchAllowNumericOneTimePassword()
                : null,
          ).marginOnly(left: _kContentHSubMargin - 5);

          final modeKeys = <String>[
            'password',
            'click',
            defaultOptionApproveMode
          ];
          final modeValues = [
            translate('Accept sessions via password'),
            translate('Accept sessions via click'),
            translate('Accept sessions via both'),
          ];
          var modeInitialKey = model.approveMode;
          if (!modeKeys.contains(modeInitialKey)) {
            modeInitialKey = defaultOptionApproveMode;
          }
          final usePassword = model.approveMode != 'click';

          final isApproveModeFixed = isOptionFixed(kOptionApproveMode);
          return _Card(title: 'Password', children: [
            ComboBox(
              enabled: !locked && !isApproveModeFixed,
              keys: modeKeys,
              values: modeValues,
              initialKey: modeInitialKey,
              onChanged: (key) => model.setApproveMode(key),
            ).marginOnly(left: _kContentHMargin),
            if (usePassword) radios[0],
            if (usePassword)
              _SubLabeledWidget(
                  context,
                  'One-time password length',
                  Row(
                    children: [
                      ...lengthRadios,
                    ],
                  ),
                  enabled: tmpEnabled && !locked),
            if (usePassword) numericOneTimePassword,
            if (usePassword) radios[1],
            if (usePassword && !isChangePermanentPasswordDisabled())
              _SubButton('Set permanent password', setPasswordDialog,
                  permEnabled && !locked),
            // if (usePassword)
            //   hide_cm(!locked).marginOnly(left: _kContentHSubMargin - 6),
            if (usePassword) radios[2],
            const Divider(height: 16),
            ListTile(
              dense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: _kContentHMargin),
              title: const Text('设置修改密码（远程连接时验证解锁设置）'),
              subtitle: Text(
                bind
                        .mainGetOptionSync(key: 'settings-unlock-password')
                        .trim()
                        .isEmpty
                    ? '未设置（远程连接时禁止修改设置）'
                    : '已设置（远程连接时输入此密码可解锁修改设置）',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              trailing: OutlinedButton(
                onPressed: locked
                    ? null
                    : () async {
                        final ctrl = TextEditingController(
                          text: bind.mainGetOptionSync(
                              key: 'settings-unlock-password'),
                        );
                        await showDialog<void>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('设置修改密码'),
                            content: SizedBox(
                              width: 340,
                              child: TextField(
                                controller: ctrl,
                                obscureText: true,
                                decoration: const InputDecoration(
                                  border: OutlineInputBorder(),
                                  isDense: true,
                                  labelText: '设置密码（留空则清除并禁止远程解锁）',
                                ),
                              ),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx),
                                child: Text(translate('Cancel')),
                              ),
                              ElevatedButton(
                                onPressed: () async {
                                  await bind.mainSetOption(
                                    key: 'settings-unlock-password',
                                    value: ctrl.text.trim(),
                                  );
                                  if (ctx.mounted) Navigator.pop(ctx);
                                  setState(() {});
                                },
                                child: Text(translate('OK')),
                              ),
                            ],
                          ),
                        );
                      },
                child: const Text('设置 / 修改'),
              ),
            ),
          ]);
        })));
  }

  Widget more(BuildContext context) {
    bool enabled = !locked;
    return _Card(title: 'Security', children: [
      shareRdp(context, enabled),
      Offstage(
        offstage: !(isWindows && bind.mainIsInstalled()),
        child: _OptionCheckBox(
            context,
            'Auto return to console after RDP disconnect',
            kOptionDisableRdpAutoConsole,
            reverse: true,
            enabled: enabled),
      ),
      _OptionCheckBox(context, 'Deny LAN discovery', 'enable-lan-discovery',
          reverse: true, enabled: enabled),
      ...directIp(context),
      whitelist(),
      ...autoDisconnect(context),
      _OptionCheckBox(context, 'keep-awake-during-incoming-sessions-label',
          kOptionKeepAwakeDuringIncomingSessions,
          reverse: false, enabled: enabled),
      if (bind.mainIsInstalled())
        _OptionCheckBox(context, 'allow-only-conn-window-open-tip',
            'allow-only-conn-window-open',
            reverse: false, enabled: enabled),
      if (bind.mainIsInstalled() && !isUnlockPinDisabled()) unlockPin()
    ]);
  }

  shareRdp(BuildContext context, bool enabled) {
    onChanged(bool b) async {
      await bind.mainSetShareRdp(enable: b);
      setState(() {});
    }

    bool value = bind.mainIsShareRdp();
    return Offstage(
      offstage: !(isWindows && bind.mainIsInstalled()),
      child: GestureDetector(
          child: Row(
            children: [
              Checkbox(
                      value: value,
                      onChanged: enabled ? (_) => onChanged(!value) : null)
                  .marginOnly(right: 5),
              Expanded(
                child: Text(translate('Enable RDP session sharing'),
                    style:
                        TextStyle(color: disabledTextColor(context, enabled))),
              )
            ],
          ).marginOnly(left: _kCheckBoxLeftMargin),
          onTap: enabled ? () => onChanged(!value) : null),
    );
  }

  List<Widget> directIp(BuildContext context) {
    TextEditingController controller = TextEditingController();
    update(bool v) => setState(() {});
    RxBool applyEnabled = false.obs;
    return [
      _OptionCheckBox(context, 'Enable direct IP access', kOptionDirectServer,
          update: update, enabled: !locked),
      () {
        // Simple temp wrapper for PR check
        tmpWrapper() {
          bool enabled = option2bool(kOptionDirectServer,
              bind.mainGetOptionSync(key: kOptionDirectServer));
          if (!enabled) applyEnabled.value = false;
          controller.text =
              bind.mainGetOptionSync(key: kOptionDirectAccessPort);
          final isOptFixed = isOptionFixed(kOptionDirectAccessPort);
          return Offstage(
            offstage: !enabled,
            child: _SubLabeledWidget(
              context,
              'Port',
              Row(children: [
                SizedBox(
                  width: 95,
                  child: TextField(
                    controller: controller,
                    enabled: enabled && !locked && !isOptFixed,
                    onChanged: (_) => applyEnabled.value = true,
                    inputFormatters: [
                      FilteringTextInputFormatter.allow(RegExp(
                          r'^([0-9]|[1-9]\d|[1-9]\d{2}|[1-9]\d{3}|[1-5]\d{4}|6[0-4]\d{3}|65[0-4]\d{2}|655[0-2]\d|6553[0-5])$')),
                    ],
                    decoration: const InputDecoration(
                      hintText: '21118',
                      contentPadding:
                          EdgeInsets.symmetric(vertical: 12, horizontal: 12),
                    ),
                  ).workaroundFreezeLinuxMint().marginOnly(right: 15),
                ),
                Obx(() => ElevatedButton(
                      onPressed: applyEnabled.value &&
                              enabled &&
                              !locked &&
                              !isOptFixed
                          ? () async {
                              applyEnabled.value = false;
                              await bind.mainSetOption(
                                  key: kOptionDirectAccessPort,
                                  value: controller.text);
                            }
                          : null,
                      child: Text(
                        translate('Apply'),
                      ),
                    ))
              ]),
              enabled: enabled && !locked && !isOptFixed,
            ),
          );
        }

        return tmpWrapper();
      }(),
    ];
  }

  Widget whitelist() {
    bool enabled = !locked;
    // Simple temp wrapper for PR check
    tmpWrapper() {
      RxBool hasWhitelist = whitelistNotEmpty().obs;
      update() async {
        hasWhitelist.value = whitelistNotEmpty();
      }

      onChanged(bool? checked) async {
        changeWhiteList(callback: update);
      }

      final isOptFixed = isOptionFixed(kOptionWhitelist);
      return GestureDetector(
        child: Tooltip(
          message: translate('whitelist_tip'),
          child: Obx(() => Row(
                children: [
                  Checkbox(
                          value: hasWhitelist.value,
                          onChanged: enabled && !isOptFixed ? onChanged : null)
                      .marginOnly(right: 5),
                  Offstage(
                    offstage: !hasWhitelist.value,
                    child: MouseRegion(
                      child: const Icon(Icons.warning_amber_rounded,
                              color: Color.fromARGB(255, 255, 204, 0))
                          .marginOnly(right: 5),
                      cursor: SystemMouseCursors.click,
                    ),
                  ),
                  Expanded(
                      child: Text(
                    translate('Use IP Whitelisting'),
                    style:
                        TextStyle(color: disabledTextColor(context, enabled)),
                  ))
                ],
              )),
        ),
        onTap: enabled
            ? () {
                onChanged(!hasWhitelist.value);
              }
            : null,
      ).marginOnly(left: _kCheckBoxLeftMargin);
    }

    return tmpWrapper();
  }

  Widget hide_cm(bool enabled) {
    return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: Consumer<ServerModel>(builder: (context, model, child) {
          final enableHideCm = model.approveMode == 'password' &&
              model.verificationMethod == kUsePermanentPassword;
          onHideCmChanged(bool? b) {
            if (b != null) {
              bind.mainSetOption(
                  key: 'allow-hide-cm', value: bool2option('allow-hide-cm', b));
            }
          }

          return Tooltip(
              message: enableHideCm ? "" : translate('hide_cm_tip'),
              child: GestureDetector(
                onTap:
                    enableHideCm ? () => onHideCmChanged(!model.hideCm) : null,
                child: Row(
                  children: [
                    Checkbox(
                            value: model.hideCm,
                            onChanged: enabled && enableHideCm
                                ? onHideCmChanged
                                : null)
                        .marginOnly(right: 5),
                    Expanded(
                      child: Text(
                        translate('Hide connection management window'),
                        style: TextStyle(
                            color: disabledTextColor(
                                context, enabled && enableHideCm)),
                      ),
                    ),
                  ],
                ),
              ));
        }));
  }

  List<Widget> autoDisconnect(BuildContext context) {
    TextEditingController controller = TextEditingController();
    update(bool v) => setState(() {});
    RxBool applyEnabled = false.obs;
    return [
      _OptionCheckBox(
          context, 'auto_disconnect_option_tip', kOptionAllowAutoDisconnect,
          update: update, enabled: !locked),
      () {
        bool enabled = option2bool(kOptionAllowAutoDisconnect,
            bind.mainGetOptionSync(key: kOptionAllowAutoDisconnect));
        if (!enabled) applyEnabled.value = false;
        controller.text =
            bind.mainGetOptionSync(key: kOptionAutoDisconnectTimeout);
        final isOptFixed = isOptionFixed(kOptionAutoDisconnectTimeout);
        return Offstage(
          offstage: !enabled,
          child: _SubLabeledWidget(
            context,
            'Timeout in minutes',
            Row(children: [
              SizedBox(
                width: 95,
                child: TextField(
                  controller: controller,
                  enabled: enabled && !locked && !isOptFixed,
                  onChanged: (_) => applyEnabled.value = true,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(
                        r'^([0-9]|[1-9]\d|[1-9]\d{2}|[1-9]\d{3}|[1-5]\d{4}|6[0-4]\d{3}|65[0-4]\d{2}|655[0-2]\d|6553[0-5])$')),
                  ],
                  decoration: const InputDecoration(
                    hintText: '10',
                    contentPadding:
                        EdgeInsets.symmetric(vertical: 12, horizontal: 12),
                  ),
                ).workaroundFreezeLinuxMint().marginOnly(right: 15),
              ),
              Obx(() => ElevatedButton(
                    onPressed:
                        applyEnabled.value && enabled && !locked && !isOptFixed
                            ? () async {
                                applyEnabled.value = false;
                                await bind.mainSetOption(
                                    key: kOptionAutoDisconnectTimeout,
                                    value: controller.text);
                              }
                            : null,
                    child: Text(
                      translate('Apply'),
                    ),
                  ))
            ]),
            enabled: enabled && !locked && !isOptFixed,
          ),
        );
      }(),
    ];
  }

  Widget unlockPin() {
    bool enabled = !locked;
    RxString unlockPin = bind.mainGetUnlockPin().obs;
    update() async {
      unlockPin.value = bind.mainGetUnlockPin();
    }

    onChanged(bool? checked) async {
      changeUnlockPinDialog(unlockPin.value, update);
    }

    final isOptFixed = isOptionFixed(kOptionWhitelist);
    return GestureDetector(
      child: Obx(() => Row(
            children: [
              Checkbox(
                      value: unlockPin.isNotEmpty,
                      onChanged: enabled && !isOptFixed ? onChanged : null)
                  .marginOnly(right: 5),
              Expanded(
                  child: Text(
                translate('Unlock with PIN'),
                style: TextStyle(color: disabledTextColor(context, enabled)),
              ))
            ],
          )),
      onTap: enabled
          ? () {
              onChanged(!unlockPin.isNotEmpty);
            }
          : null,
    ).marginOnly(left: _kCheckBoxLeftMargin);
  }
}

class _Network extends StatefulWidget {
  const _Network({Key? key}) : super(key: key);

  @override
  State<_Network> createState() => _NetworkState();
}

class _NetworkState extends State<_Network> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  bool locked = !isWeb && bind.mainIsInstalled();

  final scrollController = ScrollController();
  Timer? _stunPollTimer;

  static const String _kMasterLanJmpUrl =
      'https://master.lanjmp.com/api/channel/update';
  static const String _kSlaveLanJmpUrl =
      'https://slave.lanjmp.com/api/channel/update';
  static const String _kDefaultLanJmpBody = '''{
  "channel_id": " 通道 id",
  "password": "鉴权密码",
  "host": "{ip}",
  "port": "{port}"
}''';

  @override
  void initState() {
    super.initState();
    _syncStunPollTimer();
  }

  @override
  void dispose() {
    _stunPollTimer?.cancel();
    scrollController.dispose();
    super.dispose();
  }

  void _syncStunPollTimer() {
    final enabled =
        !isWeb && bind.mainGetOptionSync(key: 'stun-enabled') == 'Y';
    if (enabled) {
      _stunPollTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
        if (mounted) {
          setState(() {});
        }
      });
    } else {
      _stunPollTimer?.cancel();
      _stunPollTimer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ListView(controller: scrollController, children: [
      _lock(locked, 'Unlock Network Settings', () {
        locked = false;
        setState(() {});
      }),
      preventMouseKeyBuilder(
        block: locked,
        child: Column(children: [
          network(context),
          if (!isWeb) stunTraversalCard(context),
        ]),
      ),
    ]).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget network(BuildContext context) {
    final hideServer =
        bind.mainGetBuildinOption(key: kOptionHideServerSetting) == 'Y';
    final hideProxy =
        isWeb || bind.mainGetBuildinOption(key: kOptionHideProxySetting) == 'Y';
    final hideWebSocket = isWeb ||
        bind.mainGetBuildinOption(key: kOptionHideWebSocketSetting) == 'Y';

    if (hideServer && hideProxy && hideWebSocket) {
      return Offstage();
    }

    // Helper function to create network setting ListTiles
    Widget listTile({
      required IconData icon,
      required String title,
      VoidCallback? onTap,
      Widget? trailing,
      bool showTooltip = false,
      String tooltipMessage = '',
    }) {
      final titleWidget = showTooltip
          ? Row(
              children: [
                Tooltip(
                  waitDuration: Duration(milliseconds: 1000),
                  message: translate(tooltipMessage),
                  child: Row(
                    children: [
                      Text(
                        translate(title),
                        style: TextStyle(fontSize: _kContentFontSize),
                      ),
                      SizedBox(width: 5),
                      Icon(
                        Icons.help_outline,
                        size: 14,
                        color: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.color
                            ?.withOpacity(0.7),
                      ),
                    ],
                  ),
                ),
              ],
            )
          : Text(
              translate(title),
              style: TextStyle(fontSize: _kContentFontSize),
            );

      return ListTile(
        leading: Icon(icon, color: _accentColor),
        title: titleWidget,
        enabled: !locked,
        onTap: onTap,
        trailing: trailing,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        contentPadding: EdgeInsets.symmetric(horizontal: 16),
        minLeadingWidth: 0,
        horizontalTitleGap: 10,
      );
    }

    Widget switchWidget(IconData icon, String title, String tooltipMessage,
            String optionKey) =>
        listTile(
          icon: icon,
          title: title,
          showTooltip: true,
          tooltipMessage: tooltipMessage,
          trailing: Switch(
            value: mainGetBoolOptionSync(optionKey),
            onChanged: locked || isOptionFixed(optionKey)
                ? null
                : (value) {
                    mainSetBoolOption(optionKey, value);
                    setState(() {});
                  },
          ),
        );

    final outgoingOnly = bind.isOutgoingOnly();

    final divider = const Divider(height: 1, indent: 16, endIndent: 16);
    return _Card(
      title: 'Network',
      children: [
        Container(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!hideServer)
                listTile(
                  icon: Icons.dns_outlined,
                  title: 'ID/Relay Server',
                  onTap: () => showServerSettings(gFFI.dialogManager, setState),
                ),
              if (!hideServer) divider,
              if (!hideServer)
                listTile(
                  icon: Icons.cloud_sync_outlined,
                  title: 'OneYes 云端配置同步 (66:8890)',
                  onTap: () => showOneYesSyncDialog(
                      onSyncSuccess: () => setState(() {})),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.web_outlined,
                  title: '开启 Web 端',
                  trailing: Switch(
                    value: bind.mainGetOptionSync(key: 'enable-web-avi') != 'N',
                    onChanged: locked
                        ? null
                        : (value) async {
                            await bind.mainSetOption(
                                key: 'enable-web-avi', value: value ? 'Y' : 'N');
                            setState(() {});
                          },
                  ),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.visibility_outlined,
                  title: 'Web 只观看模式（禁止 Web 端操控）',
                  trailing: Switch(
                    value: bind.mainGetOptionSync(key: 'enable-web-view-only') == 'Y',
                    onChanged: locked
                        ? null
                        : (value) async {
                            await bind.mainSetOption(
                                key: 'enable-web-view-only', value: value ? 'Y' : 'N');
                            setState(() {});
                          },
                  ),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.password_outlined,
                  title: 'Web 访问密码',
                  trailing: Text(
                    bind.mainGetCommonSync(key: 'web-password-set') == 'true'
                        ? '已设置'
                        : '未设置',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  onTap: locked
                      ? null
                      : () async {
                          final p0 = TextEditingController();
                          final p1 = TextEditingController();
                          var err = '';
                          final res = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => StatefulBuilder(
                              builder: (ctx, setDialogState) => AlertDialog(
                                title: const Text('Web 访问密码'),
                                content: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    TextField(
                                      controller: p0,
                                      obscureText: true,
                                      decoration: const InputDecoration(
                                          labelText: '密码'),
                                    ),
                                    TextField(
                                      controller: p1,
                                      obscureText: true,
                                      decoration: const InputDecoration(
                                          labelText: '确认密码'),
                                    ),
                                    if (err.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: Text(err,
                                            style: const TextStyle(
                                                color: Colors.red,
                                                fontSize: 12)),
                                      ),
                                  ],
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: Text(translate('Cancel')),
                                  ),
                                  TextButton(
                                    onPressed: () async {
                                      final pass = p0.text.trim();
                                      if (pass.isEmpty) {
                                        setDialogState(
                                            () => err = '密码不能为空');
                                        return;
                                      }
                                      if (pass != p1.text.trim()) {
                                        setDialogState(
                                            () => err = '两次输入不一致');
                                        return;
                                      }
                                      await bind.mainSetWebPassword(
                                          password: pass);
                                      if (mounted) setState(() {});
                                      if (ctx.mounted) Navigator.pop(ctx, true);
                                    },
                                    child: Text(translate('OK')),
                                  ),
                                ],
                              ),
                            ),
                          );
                          if (res == true) {
                            showToast('Web 访问密码已更新');
                          }
                        },
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.settings_ethernet_outlined,
                  title: 'Web / AVI 端口',
                  trailing: Text(
                    bind.mainGetOptionSync(key: 'web-avi-port').isEmpty
                        ? '21120'
                        : bind.mainGetOptionSync(key: 'web-avi-port'),
                    style: TextStyle(fontSize: _kContentFontSize),
                  ),
                  onTap: () async {
                    final cur = bind.mainGetOptionSync(key: 'web-avi-port');
                    final ctrl = TextEditingController(
                        text: cur.isEmpty ? '21120' : cur);
                    final res = await showDialog<String>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('Web / AVI 端口'),
                        content: TextField(
                          controller: ctrl,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            hintText: '默认 21120',
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(translate('Cancel')),
                          ),
                          TextButton(
                            onPressed: () =>
                                Navigator.pop(ctx, ctrl.text.trim()),
                            child: Text(translate('OK')),
                          ),
                        ],
                      ),
                    );
                    if (res != null) {
                      final p = int.tryParse(res);
                      if (p != null && p > 0 && p <= 65535) {
                        await bind.mainSetOption(
                            key: 'web-avi-port', value: '$p');
                        setState(() {});
                      }
                    }
                  },
                ),
              if (!isWeb && isWindows) divider,
              if (!isWeb && isWindows)
                listTile(
                  icon: Icons.desktop_windows_outlined,
                  title: '本机 RDP 端口',
                  trailing: Text(
                    bind.mainGetOptionSync(key: 'rdp-port').trim().isEmpty
                        ? '自动 (注册表/3389)'
                        : bind.mainGetOptionSync(key: 'rdp-port').trim(),
                    style: TextStyle(fontSize: _kContentFontSize),
                  ),
                  onTap: () async {
                    final cur =
                        bind.mainGetOptionSync(key: 'rdp-port').trim();
                    final ctrl = TextEditingController(text: cur);
                    final res = await showDialog<String>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('本机 RDP 端口'),
                        content: SizedBox(
                          width: 360,
                          child: TextField(
                            controller: ctrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              hintText: '留空自动读取系统注册表 (默认 3389)',
                            ),
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(translate('Cancel')),
                          ),
                          TextButton(
                            onPressed: () =>
                                Navigator.pop(ctx, ctrl.text.trim()),
                            child: Text(translate('OK')),
                          ),
                        ],
                      ),
                    );
                    if (res != null) {
                      if (res.isEmpty) {
                        await bind.mainSetOption(key: 'rdp-port', value: '');
                        setState(() {});
                      } else {
                        final p = int.tryParse(res);
                        if (p != null && p > 0 && p <= 65535) {
                          await bind.mainSetOption(
                              key: 'rdp-port', value: '$p');
                          setState(() {});
                        }
                      }
                    }
                  },
                ),
              if (!isWeb && isWindows) divider,
              if (!isWeb && isWindows)
                listTile(
                  icon: Icons.security_outlined,
                  title: '允许直连端口无鉴权复用 RDP',
                  showTooltip: true,
                  tooltipMessage: '默认关闭；开启后外部 mstsc 可不经 Rdesk 鉴权直连本机 RDP',
                  trailing: Switch(
                    value: bind.mainGetOptionSync(key: 'allow-direct-rdp-mux') == 'Y',
                    onChanged: (v) async {
                      await bind.mainSetOption(
                          key: 'allow-direct-rdp-mux', value: v ? 'Y' : '');
                      setState(() {});
                    },
                  ),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                Builder(
                  builder: (_) {
                    final curTarget =
                        bind.mainGetOptionSync(key: 'web-avi-target').trim();
                    String targetLabel = '默认（主显示器）';
                    if (curTarget.startsWith('display:')) {
                      final idxStr = curTarget.substring('display:'.length);
                      final idx = (int.tryParse(idxStr) ?? 0) + 1;
                      targetLabel = '指定分屏: 显示器 $idx';
                    } else if (curTarget.startsWith('window:')) {
                      final rest = curTarget.substring('window:'.length);
                      final parts = rest.split('|');
                      final proc = parts.length > 1 && parts[1].isNotEmpty
                          ? parts[1]
                          : parts[0];
                      targetLabel = '指定程序窗口: $proc';
                    }
                    return listTile(
                      icon: Icons.desktop_windows_outlined,
                      title: 'AVI 显示目标（分屏 / 程序窗口）',
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 200),
                            child: Text(
                              targetLabel,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: _kContentFontSize,
                                  color: Colors.grey),
                            ),
                          ),
                          const Icon(Icons.chevron_right),
                        ],
                      ),
                      onTap: locked ? null : () => _showWebAviTargetDialog(context),
                    );
                  },
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.mark_email_read_outlined,
                  title: 'Web 邮件授权（发送授权链接替代弹窗）',
                  trailing: Switch(
                    value: bind.mainGetOptionSync(key: 'web-email-auth') !=
                            'N' &&
                        bind
                            .mainGetOptionSync(key: 'web-email-token')
                            .trim()
                            .isNotEmpty,
                    onChanged: locked
                        ? null
                        : (value) async {
                            if (value &&
                                bind
                                    .mainGetOptionSync(key: 'web-email-token')
                                    .trim()
                                    .isEmpty) {
                              showToast('请先在下方设置邮箱与 SMTP 授权码 (Token)');
                              return;
                            }
                            await bind.mainSetOption(
                                key: 'web-email-auth', value: value ? 'Y' : 'N');
                            setState(() {});
                          },
                  ),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.verified_user_outlined,
                  title: 'Web 授权记忆（已授权客户端下次免二次授权）',
                  trailing: Switch(
                    value: bind.mainGetOptionSync(key: 'web-remember-auth') ==
                        'Y',
                    onChanged: locked
                        ? null
                        : (value) async {
                            await bind.mainSetOption(
                                key: 'web-remember-auth',
                                value: value ? 'Y' : 'N');
                            setState(() {});
                          },
                  ),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.devices_outlined,
                  title: '已记忆的 Web 客户端授权',
                  trailing: const Text(
                    '管理列表',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  onTap: () => showWebTrustedClientsDialog(context),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.history_outlined,
                  title: 'Web 客户端接入历史记录',
                  trailing: const Text(
                    '查看记录',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  onTap: () => showWebAccessHistoryDialog(context),
                ),
              if (!isWeb) divider,
              if (!isWeb)
                listTile(
                  icon: Icons.alternate_email_outlined,
                  title: 'Web 授权邮箱与 Token',
                  trailing: Text(
                    () {
                      final email = bind
                          .mainGetOptionSync(key: 'web-email-address')
                          .trim();
                      final token = bind
                          .mainGetOptionSync(key: 'web-email-token')
                          .trim();
                      final addr =
                          email.isEmpty ? '9705333@qq.com' : email;
                      return token.isEmpty
                          ? '$addr (未设置 Token)'
                          : '$addr (已配置)';
                    }(),
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  onTap: locked
                      ? null
                      : () async {
                          final curEmail = bind
                              .mainGetOptionSync(key: 'web-email-address')
                              .trim();
                          final curToken = bind
                              .mainGetOptionSync(key: 'web-email-token')
                              .trim();
                          final curHost = bind
                              .mainGetOptionSync(key: 'web-email-smtp-host')
                              .trim();
                          final curPort = bind
                              .mainGetOptionSync(key: 'web-email-smtp-port')
                              .trim();
                          final curBaseUrl = bind
                              .mainGetOptionSync(key: 'web-email-key-base-url')
                              .trim();
                          final emailCtrl = TextEditingController(
                              text: curEmail.isEmpty
                                  ? '9705333@qq.com'
                                  : curEmail);
                          final tokenCtrl =
                              TextEditingController(text: curToken);
                          final hostCtrl = TextEditingController(
                              text: curHost.isEmpty ? 'smtp.qq.com' : curHost);
                          final portCtrl = TextEditingController(
                              text: curPort.isEmpty ? '465' : curPort);
                          final baseUrlCtrl =
                              TextEditingController(text: curBaseUrl);
                          var obscureToken = true;
                          var testing = false;
                          var statusMsg = '';
                          var statusOk = false;

                          Future<bool> saveEmailSettings(
                              void Function(VoidCallback fn)
                                  setDialogState) async {
                            final email = emailCtrl.text.trim();
                            final token = tokenCtrl.text.trim();
                            final host = hostCtrl.text.trim();
                            final port = portCtrl.text.trim();
                            if (!email.contains('@')) {
                              setDialogState(() {
                                statusOk = false;
                                statusMsg = '请输入有效的邮箱地址';
                              });
                              return false;
                            }
                            final p = int.tryParse(port);
                            if (p == null || p <= 0 || p > 65535) {
                              setDialogState(() {
                                statusOk = false;
                                statusMsg = 'SMTP 端口无效 (1-65535)';
                              });
                              return false;
                            }
                            await bind.mainSetOption(
                                key: 'web-email-address', value: email);
                            await bind.mainSetOption(
                                key: 'web-email-token', value: token);
                            await bind.mainSetOption(
                                key: 'web-email-smtp-host', value: host);
                            await bind.mainSetOption(
                                key: 'web-email-smtp-port', value: '$p');
                            await bind.mainSetOption(
                                key: 'web-email-key-base-url',
                                value: baseUrlCtrl.text.trim());
                            if (token.isNotEmpty) {
                              await bind.mainSetOption(
                                  key: 'web-email-auth', value: 'Y');
                            }
                            return true;
                          }

                          final saved = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => StatefulBuilder(
                              builder: (ctx, setDialogState) => AlertDialog(
                                title: const Text('Web 授权邮箱设置'),
                                content: SizedBox(
                                  width: 380,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      TextField(
                                        controller: emailCtrl,
                                        decoration: const InputDecoration(
                                          labelText: '邮箱地址（发件与收件）',
                                          hintText: '9705333@qq.com',
                                        ),
                                      ),
                                      TextField(
                                        controller: tokenCtrl,
                                        obscureText: obscureToken,
                                        decoration: InputDecoration(
                                          labelText: '邮箱 SMTP Token / 授权码',
                                          hintText: 'QQ邮箱设置->账户中生成的授权码',
                                          suffixIcon: IconButton(
                                            icon: Icon(obscureToken
                                                ? Icons.visibility_off_outlined
                                                : Icons.visibility_outlined),
                                            onPressed: () => setDialogState(() {
                                              obscureToken = !obscureToken;
                                            }),
                                          ),
                                        ),
                                      ),
                                      Row(
                                        children: [
                                          Expanded(
                                            flex: 3,
                                            child: TextField(
                                              controller: hostCtrl,
                                              decoration:
                                                  const InputDecoration(
                                                labelText: 'SMTP 服务器',
                                                hintText: 'smtp.qq.com',
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            flex: 1,
                                            child: TextField(
                                              controller: portCtrl,
                                              keyboardType:
                                                  TextInputType.number,
                                              decoration:
                                                  const InputDecoration(
                                                labelText: '端口',
                                                hintText: '465',
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      TextField(
                                        controller: baseUrlCtrl,
                                        decoration: const InputDecoration(
                                          labelText: '授权链接前缀地址（可选）',
                                          hintText: '如 https://aaa.bbb.ccc',
                                        ),
                                      ),
                                      if (statusMsg.isNotEmpty)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 10),
                                          child: Align(
                                            alignment: Alignment.centerLeft,
                                            child: Text(
                                              statusMsg,
                                              style: TextStyle(
                                                color: statusOk
                                                    ? Colors.green
                                                    : Colors.red,
                                                fontSize: 12,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: testing
                                        ? null
                                        : () async {
                                            if (!await saveEmailSettings(
                                                setDialogState)) {
                                              return;
                                            }
                                            if (tokenCtrl.text.trim().isEmpty) {
                                              setDialogState(() {
                                                statusOk = false;
                                                statusMsg =
                                                    '请先输入 SMTP Token / 授权码';
                                              });
                                              return;
                                            }
                                            setDialogState(() {
                                              testing = true;
                                              statusOk = true;
                                              statusMsg = '正在发送测试邮件…';
                                            });
                                            final ret =
                                                await bind.mainGetCommon(
                                                    key: 'send-web-test-email');
                                            if (!ctx.mounted) return;
                                            setDialogState(() {
                                              testing = false;
                                              if (ret == 'ok') {
                                                statusOk = true;
                                                statusMsg =
                                                    '测试邮件发送成功，请查收邮箱！';
                                              } else {
                                                statusOk = false;
                                                statusMsg = ret.startsWith(
                                                        'error:')
                                                    ? ret.substring(6)
                                                    : '发送失败: $ret';
                                              }
                                            });
                                          },
                                    child: Text(
                                        testing ? '发送中...' : '发送测试邮件'),
                                  ),
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: Text(translate('Cancel')),
                                  ),
                                  TextButton(
                                    onPressed: testing
                                        ? null
                                        : () async {
                                            if (!await saveEmailSettings(
                                                setDialogState)) {
                                              return;
                                            }
                                            if (ctx.mounted) {
                                              Navigator.pop(ctx, true);
                                            }
                                          },
                                    child: Text(translate('OK')),
                                  ),
                                ],
                              ),
                            ),
                          );
                          if (mounted) setState(() {});
                          if (saved == true) {
                            showToast('Web 授权邮箱配置已保存');
                          }
                        },
                ),
              if (!hideProxy && !hideServer) divider,
              if (!hideProxy)
                listTile(
                  icon: Icons.network_ping_outlined,
                  title: 'Socks5/Http(s) Proxy',
                  onTap: changeSocks5Proxy,
                ),
              if (!hideWebSocket && (!hideServer || !hideProxy)) divider,
              if (!hideWebSocket)
                switchWidget(
                    Icons.web_asset_outlined,
                    'Use WebSocket',
                    '${translate('websocket_tip')}\n\n${translate('server-oss-not-support-tip')}',
                    kOptionAllowWebSocket),
              divider,
              switchWidget(
                  Icons.speed_outlined,
                  'TCP 并发竞速选路',
                  '主控端发起 TCP 连接时并发 8 路握手并锁定最快路径（超过目标延迟自动重赛一轮），缓解运营商 ECMP 选路导致的偶发高延迟',
                  'tcp-fast-race'),
              if (mainGetBoolOptionSync('tcp-fast-race'))
                listTile(
                  icon: Icons.timer_outlined,
                  title: 'TCP 竞速目标延迟 (ms)',
                  showTooltip: true,
                  tooltipMessage: '首轮超过此延迟自动重赛一轮；填 0 表示仅跑一轮不重赛（默认 40ms）',
                  trailing: Text(
                    () {
                      final raw = bind
                          .mainGetOptionSync(key: 'tcp-fast-race-target-ms')
                          .trim();
                      final v = int.tryParse(raw) ?? 40;
                      return v == 0 ? '0 ms (不重赛)' : '$v ms';
                    }(),
                    style: TextStyle(fontSize: _kContentFontSize),
                  ),
                  onTap: () async {
                    final raw = bind
                        .mainGetOptionSync(key: 'tcp-fast-race-target-ms')
                        .trim();
                    final ctrl =
                        TextEditingController(text: raw.isEmpty ? '40' : raw);
                    final res = await showDialog<String>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('TCP 竞速目标延迟 (ms)'),
                        content: SizedBox(
                          width: 360,
                          child: TextField(
                            controller: ctrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              hintText: '默认 40（0 = 仅一轮不重赛，建议 20–80）',
                            ),
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(translate('Cancel')),
                          ),
                          TextButton(
                            onPressed: () =>
                                Navigator.pop(ctx, ctrl.text.trim()),
                            child: Text(translate('OK')),
                          ),
                        ],
                      ),
                    );
                    if (res != null) {
                      if (res.isEmpty) {
                        await bind.mainSetOption(
                            key: 'tcp-fast-race-target-ms', value: '');
                        setState(() {});
                      } else {
                        final ms = int.tryParse(res);
                        if (ms != null && ms >= 0 && ms <= 5000) {
                          await bind.mainSetOption(
                              key: 'tcp-fast-race-target-ms', value: '$ms');
                          setState(() {});
                        }
                      }
                    }
                  },
                ),
              if (!isWeb)
                futureBuilder(
                  future: bind.mainIsUsingPublicServer(),
                  hasData: (isUsingPublicServer) {
                    if (isUsingPublicServer) {
                      return Offstage();
                    } else {
                      return Column(
                        children: [
                          if (!hideServer || !hideProxy || !hideWebSocket)
                            divider,
                          switchWidget(
                              Icons.no_encryption_outlined,
                              'Allow insecure TLS fallback',
                              'allow-insecure-tls-fallback-tip',
                              kOptionAllowInsecureTLSFallback),
                          if (!outgoingOnly) divider,
                          if (!outgoingOnly)
                            listTile(
                              icon: Icons.lan_outlined,
                              title: 'Disable UDP',
                              showTooltip: true,
                              tooltipMessage:
                                  '${translate('disable-udp-tip')}\n\n${translate('server-oss-not-support-tip')}',
                              trailing: Switch(
                                value: bind.mainGetOptionSync(
                                        key: kOptionDisableUdp) ==
                                    'Y',
                                onChanged:
                                    locked || isOptionFixed(kOptionDisableUdp)
                                        ? null
                                        : (value) async {
                                            await bind.mainSetOption(
                                                key: kOptionDisableUdp,
                                                value: value ? 'Y' : 'N');
                                            setState(() {});
                                          },
                              ),
                            ),
                        ],
                      );
                    }
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }

  Map<String, dynamic> _readStunStatus() {
    try {
      final raw = bind.mainGetCommonSync(key: 'stun-status');
      if (raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          return decoded;
        }
      }
    } catch (_) {}
    return {};
  }

  String _resolveStunDisplayAddress({
    required String whUrl,
    required String whBody,
    required String customDisplayUrl,
    required String publicIp,
    required dynamic publicPort,
  }) {
    final trimmedUrl = whUrl.trim();
    if (trimmedUrl.isEmpty) return '';

    Map<String, dynamic> bodyMap = {};
    try {
      final decoded = jsonDecode(whBody);
      if (decoded is Map<String, dynamic>) {
        bodyMap = decoded;
      }
    } catch (_) {}

    if (trimmedUrl.toLowerCase().contains('lanjmp.com')) {
      var channelId = (bodyMap['channel_id'] ?? '').toString().trim();
      if (channelId.isEmpty) {
        final m = RegExp(r'"channel_id"\s*:\s*"([^"]*)"').firstMatch(whBody);
        if (m != null) {
          channelId = (m.group(1) ?? '').trim();
        }
      }
      if (channelId.isNotEmpty && channelId != '通道 id') {
        return 'https://lanjmp.com/$channelId';
      }
      return '';
    }

    var tpl = customDisplayUrl.trim();
    if (tpl.isEmpty) return '';
    if (publicIp.isNotEmpty) {
      tpl = tpl.replaceAll('{ip}', publicIp);
    }
    final portStr = publicPort?.toString() ?? '';
    if (portStr.isNotEmpty && portStr != '0') {
      tpl = tpl.replaceAll('{port}', portStr);
    }
    bodyMap.forEach((k, v) {
      tpl = tpl.replaceAll('{$k}', v?.toString().trim() ?? '');
    });
    return tpl;
  }

  Widget stunTraversalCard(BuildContext context) {
    final stunEnabled = bind.mainGetOptionSync(key: 'stun-enabled') == 'Y';
    final statusMap = _readStunStatus();
    final stateStr = (statusMap['state'] ?? (stunEnabled ? 'probing' : 'disabled')).toString();
    final publicIp = (statusMap['public_ip'] ?? '').toString();
    final publicPort = statusMap['public_port'] ?? 0;
    final configuredPort = bind.mainGetOptionSync(key: kOptionDirectAccessPort).trim();
    final directPort = configuredPort.isNotEmpty ? configuredPort : '21118';
    final configuredAviPort = bind.mainGetOptionSync(key: 'web-avi-port').trim();
    final aviPort = configuredAviPort.isNotEmpty ? configuredAviPort : '21120';
    final portMode =
        bind.mainGetOptionSync(key: 'stun-port-mode').trim().toLowerCase() == 'avi'
            ? 'avi'
            : 'direct';
    final localPort = portMode == 'avi' ? aviPort : directPort;
    final stunServer = (statusMap['stun_server'] ?? '').toString();
    final protocol = (statusMap['protocol'] ?? '').toString();
    final natType = (statusMap['nat_type'] ?? '').toString();
    final upnpStatus = (statusMap['upnp_status'] ?? '').toString();
    final whStatus = (statusMap['webhook_status'] ?? '').toString();
    final errMsg = (statusMap['error'] ?? '').toString();

    final whEnabled = bind.mainGetOptionSync(key: 'stun-webhook-enabled') == 'Y';
    final whMethod = bind.mainGetOptionSync(key: 'stun-webhook-method').trim();
    final whUrl = bind.mainGetOptionSync(key: 'stun-webhook-url').trim();
    final whBody = bind.mainGetOptionSync(key: 'stun-webhook-body');
    final whDisplayUrl =
        bind.mainGetOptionSync(key: 'stun-webhook-display-url').trim();
    final resolvedDisplayAddr = _resolveStunDisplayAddress(
      whUrl: whUrl,
      whBody: whBody,
      customDisplayUrl: whDisplayUrl,
      publicIp: publicIp,
      publicPort: publicPort,
    );

    String stateLabel;
    Color stateColor;
    if (!stunEnabled || stateStr == 'disabled') {
      stateLabel = '未开启';
      stateColor = Colors.grey;
    } else if (stateStr == 'connected' && publicIp.isNotEmpty) {
      final protoDisplay = natType.isNotEmpty ? '$protocol · $natType' : protocol;
      stateLabel = '穿透成功 ($protoDisplay)';
      stateColor = Colors.green;
    } else if (stateStr == 'error') {
      stateLabel = '穿透失败';
      stateColor = Colors.redAccent;
    } else {
      stateLabel = '正在穿透探测...';
      stateColor = Colors.orange;
    }

    final divider = const Divider(height: 1, indent: 16, endIndent: 16);

    return _Card(
      title: 'STUN 内网穿透',
      title_suffix: resolvedDisplayAddr.isNotEmpty
          ? [
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: () => launchUrlString(resolvedDisplayAddr),
                      child: Text(
                        resolvedDisplayAddr,
                        style: TextStyle(
                          fontSize: 13,
                          color: _accentColor,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      icon: const Icon(Icons.copy, size: 15),
                      tooltip: '复制地址',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () {
                        Clipboard.setData(
                            ClipboardData(text: resolvedDisplayAddr));
                        showToast('已复制 $resolvedDisplayAddr');
                      },
                    ),
                  ],
                ),
              ),
            ]
          : null,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: Icon(Icons.public, color: _accentColor),
              title: Text(
                '启用 STUN 穿透 (${portMode == 'avi' ? 'AVI 端口' : '直连端口'}: $localPort)',
                style: TextStyle(fontSize: _kContentFontSize),
              ),
              subtitle: Text(
                '优先使用 TCP 同端口复用穿透并保活，失败自动尝试 UDP 回退；需在路由器做好端口转发（WAN:$localPort → 本机:$localPort）或开启 UPnP',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              enabled: !locked,
              trailing: Switch(
                value: stunEnabled,
                onChanged: locked
                    ? null
                    : (value) async {
                        await bind.mainSetOption(
                            key: 'stun-enabled', value: value ? 'Y' : 'N');
                        if (value) {
                          await bind.mainSetOption(
                              key: 'stun-refresh-nonce',
                              value: DateTime.now()
                                  .millisecondsSinceEpoch
                                  .toString());
                        }
                        _syncStunPollTimer();
                        setState(() {});
                      },
              ),
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              minLeadingWidth: 0,
              horizontalTitleGap: 10,
            ),
            Padding(
              padding: const EdgeInsets.only(left: 48, right: 16, bottom: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  const Text('穿透目标端口:',
                      style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ChoiceChip(
                    label: Text('直连端口 ($directPort)',
                        style: const TextStyle(fontSize: 12)),
                    selected: portMode == 'direct',
                    onSelected: locked
                        ? null
                        : (sel) async {
                            if (!sel || portMode == 'direct') return;
                            await bind.mainSetOption(
                                key: 'stun-port-mode', value: 'direct');
                            await bind.mainSetOption(
                                key: 'stun-refresh-nonce',
                                value: DateTime.now()
                                    .millisecondsSinceEpoch
                                    .toString());
                            setState(() {});
                          },
                  ),
                  ChoiceChip(
                    label: Text('AVI 端口 ($aviPort)',
                        style: const TextStyle(fontSize: 12)),
                    selected: portMode == 'avi',
                    onSelected: locked
                        ? null
                        : (sel) async {
                            if (!sel || portMode == 'avi') return;
                            await bind.mainSetOption(
                                key: 'stun-port-mode', value: 'avi');
                            await bind.mainSetOption(
                                key: 'stun-refresh-nonce',
                                value: DateTime.now()
                                    .millisecondsSinceEpoch
                                    .toString());
                            setState(() {});
                          },
                  ),
                ],
              ),
            ),
            if (stunEnabled) ...[
              divider,
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: stateColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '状态: $stateLabel',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: stateColor,
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text('重新穿透'),
                          onPressed: locked
                              ? null
                              : () async {
                                  await bind.mainSetOption(
                                      key: 'stun-refresh-nonce',
                                      value: DateTime.now()
                                          .millisecondsSinceEpoch
                                          .toString());
                                  setState(() {});
                                },
                        ),
                      ],
                    ),
                    if (publicIp.isNotEmpty && publicPort != 0) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          SelectableText(
                            '公网地址: $publicIp:$publicPort',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(width: 8),
                          IconButton(
                            icon: const Icon(Icons.copy, size: 16),
                            tooltip: '复制公网 IP:端口',
                            onPressed: () {
                              Clipboard.setData(
                                  ClipboardData(text: '$publicIp:$publicPort'));
                              showToast('已复制 $publicIp:$publicPort');
                            },
                          ),
                        ],
                      ),
                    ],
                    if (stunServer.isNotEmpty)
                      Text(
                        'STUN 服务器: $stunServer  |  内网端口: $localPort',
                        style: const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                    if (upnpStatus.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'UPnP 自动映射: $upnpStatus',
                          style: TextStyle(
                            fontSize: 12,
                            color: upnpStatus.startsWith('ok:')
                                ? Colors.green
                                : Colors.orangeAccent,
                          ),
                        ),
                      ),
                    if (whEnabled && whUrl.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'Webhook 发布 ($whUrl): ${whStatus.isEmpty ? "等待触发" : whStatus}',
                          style: TextStyle(
                            fontSize: 12,
                            color: whStatus.startsWith('ok')
                                ? Colors.green
                                : (whStatus.startsWith('error')
                                    ? Colors.redAccent
                                    : Colors.grey),
                          ),
                        ),
                      ),
                    if (errMsg.isNotEmpty && stateStr != 'connected')
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '错误: $errMsg',
                          style: const TextStyle(
                              fontSize: 12, color: Colors.redAccent),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            divider,
            ListTile(
              leading: Icon(Icons.dns_outlined, color: _accentColor),
              title: Text(
                'STUN 服务器列表',
                style: TextStyle(fontSize: _kContentFontSize),
              ),
              subtitle: Text(
                bind.mainGetOptionSync(key: 'stun-servers').trim().isEmpty
                    ? '已内置 13 个国内及常用 STUN 服务器'
                    : '已自定义 STUN 服务器列表',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              enabled: !locked,
              trailing: const Icon(Icons.chevron_right),
              onTap: locked ? null : () => _showStunServersDialog(context),
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              minLeadingWidth: 0,
              horizontalTitleGap: 10,
            ),
            divider,
            ListTile(
              leading: Icon(Icons.webhook_outlined, color: _accentColor),
              title: Text(
                'Webhook 发布地址配置',
                style: TextStyle(fontSize: _kContentFontSize),
              ),
              subtitle: Text(
                whEnabled
                    ? '${whMethod.isEmpty ? "POST" : whMethod} ${whUrl.isEmpty ? "(未设置 URL)" : whUrl}'
                    : '未启用（穿透成功后自动向指定 URL 推送 {ip} 与 {port}）',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
              enabled: !locked,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Switch(
                    value: whEnabled,
                    onChanged: locked
                        ? null
                        : (v) async {
                            await bind.mainSetOption(
                                key: 'stun-webhook-enabled',
                                value: v ? 'Y' : 'N');
                            setState(() {});
                          },
                  ),
                  const Icon(Icons.chevron_right),
                ],
              ),
              onTap: locked ? null : () => _showStunWebhookDialog(context),
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              minLeadingWidth: 0,
              horizontalTitleGap: 10,
            ),
            divider,
            Builder(
              builder: (_) {
                final rawInterval = bind
                    .mainGetOptionSync(key: 'stun-keepalive-interval')
                    .trim();
                final interval = rawInterval.isEmpty ? '25' : rawInterval;
                final kaServer =
                    bind.mainGetOptionSync(key: 'stun-keepalive-server').trim();
                final intervalText =
                    interval == '0' ? '已关闭定时检测' : '每 $interval 秒静默检测';
                final serverText =
                    kaServer.isEmpty ? '跟随当前 STUN 服务器' : kaServer;
                return ListTile(
                  leading: Icon(Icons.timer_outlined, color: _accentColor),
                  title: Text(
                    '穿透保活与静默检测',
                    style: TextStyle(fontSize: _kContentFontSize),
                  ),
                  subtitle: Text(
                    '$intervalText  |  检测地址: $serverText',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  enabled: !locked,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: locked ? null : () => _showStunKeepaliveDialog(context),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                  minLeadingWidth: 0,
                  horizontalTitleGap: 10,
                );
              },
            ),
          ],
        ),
      ],
    );
  }

  void _showWebAviTargetDialog(BuildContext context) {
    final raw = bind.mainGetCommonSync(key: 'avi-target-candidates');
    List<dynamic> displays = [];
    List<dynamic> windows = [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        displays = (decoded['displays'] as List?) ?? [];
        windows = (decoded['windows'] as List?) ?? [];
      }
    } catch (_) {}

    var selected = bind.mainGetOptionSync(key: 'web-avi-target').trim();

    gFFI.dialogManager.show((setDialogState, close, ctx) {
      return CustomAlertDialog(
        title: const Text('选择 AVI 显示目标（被控端）'),
        content: SizedBox(
          width: 480,
          height: 380,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                RadioListTile<String>(
                  dense: true,
                  title: const Text('默认（主显示器）'),
                  value: '',
                  groupValue: selected,
                  onChanged: (v) => setDialogState(() => selected = v ?? ''),
                ),
                if (displays.isNotEmpty) ...[
                  const Padding(
                    padding: EdgeInsets.only(left: 16, top: 6, bottom: 2),
                    child: Text('分屏 / 显示器',
                        style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                  for (final d in displays)
                    if (d is Map)
                      RadioListTile<String>(
                        dense: true,
                        title: Text(
                          '显示器 ${(d['idx'] ?? 0) + 1} (${d['w']}x${d['h']}${d['primary'] == true ? " 主屏" : ""})',
                        ),
                        subtitle: Text('${d['name'] ?? ""}'),
                        value: 'display:${d['idx'] ?? 0}',
                        groupValue: selected,
                        onChanged: (v) =>
                            setDialogState(() => selected = v ?? ''),
                      ),
                ],
                if (windows.isNotEmpty) ...[
                  const Padding(
                    padding: EdgeInsets.only(left: 16, top: 8, bottom: 2),
                    child: Text('程序窗口',
                        style: TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                  for (final w in windows)
                    if (w is Map)
                      RadioListTile<String>(
                        dense: true,
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${(w['title'] ?? '').toString().isNotEmpty ? w['title'] : w['name']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              height: 32,
                              child: IconButton(
                                padding: EdgeInsets.zero,
                                tooltip: '裁切画面',
                                icon: const Icon(Icons.crop, size: 18),
                                onPressed: () async {
                                  final target =
                                      'window:${w['hwnd']}|${w['name'] ?? ""}';
                                  setDialogState(() => selected = target);
                                  await bind.mainSetOption(
                                      key: 'web-avi-target', value: target);
                                  // Close the picker first so the crop editor
                                  // opens on top instead of stacking behind it.
                                  close();
                                  if (context.mounted) {
                                    await _showWebAviCropEditor(context,
                                        w['hwnd'].toString(), '${w['name'] ?? ""}');
                                  }
                                },
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text('${w['name'] ?? ""}'),
                        value: 'window:${w['hwnd']}|${w['name'] ?? ""}',
                        groupValue: selected,
                        onChanged: (v) =>
                            setDialogState(() => selected = v ?? ''),
                      ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: () async {
            await bind.mainSetOption(key: 'web-avi-target', value: selected);
            close();
            setState(() {});
          }),
        ],
      );
    });
  }

  Future<void> _showWebAviCropEditor(
      BuildContext context, String hwnd, String procName) async {
    String preview = '';
    int srcW = 0;
    int srcH = 0;
    try {
      final raw = bind.mainGetCommonSync(key: 'avi-target-preview:$hwnd');
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        preview = decoded['image'] ?? '';
        srcW = decoded['w'] ?? 0;
        srcH = decoded['h'] ?? 0;
      }
    } catch (_) {}

    final key = 'web-avi-crop:$procName';
    final hwndKey = 'web-avi-crop-hwnd:$hwnd';
    int cropL = 0, cropT = 0, cropR = 0, cropB = 0;
    var saved = bind.mainGetOptionSync(key: hwndKey).trim();
    if (saved.isEmpty) saved = bind.mainGetOptionSync(key: key).trim();
    final parts = saved.split(',');
    if (parts.length == 4) {
      final vals = parts.map((e) => int.tryParse(e.trim()) ?? 0).toList();
      cropL = vals[0];
      cropT = vals[1];
      cropR = vals[2];
      cropB = vals[3];
    }

    const minVisible = 200;
    final ok = await showDialog<bool>(
          context: context,
          builder: (dialogCtx) => StatefulBuilder(
            builder: (ctx, setCropState) {
              const boxW = 960.0;
              const boxH = 560.0;
              final scale = srcW > 0 && srcH > 0
                  ? (boxW / srcW < boxH / srcH ? boxW / srcW : boxH / srcH)
                  : 1.0;
              final dispW = srcW * scale;
              final dispH = srcH * scale;

              void applyDrag(String side, double deltaPx) {
                if (srcW <= minVisible || srcH <= minVisible) return;
                final delta = (deltaPx / scale).round();
                int l = cropL, t = cropT, r = cropR, b = cropB;
                if (side == 'L') l = cropL + delta;
                if (side == 'R') r = cropR - delta;
                if (side == 'T') t = cropT + delta;
                if (side == 'B') b = cropB - delta;
                l = l.clamp(0, srcW - r - minVisible);
                r = r.clamp(0, srcW - l - minVisible);
                t = t.clamp(0, srcH - b - minVisible);
                b = b.clamp(0, srcH - t - minVisible);
                if (l != cropL || t != cropT || r != cropR || b != cropB) {
                  setCropState(() {
                    cropL = l;
                    cropT = t;
                    cropR = r;
                    cropB = b;
                  });
                }
              }

              void adjustCrop(String side, int delta) {
                if (srcW <= minVisible || srcH <= minVisible) return;
                int l = cropL, t = cropT, r = cropR, b = cropB;
                if (side == 'L') l += delta;
                if (side == 'R') r += delta;
                if (side == 'T') t += delta;
                if (side == 'B') b += delta;
                l = l.clamp(0, srcW - r - minVisible);
                r = r.clamp(0, srcW - l - minVisible);
                t = t.clamp(0, srcH - b - minVisible);
                b = b.clamp(0, srcH - t - minVisible);
                if (l != cropL || t != cropT || r != cropR || b != cropB) {
                  setCropState(() {
                    cropL = l;
                    cropT = t;
                    cropR = r;
                    cropB = b;
                  });
                }
              }

              Widget cropStepButton(String label, String side, int delta) {
                return SizedBox(
                  width: 68,
                  height: 34,
                  child: TextButton(
                    onPressed: () => adjustCrop(side, delta),
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      backgroundColor: const Color(0x22FFFFFF),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                    child: Text(label,
                        style: const TextStyle(fontSize: 12, color: Colors.white)),
                  ),
                );
              }

              Widget handle(String side) {
                final isV = side == 'L' || side == 'R';
                final double pos = side == 'L'
                    ? cropL * scale
                    : side == 'R'
                        ? (srcW - cropR) * scale
                        : side == 'T'
                            ? cropT * scale
                            : (srcH - cropB) * scale;
                return Positioned(
                  left: isV ? pos.clamp(0.0, dispW - 22) : 0,
                  top: isV ? 0 : pos.clamp(0.0, dispH - 22),
                  width: isV ? 22 : dispW,
                  height: isV ? dispH : 22,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onHorizontalDragUpdate: isV
                        ? (d) => applyDrag(side, d.primaryDelta ?? 0)
                        : null,
                    onVerticalDragUpdate: isV
                        ? null
                        : (d) => applyDrag(side, d.primaryDelta ?? 0),
                    child: Container(
                      color: Colors.cyanAccent.withOpacity(0.55),
                    ),
                  ),
                );
              }

              return AlertDialog(
                title: Text('裁切画面 - $procName'),
                content: SizedBox(
                  width: 1000,
                  child: preview.isEmpty
                      ? Text('无法获取窗口预览')
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: boxW,
                              height: boxH,
                              child: Center(
                                child: SizedBox(
                                  width: dispW,
                                  height: dispH,
                                  child: Stack(
                                    children: [
                                      Positioned.fill(
                                        child: preview.startsWith('data:')
                                            ? Image.memory(
                                                base64Decode(preview.split(',').last),
                                                fit: BoxFit.fill,
                                                errorBuilder: (_, __, ___) =>
                                                    const Icon(Icons.broken_image),
                                              )
                                            : Image.network(preview,
                                                fit: BoxFit.fill,
                                                errorBuilder: (_, __, ___) =>
                                                    const Icon(Icons.broken_image)),
                                      ),
                                      // dim cropped areas
                                      Positioned(
                                        left: 0,
                                        top: 0,
                                        width: dispW,
                                        height: cropT * scale,
                                        child: Container(color: Colors.black54),
                                      ),
                                      Positioned(
                                        left: 0,
                                        top: (srcH - cropB) * scale,
                                        width: dispW,
                                        height: cropB * scale,
                                        child: Container(color: Colors.black54),
                                      ),
                                      Positioned(
                                        left: 0,
                                        top: cropT * scale,
                                        width: cropL * scale,
                                        height: (srcH - cropT - cropB) * scale,
                                        child: Container(color: Colors.black54),
                                      ),
                                      Positioned(
                                        left: (srcW - cropR) * scale,
                                        top: cropT * scale,
                                        width: cropR * scale,
                                        height: (srcH - cropT - cropB) * scale,
                                        child: Container(color: Colors.black54),
                                      ),
                                      handle('L'),
                                      handle('R'),
                                      handle('T'),
                                      handle('B'),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text('左 $cropL  上 $cropT  右 $cropR  下 $cropB'
                                '    可见 ${srcW - cropL - cropR}x${srcH - cropT - cropB}'),
                            const SizedBox(height: 8),
                            Wrap(
                              alignment: WrapAlignment.center,
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                cropStepButton('左+', 'L', 2),
                                cropStepButton('左-', 'L', -2),
                                cropStepButton('右+', 'R', 2),
                                cropStepButton('右-', 'R', -2),
                                cropStepButton('上+', 'T', 2),
                                cropStepButton('上-', 'T', -2),
                                cropStepButton('下+', 'B', 2),
                                cropStepButton('下-', 'B', -2),
                              ],
                            ),
                          ],
                        ),
                ),
                actions: [
                  TextButton(
                      onPressed: () {
                        cropL = cropT = cropR = cropB = 0;
                        setCropState(() {});
                      },
                      child: const Text('重置')),
                  dialogButton('Cancel', onPressed: () => Navigator.pop(dialogCtx, false),
                      isOutline: true),
                  dialogButton('OK', onPressed: () => Navigator.pop(dialogCtx, true)),
                ],
              );
            },
          ),
        ) ??
        false;

    if (ok) {
      final crop = '$cropL,$cropT,$cropR,$cropB';
      await bind.mainSetOption(key: key, value: crop);
      await bind.mainSetOption(key: hwndKey, value: crop);
      if (context.mounted) setState(() {});
    }
  }

  void _showStunKeepaliveDialog(BuildContext context) {
    final savedInterval =
        bind.mainGetOptionSync(key: 'stun-keepalive-interval').trim();
    final savedServer =
        bind.mainGetOptionSync(key: 'stun-keepalive-server').trim();
    final intervalCtrl = TextEditingController(
        text: savedInterval.isEmpty ? '25' : savedInterval);
    final serverCtrl = TextEditingController(text: savedServer);

    gFFI.dialogManager.show((setDialogState, close, ctx) {
      return CustomAlertDialog(
        title: const Text('穿透保活与静默检测设置'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '穿透成功后在后台静默保活（不刷新界面状态），仅在公网 IP/端口变化时更新并重新触发 Webhook。',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: intervalCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '检测间隔（秒，0 表示关闭，最小 5，默认 25）',
                  hintText: '25',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: serverCtrl,
                decoration: const InputDecoration(
                  labelText: '检测地址（留空则使用当前 STUN 服务器）',
                  hintText: '如 stun.miwifi.com:3479 或 https://example.com',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: () async {
            final parsed = int.tryParse(intervalCtrl.text.trim()) ?? 25;
            final val = parsed <= 0 ? '0' : parsed.clamp(5, 86400).toString();
            await bind.mainSetOption(
                key: 'stun-keepalive-interval', value: val);
            await bind.mainSetOption(
                key: 'stun-keepalive-server', value: serverCtrl.text.trim());
            close();
            setState(() {});
          }),
        ],
      );
    });
  }

  void _showStunServersDialog(BuildContext context) {
    final defaultServers = bind.mainGetCommonSync(key: 'stun-default-servers');
    final saved = bind.mainGetOptionSync(key: 'stun-servers').trim();
    final ctrl = TextEditingController(
        text: saved.isNotEmpty ? saved : defaultServers);

    gFFI.dialogManager.show((setDialogState, close, ctx) {
      return CustomAlertDialog(
        title: const Text('STUN 服务器列表 (每行一个)'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '按从上到下顺序并发探测，默认优先使用国内服务器：',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: ctrl,
                maxLines: 10,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  hintText: 'stun.hitv.com:3478',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              ctrl.text = defaultServers;
              setDialogState(() {});
            },
            child: const Text('恢复默认'),
          ),
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: () async {
            await bind.mainSetOption(
                key: 'stun-servers', value: ctrl.text.trim());
            await bind.mainSetOption(
                key: 'stun-refresh-nonce',
                value: DateTime.now().millisecondsSinceEpoch.toString());
            close();
            setState(() {});
          }),
        ],
      );
    });
  }

  void _showStunWebhookDialog(BuildContext context) {
    var whEnabled = bind.mainGetOptionSync(key: 'stun-webhook-enabled') == 'Y';
    var method = bind.mainGetOptionSync(key: 'stun-webhook-method').trim();
    if (method.isEmpty) method = 'POST';
    final urlCtrl = TextEditingController(
        text: bind.mainGetOptionSync(key: 'stun-webhook-url').trim());
    final bodyCtrl = TextEditingController(
        text: bind.mainGetOptionSync(key: 'stun-webhook-body'));
    final displayUrlCtrl = TextEditingController(
        text: bind.mainGetOptionSync(key: 'stun-webhook-display-url').trim());
    var testResult = '';
    var testing = false;

    gFFI.dialogManager.show((setDialogState, close, ctx) {
      return CustomAlertDialog(
        title: const Text('Webhook 发布配置'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('穿透成功后自动发布到 Webhook'),
                  value: whEnabled,
                  onChanged: (v) => setDialogState(() => whEnabled = v),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    const Text('请求方法: ', style: TextStyle(fontSize: 13)),
                    const SizedBox(width: 8),
                    DropdownButton<String>(
                      value: ['POST', 'PUT', 'GET', 'PATCH'].contains(method)
                          ? method
                          : 'POST',
                      items: const ['POST', 'PUT', 'GET', 'PATCH']
                          .map((m) =>
                              DropdownMenuItem(value: m, child: Text(m)))
                          .toList(),
                      onChanged: (v) {
                        if (v != null) {
                          setDialogState(() => method = v);
                        }
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text('内置快捷地址:',
                    style: TextStyle(fontSize: 12, color: Colors.grey)),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ActionChip(
                      label: const Text('Master (lanjmp)',
                          style: TextStyle(fontSize: 12)),
                      onPressed: () {
                        urlCtrl.text = _kMasterLanJmpUrl;
                        bodyCtrl.text = _kDefaultLanJmpBody;
                        method = 'POST';
                        setDialogState(() {});
                      },
                    ),
                    ActionChip(
                      label: const Text('Slave (lanjmp)',
                          style: TextStyle(fontSize: 12)),
                      onPressed: () {
                        urlCtrl.text = _kSlaveLanJmpUrl;
                        bodyCtrl.text = _kDefaultLanJmpBody;
                        method = 'POST';
                        setDialogState(() {});
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.menu_book_outlined, size: 15),
                      label: const Text('内链通使用教程 (mi-d.cn/11260)',
                          style: TextStyle(fontSize: 12)),
                      onPressed: () => launchUrlString('https://mi-d.cn/11260'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: urlCtrl,
                  decoration: const InputDecoration(
                    labelText: '请求 URL（支持自己输入，可用 {ip} 和 {port}）',
                    hintText: _kMasterLanJmpUrl,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: bodyCtrl,
                  maxLines: 7,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: const InputDecoration(
                    labelText: '请求体（{ip} 和 {port} 为变量）',
                    hintText: _kDefaultLanJmpBody,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: displayUrlCtrl,
                  decoration: const InputDecoration(
                    labelText: '展示地址（非 lanjmp 时填写，如 https://a.b.c/{user}/{id}）',
                    hintText: 'lanjmp 自动使用 https://lanjmp.com/{channel_id}；其他支持 {ip}/{port} 及请求体字段',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (testResult.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    testResult,
                    style: TextStyle(
                      fontSize: 12,
                      color: testResult.startsWith('ok:')
                          ? Colors.green
                          : Colors.redAccent,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: testing
                ? null
                : () async {
                    setDialogState(() {
                      testing = true;
                      testResult = '正在发送测试请求...';
                    });
                    await bind.mainSetOption(
                        key: 'stun-webhook-enabled',
                        value: whEnabled ? 'Y' : 'N');
                    await bind.mainSetOption(
                        key: 'stun-webhook-method', value: method);
                    await bind.mainSetOption(
                        key: 'stun-webhook-url', value: urlCtrl.text.trim());
                    await bind.mainSetOption(
                        key: 'stun-webhook-body', value: bodyCtrl.text);
                    await bind.mainSetOption(
                        key: 'stun-webhook-display-url',
                        value: displayUrlCtrl.text.trim());
                    final res =
                        bind.mainGetCommonSync(key: 'stun-test-webhook');
                    setDialogState(() {
                      testing = false;
                      testResult = res;
                    });
                    if (mounted) setState(() {});
                  },
            child: const Text('测试发布'),
          ),
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: () async {
            await bind.mainSetOption(
                key: 'stun-webhook-enabled', value: whEnabled ? 'Y' : 'N');
            await bind.mainSetOption(
                key: 'stun-webhook-method', value: method);
            await bind.mainSetOption(
                key: 'stun-webhook-url', value: urlCtrl.text.trim());
            await bind.mainSetOption(
                key: 'stun-webhook-body', value: bodyCtrl.text);
            await bind.mainSetOption(
                key: 'stun-webhook-display-url',
                value: displayUrlCtrl.text.trim());
            await bind.mainSetOption(
                key: 'stun-refresh-nonce',
                value: DateTime.now().millisecondsSinceEpoch.toString());
            close();
            setState(() {});
          }),
        ],
      );
    });
  }
}

class _Display extends StatefulWidget {
  const _Display({Key? key}) : super(key: key);

  @override
  State<_Display> createState() => _DisplayState();
}

class _DisplayState extends State<_Display> {
  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    return ListView(controller: scrollController, children: [
      viewStyle(context),
      scrollStyle(context),
      imageQuality(context),
      codec(context),
      if (isDesktop) trackpadSpeed(context),
      if (!isWeb) privacyModeImpl(context),
      other(context),
    ]).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget viewStyle(BuildContext context) {
    final isOptFixed = isOptionFixed(kOptionViewStyle);
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(key: kOptionViewStyle, value: value);
      setState(() {});
    }

    final groupValue = bind.mainGetUserDefaultOption(key: kOptionViewStyle);
    return _Card(title: 'Default View Style', children: [
      _Radio(context,
          value: kRemoteViewStyleOriginal,
          groupValue: groupValue,
          label: 'Scale original',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteViewStyleAdaptive,
          groupValue: groupValue,
          label: 'Scale adaptive',
          onChanged: isOptFixed ? null : onChanged),
    ]);
  }

  Widget scrollStyle(BuildContext context) {
    final isOptFixed = isOptionFixed(kOptionScrollStyle);
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionScrollStyle, value: value);
      setState(() {});
    }

    final groupValue = bind.mainGetUserDefaultOption(key: kOptionScrollStyle);

    onEdgeScrollEdgeThicknessChanged(double value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionEdgeScrollEdgeThickness, value: value.round().toString());
      setState(() {});
    }

    return _Card(title: 'Default Scroll Style', children: [
      _Radio(context,
          value: kRemoteScrollStyleAuto,
          groupValue: groupValue,
          label: 'ScrollAuto',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteScrollStyleBar,
          groupValue: groupValue,
          label: 'Scrollbar',
          onChanged: isOptFixed ? null : onChanged),
      if (!isWeb) ...[
        _Radio(context,
            value: kRemoteScrollStyleEdge,
            groupValue: groupValue,
            label: 'ScrollEdge',
            onChanged: isOptFixed ? null : onChanged),
        Offstage(
            offstage: groupValue != kRemoteScrollStyleEdge,
            child: EdgeThicknessControl(
              value: double.tryParse(bind.mainGetUserDefaultOption(
                      key: kOptionEdgeScrollEdgeThickness)) ??
                  100.0,
              onChanged: isOptionFixed(kOptionEdgeScrollEdgeThickness)
                  ? null
                  : onEdgeScrollEdgeThicknessChanged,
            )),
      ],
    ]);
  }

  Widget imageQuality(BuildContext context) {
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionImageQuality, value: value);
      setState(() {});
    }

    final isOptFixed = isOptionFixed(kOptionImageQuality);
    final groupValue = bind.mainGetUserDefaultOption(key: kOptionImageQuality);
    return _Card(title: 'Default Image Quality', children: [
      _Radio(context,
          value: kRemoteImageQualityBest,
          groupValue: groupValue,
          label: 'Good image quality',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteImageQualityBalanced,
          groupValue: groupValue,
          label: 'Balanced',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteImageQualityLow,
          groupValue: groupValue,
          label: 'Optimize reaction time',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: kRemoteImageQualityCustom,
          groupValue: groupValue,
          label: 'Custom',
          onChanged: isOptFixed ? null : onChanged),
      Offstage(
        offstage: groupValue != kRemoteImageQualityCustom,
        child: customImageQualitySetting(),
      )
    ]);
  }

  Widget trackpadSpeed(BuildContext context) {
    final initSpeed =
        (int.tryParse(bind.mainGetUserDefaultOption(key: kKeyTrackpadSpeed)) ??
            kDefaultTrackpadSpeed);
    final curSpeed = SimpleWrapper(initSpeed);
    void onDebouncer(int v) {
      bind.mainSetUserDefaultOption(
          key: kKeyTrackpadSpeed, value: v.toString());
      // It's better to notify all sessions that the default speed is changed.
      // But it may also be ok to take effect in the next connection.
    }

    return _Card(title: 'Default trackpad speed', children: [
      TrackpadSpeedWidget(
        value: curSpeed,
        onDebouncer: onDebouncer,
      ),
    ]);
  }

  Widget codec(BuildContext context) {
    onChanged(String value) async {
      await bind.mainSetUserDefaultOption(
          key: kOptionCodecPreference, value: value);
      setState(() {});
    }

    final groupValue =
        bind.mainGetUserDefaultOption(key: kOptionCodecPreference);
    var hwRadios = [];
    final isOptFixed = isOptionFixed(kOptionCodecPreference);
    try {
      final Map codecsJson = jsonDecode(bind.mainSupportedHwdecodings());
      final h264 = codecsJson['h264'] ?? false;
      final h265 = codecsJson['h265'] ?? false;
      if (h264) {
        hwRadios.add(_Radio(context,
            value: 'h264',
            groupValue: groupValue,
            label: 'H264',
            onChanged: isOptFixed ? null : onChanged));
      }
      if (h265) {
        hwRadios.add(_Radio(context,
            value: 'h265',
            groupValue: groupValue,
            label: 'H265',
            onChanged: isOptFixed ? null : onChanged));
      }
    } catch (e) {
      debugPrint("failed to parse supported hwdecodings, err=$e");
    }
    return _Card(title: 'Default Codec', children: [
      _Radio(context,
          value: 'auto',
          groupValue: groupValue,
          label: 'Auto',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: 'vp8',
          groupValue: groupValue,
          label: 'VP8',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: 'vp9',
          groupValue: groupValue,
          label: 'VP9',
          onChanged: isOptFixed ? null : onChanged),
      _Radio(context,
          value: 'av1',
          groupValue: groupValue,
          label: 'AV1',
          onChanged: isOptFixed ? null : onChanged),
      ...hwRadios,
    ]);
  }

  Widget privacyModeImpl(BuildContext context) {
    final supportedPrivacyModeImpls = bind.mainSupportedPrivacyModeImpls();
    late final List<dynamic> privacyModeImpls;
    try {
      privacyModeImpls = jsonDecode(supportedPrivacyModeImpls);
    } catch (e) {
      debugPrint('failed to parse supported privacy mode impls, err=$e');
      return Offstage();
    }
    if (privacyModeImpls.length < 2) {
      return Offstage();
    }

    final key = 'privacy-mode-impl-key';
    onChanged(String value) async {
      await bind.mainSetOption(key: key, value: value);
      setState(() {});
    }

    String groupValue = bind.mainGetOptionSync(key: key);
    if (groupValue.isEmpty) {
      groupValue = bind.mainDefaultPrivacyModeImpl();
    }
    return _Card(
      title: 'Privacy mode',
      children: privacyModeImpls.map((impl) {
        final d = impl as List<dynamic>;
        return _Radio(context,
            value: d[0] as String,
            groupValue: groupValue,
            label: d[1] as String,
            onChanged: onChanged);
      }).toList(),
    );
  }

  Widget otherRow(String label, String key) {
    final value = bind.mainGetUserDefaultOption(key: key) == 'Y';
    final isOptFixed = isOptionFixed(key);
    onChanged(bool b) async {
      await bind.mainSetUserDefaultOption(
          key: key,
          value: b
              ? 'Y'
              : (key == kOptionEnableFileCopyPaste ? 'N' : defaultOptionNo));
      setState(() {});
    }

    return GestureDetector(
        child: Row(
          children: [
            Checkbox(
                    value: value,
                    onChanged: isOptFixed ? null : (_) => onChanged(!value))
                .marginOnly(right: 5),
            Expanded(
              child: Text(translate(label)),
            )
          ],
        ).marginOnly(left: _kCheckBoxLeftMargin),
        onTap: isOptFixed ? null : () => onChanged(!value));
  }

  Widget other(BuildContext context) {
    final children =
        otherDefaultSettings().map((e) => otherRow(e.$1, e.$2)).toList();
    if (!isWeb) {
      children.add(
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: Icon(Icons.blur_on_outlined, color: _accentColor),
          title: Text(
            '连接后默认毛玻璃遮罩（点击麦克风再关闭后解锁）',
            style: TextStyle(fontSize: _kContentFontSize),
          ),
          trailing: Switch(
            value: bind.mainGetOptionSync(key: 'default-frost-mask') == 'Y',
            onChanged: (value) async {
              await bind.mainSetOption(
                  key: 'default-frost-mask', value: value ? 'Y' : 'N');
              setState(() {});
            },
          ),
        ),
      );
    }
    return _Card(title: 'Other Default Options', children: children);
  }
}

class _Account extends StatefulWidget {
  const _Account({Key? key}) : super(key: key);

  @override
  State<_Account> createState() => _AccountState();
}

class _AccountState extends State<_Account> {
  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    return ListView(
      controller: scrollController,
      children: [
        _Card(title: 'Account', children: [accountAction(), useInfo()]),
      ],
    ).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget accountAction() {
    return Obx(() => _Button(
        gFFI.userModel.userName.value.isEmpty
            ? 'Login'
            : '${translate('Logout')} (${gFFI.userModel.accountLabelWithHandle})',
        () => {
              gFFI.userModel.userName.value.isEmpty
                  ? loginDialog()
                  : logOutConfirmDialog()
            }));
  }

  Widget useInfo() {
    return Obx(() => Offstage(
          offstage: gFFI.userModel.userName.value.isEmpty,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Builder(builder: (context) {
              final avatarWidget = _buildUserAvatar();
              return Row(
                children: [
                  if (avatarWidget != null) avatarWidget,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          gFFI.userModel.displayNameOrUserName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        SelectionArea(
                          child: Text(
                            '@${gFFI.userModel.userName.value}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color:
                                  Theme.of(context).textTheme.bodySmall?.color,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            }),
          ),
        )).marginOnly(left: 18, top: 16);
  }

  Widget? _buildUserAvatar() {
    // Resolve relative avatar path at display time
    final avatar =
        bind.mainResolveAvatarUrl(avatar: gFFI.userModel.avatar.value);
    return buildAvatarWidget(
      avatar: avatar,
      size: 44,
    );
  }
}

class _Checkbox extends StatefulWidget {
  final String label;
  final bool Function() getValue;
  final Future<void> Function(bool) setValue;

  const _Checkbox(
      {Key? key,
      required this.label,
      required this.getValue,
      required this.setValue})
      : super(key: key);

  @override
  State<_Checkbox> createState() => _CheckboxState();
}

class _CheckboxState extends State<_Checkbox> {
  var value = false;

  @override
  initState() {
    super.initState();
    value = widget.getValue();
  }

  @override
  Widget build(BuildContext context) {
    onChanged(bool b) async {
      await widget.setValue(b);
      setState(() {
        value = widget.getValue();
      });
    }

    return GestureDetector(
      child: Row(
        children: [
          Checkbox(
            value: value,
            onChanged: (_) => onChanged(!value),
          ).marginOnly(right: 5),
          Expanded(
            child: Text(translate(widget.label)),
          )
        ],
      ).marginOnly(left: _kCheckBoxLeftMargin),
      onTap: () => onChanged(!value),
    );
  }
}

class _Plugin extends StatefulWidget {
  const _Plugin({Key? key}) : super(key: key);

  @override
  State<_Plugin> createState() => _PluginState();
}

class _PluginState extends State<_Plugin> {
  @override
  Widget build(BuildContext context) {
    bind.pluginListReload();
    final scrollController = ScrollController();
    return ChangeNotifierProvider.value(
      value: pluginManager,
      child: Consumer<PluginManager>(builder: (context, model, child) {
        return ListView(
          controller: scrollController,
          children: model.plugins.map((entry) => pluginCard(entry)).toList(),
        ).marginOnly(bottom: _kListViewBottomMargin);
      }),
    );
  }

  Widget pluginCard(PluginInfo plugin) {
    return ChangeNotifierProvider.value(
      value: plugin,
      child: Consumer<PluginInfo>(
        builder: (context, model, child) => DesktopSettingsCard(plugin: model),
      ),
    );
  }

  Widget accountAction() {
    return Obx(() => _Button(
        gFFI.userModel.userName.value.isEmpty
            ? 'Login'
            : '${translate('Logout')} (${gFFI.userModel.accountLabelWithHandle})',
        () => {
              gFFI.userModel.userName.value.isEmpty
                  ? loginDialog()
                  : logOutConfirmDialog()
            }));
  }
}

class _Printer extends StatefulWidget {
  const _Printer({super.key});

  @override
  State<_Printer> createState() => __PrinterState();
}

class __PrinterState extends State<_Printer> {
  @override
  Widget build(BuildContext context) {
    final scrollController = ScrollController();
    return ListView(controller: scrollController, children: [
      outgoing(context),
      incoming(context),
    ]).marginOnly(bottom: _kListViewBottomMargin);
  }

  Widget outgoing(BuildContext context) {
    final isSupportPrinterDriver =
        bind.mainGetCommonSync(key: 'is-support-printer-driver') == 'true';

    Widget tipOsNotSupported() {
      return Align(
        alignment: Alignment.topLeft,
        child: Text(translate('printer-os-requirement-tip')),
      ).marginOnly(left: _kCardLeftMargin);
    }

    Widget tipClientNotInstalled() {
      return Align(
        alignment: Alignment.topLeft,
        child:
            Text(translate('printer-requires-installed-{$appName}-client-tip')),
      ).marginOnly(left: _kCardLeftMargin);
    }

    Widget tipPrinterNotInstalled() {
      final failedMsg = ''.obs;
      platformFFI.registerEventHandler(
          'install-printer-res', 'install-printer-res', (evt) async {
        if (evt['success'] as bool) {
          setState(() {});
        } else {
          failedMsg.value = evt['msg'] as String;
        }
      }, replace: true);
      return Column(children: [
        Obx(
          () => failedMsg.value.isNotEmpty
              ? Offstage()
              : Align(
                  alignment: Alignment.topLeft,
                  child: Text(translate('printer-{$appName}-not-installed-tip'))
                      .marginOnly(bottom: 10.0),
                ),
        ),
        Obx(
          () => failedMsg.value.isEmpty
              ? Offstage()
              : Align(
                  alignment: Alignment.topLeft,
                  child: Text(failedMsg.value,
                          style: DefaultTextStyle.of(context)
                              .style
                              .copyWith(color: Colors.red))
                      .marginOnly(bottom: 10.0)),
        ),
        _Button('Install {$appName} Printer', () {
          failedMsg.value = '';
          bind.mainSetCommon(key: 'install-printer', value: '');
        })
      ]).marginOnly(left: _kCardLeftMargin, bottom: 2.0);
    }

    Widget tipReady() {
      return Align(
        alignment: Alignment.topLeft,
        child: Text(translate('printer-{$appName}-ready-tip')),
      ).marginOnly(left: _kCardLeftMargin);
    }

    final installed = bind.mainIsInstalled();
    // `is-printer-installed` may fail, but it's rare case.
    // Add additional error message here if it's really needed.
    final isPrinterInstalled =
        bind.mainGetCommonSync(key: 'is-printer-installed') == 'true';

    final List<Widget> children = [];
    if (!isSupportPrinterDriver) {
      children.add(tipOsNotSupported());
    } else {
      children.addAll([
        if (!installed) tipClientNotInstalled(),
        if (installed && !isPrinterInstalled) tipPrinterNotInstalled(),
        if (installed && isPrinterInstalled) tipReady()
      ]);
    }
    return _Card(title: 'Outgoing Print Jobs', children: children);
  }

  Widget incoming(BuildContext context) {
    onRadioChanged(String value) async {
      await bind.mainSetLocalOption(
          key: kKeyPrinterIncomingJobAction, value: value);
      setState(() {});
    }

    PrinterOptions printerOptions = PrinterOptions.load();
    return _Card(title: 'Incoming Print Jobs', children: [
      _Radio(context,
          value: kValuePrinterIncomingJobDismiss,
          groupValue: printerOptions.action,
          label: 'Dismiss',
          onChanged: onRadioChanged),
      _Radio(context,
          value: kValuePrinterIncomingJobDefault,
          groupValue: printerOptions.action,
          label: 'use-the-default-printer-tip',
          onChanged: onRadioChanged),
      _Radio(context,
          value: kValuePrinterIncomingJobSelected,
          groupValue: printerOptions.action,
          label: 'use-the-selected-printer-tip',
          onChanged: onRadioChanged),
      if (printerOptions.printerNames.isNotEmpty)
        ComboBox(
          initialKey: printerOptions.printerName,
          keys: printerOptions.printerNames,
          values: printerOptions.printerNames,
          enabled: printerOptions.action == kValuePrinterIncomingJobSelected,
          onChanged: (value) async {
            await bind.mainSetLocalOption(
                key: kKeyPrinterSelected, value: value);
            setState(() {});
          },
        ).marginOnly(left: 10),
      _OptionCheckBox(
        context,
        'auto-print-tip',
        kKeyPrinterAllowAutoPrint,
        isServer: false,
        enabled: printerOptions.action != kValuePrinterIncomingJobDismiss,
      )
    ]);
  }
}

class _About extends StatefulWidget {
  const _About({Key? key}) : super(key: key);

  @override
  State<_About> createState() => _AboutState();
}

class _AboutState extends State<_About> {
  @override
  Widget build(BuildContext context) {
    return futureBuilder(future: () async {
      final license = await bind.mainGetLicense();
      final version = await bind.mainGetVersion();
      final buildDate = await bind.mainGetBuildDate();
      final fingerprint = await bind.mainGetFingerprint();
      return {
        'license': license,
        'version': version,
        'buildDate': buildDate,
        'fingerprint': fingerprint
      };
    }(), hasData: (data) {
      final license = data['license'].toString();
      final version = data['version'].toString();
      final buildDate = data['buildDate'].toString();
      final fingerprint = data['fingerprint'].toString();
      const linkStyle = TextStyle(decoration: TextDecoration.underline);
      final scrollController = ScrollController();
      return SingleChildScrollView(
        controller: scrollController,
        child: _Card(title: translate('About RustDesk'), children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(
                height: 8.0,
              ),
              SelectionArea(
                  child: Text('${translate('Version')}: $version')
                      .marginSymmetric(vertical: 4.0)),
              SelectionArea(
                  child: Text('${translate('Build Date')}: $buildDate')
                      .marginSymmetric(vertical: 4.0)),
              if (!isWeb)
                SelectionArea(
                    child: Text('${translate('Fingerprint')}: $fingerprint')
                        .marginSymmetric(vertical: 4.0)),
              InkWell(
                  onTap: () {
                    launchUrlString('https://rustdesk.com/privacy.html');
                  },
                  child: Text(
                    translate('Privacy Statement'),
                    style: linkStyle,
                  ).marginSymmetric(vertical: 4.0)),
              InkWell(
                  onTap: () {
                    launchUrlString('https://rustdesk.com');
                  },
                  child: Text(
                    translate('Website'),
                    style: linkStyle,
                  ).marginSymmetric(vertical: 4.0)),
              Container(
                decoration: const BoxDecoration(color: Color(0xFF2c8cff)),
                padding:
                    const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
                child: SelectionArea(
                    child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Copyright © ${DateTime.now().toString().substring(0, 4)} Purslane Ltd.\n$license',
                            style: const TextStyle(color: Colors.white),
                          ),
                          Text(
                            translate('Slogan_tip'),
                            style: TextStyle(
                                fontWeight: FontWeight.w800,
                                color: Colors.white),
                          )
                        ],
                      ),
                    ),
                  ],
                )),
              ).marginSymmetric(vertical: 4.0)
            ],
          ).marginOnly(left: _kContentHMargin)
        ]),
      );
    });
  }
}

//#endregion

//#region components

// ignore: non_constant_identifier_names
Widget _Card(
    {required String title,
    required List<Widget> children,
    List<Widget>? title_suffix}) {
  return Row(
    children: [
      Flexible(
        child: SizedBox(
          width: _kCardFixedWidth,
          child: Card(
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                        child: Text(
                      translate(title),
                      textAlign: TextAlign.start,
                      style: const TextStyle(
                        fontSize: _kTitleFontSize,
                      ),
                    )),
                    ...?title_suffix
                  ],
                ).marginOnly(left: _kContentHMargin, top: 10, bottom: 10),
                ...children
                    .map((e) => e.marginOnly(top: 4, right: _kContentHMargin)),
              ],
            ).marginOnly(bottom: 10),
          ).marginOnly(left: _kCardLeftMargin, top: 15),
        ),
      ),
    ],
  );
}

// ignore: non_constant_identifier_names
Widget _OptionCheckBox(
  BuildContext context,
  String label,
  String key, {
  Function(bool)? update,
  bool reverse = false,
  bool enabled = true,
  Icon? checkedIcon,
  bool? fakeValue,
  bool isServer = true,
  bool Function()? optGetter,
  Future<void> Function(String, bool)? optSetter,
}) {
  getOpt() => optGetter != null
      ? optGetter()
      : (isServer
          ? mainGetBoolOptionSync(key)
          : mainGetLocalBoolOptionSync(key));
  bool value = getOpt();
  final isOptFixed = isOptionFixed(key);
  if (reverse) value = !value;
  var ref = value.obs;
  onChanged(option) async {
    if (option != null) {
      if (reverse) option = !option;
      final setter =
          optSetter ?? (isServer ? mainSetBoolOption : mainSetLocalBoolOption);
      await setter(key, option);
      final readOption = getOpt();
      if (reverse) {
        ref.value = !readOption;
      } else {
        ref.value = readOption;
      }
      update?.call(readOption);
    }
  }

  if (fakeValue != null) {
    ref.value = fakeValue;
    enabled = false;
  }

  return GestureDetector(
    child: Obx(
      () => Row(
        children: [
          Checkbox(
                  value: ref.value,
                  onChanged: enabled && !isOptFixed ? onChanged : null)
              .marginOnly(right: 5),
          Offstage(
            offstage: !ref.value || checkedIcon == null,
            child: checkedIcon?.marginOnly(right: 5),
          ),
          Expanded(
              child: Text(
            translate(label),
            style: TextStyle(color: disabledTextColor(context, enabled)),
          ))
        ],
      ),
    ).marginOnly(left: _kCheckBoxLeftMargin),
    onTap: enabled && !isOptFixed
        ? () {
            onChanged(!ref.value);
          }
        : null,
  );
}

// ignore: non_constant_identifier_names
Widget _Radio<T>(BuildContext context,
    {required T value,
    required T groupValue,
    required String label,
    required Function(T value)? onChanged,
    bool autoNewLine = true}) {
  final onChange2 = onChanged != null
      ? (T? value) {
          if (value != null) {
            onChanged(value);
          }
        }
      : null;
  return GestureDetector(
    child: Row(
      children: [
        Radio<T>(value: value, groupValue: groupValue, onChanged: onChange2),
        Expanded(
          child: Text(translate(label),
                  overflow: autoNewLine ? null : TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: _kContentFontSize,
                      color: disabledTextColor(context, onChange2 != null)))
              .marginOnly(left: 5),
        ),
      ],
    ).marginOnly(left: _kRadioLeftMargin),
    onTap: () => onChange2?.call(value),
  );
}

class WaylandCard extends StatefulWidget {
  const WaylandCard({Key? key}) : super(key: key);

  @override
  State<WaylandCard> createState() => _WaylandCardState();
}

class _WaylandCardState extends State<WaylandCard> {
  final restoreTokenKey = 'wayland-restore-token';
  static const _kClearShortcutsInhibitorEventKey =
      'clear-gnome-shortcuts-inhibitor-permission-res';
  final _clearShortcutsInhibitorFailedMsg = ''.obs;
  // Don't show the shortcuts permission reset button for now.
  // Users can change it manually:
  //   "Settings" -> "Apps" -> "RustDesk" -> "Permissions" -> "Inhibit Shortcuts".
  // For resetting(clearing) the permission from the portal permission store, you can
  // use (replace <desktop-id> with the RustDesk desktop file ID):
  //   busctl --user call org.freedesktop.impl.portal.PermissionStore \
  //   /org/freedesktop/impl/portal/PermissionStore org.freedesktop.impl.portal.PermissionStore \
  //   DeletePermission sss "gnome" "shortcuts-inhibitor" "<desktop-id>"
  // On a native install this is typically "rustdesk.desktop"; on Flatpak it is usually
  // the exported desktop ID derived from the Flatpak app-id (e.g. "com.rustdesk.RustDesk.desktop").
  //
  // We may add it back in the future if needed.
  final showResetInhibitorPermission = false;

  @override
  void initState() {
    super.initState();
    if (showResetInhibitorPermission) {
      platformFFI.registerEventHandler(
          _kClearShortcutsInhibitorEventKey, _kClearShortcutsInhibitorEventKey,
          (evt) async {
        if (!mounted) return;
        if (evt['success'] == true) {
          setState(() {});
        } else {
          _clearShortcutsInhibitorFailedMsg.value =
              evt['msg'] as String? ?? 'Unknown error';
        }
      });
    }
  }

  @override
  void dispose() {
    if (showResetInhibitorPermission) {
      platformFFI.unregisterEventHandler(
          _kClearShortcutsInhibitorEventKey, _kClearShortcutsInhibitorEventKey);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return futureBuilder(
      future: bind.mainHandleWaylandScreencastRestoreToken(
          key: restoreTokenKey, value: "get"),
      hasData: (restoreToken) {
        final hasShortcutsPermission = showResetInhibitorPermission &&
            bind.mainGetCommonSync(
                    key: "has-gnome-shortcuts-inhibitor-permission") ==
                "true";

        final children = [
          if (restoreToken.isNotEmpty)
            _buildClearScreenSelection(context, restoreToken),
          if (hasShortcutsPermission)
            _buildClearShortcutsInhibitorPermission(context),
        ];
        return Offstage(
          offstage: children.isEmpty,
          child: _Card(title: 'Wayland', children: children),
        );
      },
    );
  }

  Widget _buildClearScreenSelection(BuildContext context, String restoreToken) {
    onConfirm() async {
      final msg = await bind.mainHandleWaylandScreencastRestoreToken(
          key: restoreTokenKey, value: "clear");
      gFFI.dialogManager.dismissAll();
      if (msg.isNotEmpty) {
        msgBox(gFFI.sessionId, 'custom-nocancel', 'Error', msg, '',
            gFFI.dialogManager);
      } else {
        setState(() {});
      }
    }

    showConfirmMsgBox() => msgBoxCommon(
            gFFI.dialogManager,
            'Confirmation',
            Text(
              translate('confirm_clear_Wayland_screen_selection_tip'),
            ),
            [
              dialogButton('OK', onPressed: onConfirm),
              dialogButton('Cancel',
                  onPressed: () => gFFI.dialogManager.dismissAll())
            ]);

    return _Button(
      'Clear Wayland screen selection',
      showConfirmMsgBox,
      tip: 'clear_Wayland_screen_selection_tip',
      style: ButtonStyle(
        backgroundColor: MaterialStateProperty.all<Color>(
            Theme.of(context).colorScheme.error.withOpacity(0.75)),
      ),
    );
  }

  Widget _buildClearShortcutsInhibitorPermission(BuildContext context) {
    onConfirm() {
      _clearShortcutsInhibitorFailedMsg.value = '';
      bind.mainSetCommon(
          key: "clear-gnome-shortcuts-inhibitor-permission", value: "");
      gFFI.dialogManager.dismissAll();
    }

    showConfirmMsgBox() => msgBoxCommon(
            gFFI.dialogManager,
            'Confirmation',
            Text(
              translate('confirm-clear-shortcuts-inhibitor-permission-tip'),
            ),
            [
              dialogButton('OK', onPressed: onConfirm),
              dialogButton('Cancel',
                  onPressed: () => gFFI.dialogManager.dismissAll())
            ]);

    return Column(children: [
      Obx(
        () => _clearShortcutsInhibitorFailedMsg.value.isEmpty
            ? Offstage()
            : Align(
                alignment: Alignment.topLeft,
                child: Text(_clearShortcutsInhibitorFailedMsg.value,
                        style: DefaultTextStyle.of(context)
                            .style
                            .copyWith(color: Colors.red))
                    .marginOnly(bottom: 10.0)),
      ),
      _Button(
        'Reset keyboard shortcuts permission',
        showConfirmMsgBox,
        tip: 'clear-shortcuts-inhibitor-permission-tip',
        style: ButtonStyle(
          backgroundColor: MaterialStateProperty.all<Color>(
              Theme.of(context).colorScheme.error.withOpacity(0.75)),
        ),
      ),
    ]);
  }
}

// ignore: non_constant_identifier_names
Widget _Button(String label, Function() onPressed,
    {bool enabled = true, String? tip, ButtonStyle? style}) {
  var button = ElevatedButton(
    onPressed: enabled ? onPressed : null,
    child: Text(
      translate(label),
    ).marginSymmetric(horizontal: 15),
    style: style,
  );
  StatefulWidget child;
  if (tip == null) {
    child = button;
  } else {
    child = Tooltip(message: translate(tip), child: button);
  }
  return Row(children: [
    child,
  ]).marginOnly(left: _kContentHMargin);
}

// ignore: non_constant_identifier_names
Widget _SubButton(String label, Function() onPressed, [bool enabled = true]) {
  return Row(
    children: [
      ElevatedButton(
        onPressed: enabled ? onPressed : null,
        child: Text(
          translate(label),
        ).marginSymmetric(horizontal: 15),
      ),
    ],
  ).marginOnly(left: _kContentHSubMargin);
}

// ignore: non_constant_identifier_names
Widget _SubLabeledWidget(BuildContext context, String label, Widget child,
    {bool enabled = true}) {
  return Row(
    children: [
      Text(
        '${translate(label)}: ',
        style: TextStyle(color: disabledTextColor(context, enabled)),
      ),
      SizedBox(
        width: 10,
      ),
      child,
    ],
  ).marginOnly(left: _kContentHSubMargin);
}

Widget _lock(
  bool locked,
  String label,
  Function() onUnlock,
) {
  return Offstage(
      offstage: !locked,
      child: Row(
        children: [
          Flexible(
            child: SizedBox(
              width: _kCardFixedWidth,
              child: Card(
                child: ElevatedButton(
                  child: SizedBox(
                      height: 25,
                      child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(
                              Icons.security_sharp,
                              size: 20,
                            ),
                            Text(translate(label)).marginOnly(left: 5),
                          ]).marginSymmetric(vertical: 2)),
                  onPressed: () async {
                    final unlockPin = bind.mainGetUnlockPin();
                    if (unlockPin.isEmpty || isUnlockPinDisabled()) {
                      bool checked = await callMainCheckSuperUserPermission();
                      if (checked) {
                        onUnlock();
                      }
                    } else {
                      checkUnlockPinDialog(unlockPin, onUnlock);
                    }
                  },
                ).marginSymmetric(horizontal: 2, vertical: 4),
              ).marginOnly(left: _kCardLeftMargin),
            ).marginOnly(top: 10),
          ),
        ],
      ));
}

_LabeledTextField(
    BuildContext context,
    String label,
    TextEditingController controller,
    String errorText,
    bool enabled,
    bool secure) {
  return Table(
    columnWidths: const {
      0: FixedColumnWidth(150),
      1: FlexColumnWidth(),
    },
    defaultVerticalAlignment: TableCellVerticalAlignment.middle,
    children: [
      TableRow(
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: Text(
              '${translate(label)}:',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 16,
                color: disabledTextColor(context, enabled),
              ),
            ),
          ),
          TextField(
            controller: controller,
            enabled: enabled,
            obscureText: secure,
            autocorrect: false,
            decoration: InputDecoration(
              errorText: errorText.isNotEmpty ? errorText : null,
            ),
            style: TextStyle(
              color: disabledTextColor(context, enabled),
            ),
          ).workaroundFreezeLinuxMint(),
        ],
      ),
    ],
  ).marginOnly(bottom: 8);
}

class _CountDownButton extends StatefulWidget {
  _CountDownButton({
    Key? key,
    required this.text,
    required this.second,
    required this.onPressed,
  }) : super(key: key);
  final String text;
  final VoidCallback? onPressed;
  final int second;

  @override
  State<_CountDownButton> createState() => _CountDownButtonState();
}

class _CountDownButtonState extends State<_CountDownButton> {
  bool _isButtonDisabled = false;

  late int _countdownSeconds = widget.second;

  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startCountdownTimer() {
    _timer = Timer.periodic(Duration(seconds: 1), (timer) {
      if (_countdownSeconds <= 0) {
        setState(() {
          _isButtonDisabled = false;
        });
        timer.cancel();
      } else {
        setState(() {
          _countdownSeconds--;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ElevatedButton(
      onPressed: _isButtonDisabled
          ? null
          : () {
              widget.onPressed?.call();
              setState(() {
                _isButtonDisabled = true;
                _countdownSeconds = widget.second;
              });
              _startCountdownTimer();
            },
      child: Text(
        _isButtonDisabled ? '$_countdownSeconds s' : translate(widget.text),
      ),
    );
  }
}

//#endregion

//#region dialogs

void changeSocks5Proxy() async {
  var socks = await bind.mainGetSocks();

  String proxy = '';
  String proxyMsg = '';
  String username = '';
  String password = '';
  if (socks.length == 3) {
    proxy = socks[0];
    username = socks[1];
    password = socks[2];
  }
  var proxyController = TextEditingController(text: proxy);
  var userController = TextEditingController(text: username);
  var pwdController = TextEditingController(text: password);
  RxBool obscure = true.obs;

  // proxy settings
  // The following option is a not real key, it is just used for custom client advanced settings.
  const String optionProxyUrl = "proxy-url";
  final isOptFixed = isOptionFixed(optionProxyUrl);

  var isInProgress = false;
  gFFI.dialogManager.show((setState, close, context) {
    submit() async {
      setState(() {
        proxyMsg = '';
        isInProgress = true;
      });
      cancel() {
        setState(() {
          isInProgress = false;
        });
      }

      proxy = proxyController.text.trim();
      username = userController.text.trim();
      password = pwdController.text.trim();

      if (proxy.isNotEmpty) {
        String domainPort = proxy;
        if (domainPort.contains('://')) {
          domainPort = domainPort.split('://')[1];
        }
        proxyMsg = translate(await bind.mainTestIfValidServer(
            server: domainPort, testWithProxy: false));
        if (proxyMsg.isEmpty) {
          // ignore
        } else {
          cancel();
          return;
        }
      }
      await bind.mainSetSocks(
          proxy: proxy, username: username, password: password);
      close();
    }

    return CustomAlertDialog(
      title: Text(translate('Socks5/Http(s) Proxy')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 500),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (!isMobile)
                  ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 140),
                    child: Align(
                        alignment: Alignment.centerRight,
                        child: Row(
                          children: [
                            Text(
                              translate('Server'),
                            ).marginOnly(right: 4),
                            Tooltip(
                              waitDuration: Duration(milliseconds: 0),
                              message: translate("default_proxy_tip"),
                              child: Icon(
                                Icons.help_outline_outlined,
                                size: 16,
                                color: Theme.of(context)
                                    .textTheme
                                    .titleLarge
                                    ?.color
                                    ?.withOpacity(0.5),
                              ),
                            ),
                          ],
                        )).marginOnly(right: 10),
                  ),
                Expanded(
                  child: TextField(
                    decoration: InputDecoration(
                      errorText: proxyMsg.isNotEmpty ? proxyMsg : null,
                      labelText: isMobile ? translate('Server') : null,
                      helperText:
                          isMobile ? translate("default_proxy_tip") : null,
                      helperMaxLines: isMobile ? 3 : null,
                    ),
                    controller: proxyController,
                    autofocus: true,
                    enabled: !isOptFixed,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ).marginOnly(bottom: 8),
            Row(
              children: [
                if (!isMobile)
                  ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 140),
                      child: Text(
                        '${translate("Username")}:',
                        textAlign: TextAlign.right,
                      ).marginOnly(right: 10)),
                Expanded(
                  child: TextField(
                    controller: userController,
                    decoration: InputDecoration(
                      labelText: isMobile ? translate('Username') : null,
                    ),
                    enabled: !isOptFixed,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ).marginOnly(bottom: 8),
            Row(
              children: [
                if (!isMobile)
                  ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 140),
                      child: Text(
                        '${translate("Password")}:',
                        textAlign: TextAlign.right,
                      ).marginOnly(right: 10)),
                Expanded(
                  child: Obx(() => TextField(
                        obscureText: obscure.value,
                        decoration: InputDecoration(
                            labelText: isMobile ? translate('Password') : null,
                            suffixIcon: IconButton(
                                onPressed: () => obscure.value = !obscure.value,
                                icon: Icon(obscure.value
                                    ? Icons.visibility_off
                                    : Icons.visibility))),
                        controller: pwdController,
                        enabled: !isOptFixed,
                        maxLength: bind.mainMaxEncryptLen(),
                      ).workaroundFreezeLinuxMint()),
                ),
              ],
            ),
            // NOT use Offstage to wrap LinearProgressIndicator
            if (isInProgress)
              const LinearProgressIndicator().marginOnly(top: 8),
          ],
        ),
      ),
      actions: [
        dialogButton('Cancel', onPressed: close, isOutline: true),
        if (!isOptFixed) dialogButton('OK', onPressed: submit),
      ],
      onSubmit: submit,
      onCancel: close,
    );
  });
}

Widget _buildVddGuideStep(
  BuildContext context, {
  required String step,
  required String title,
  required String desc,
}) {
  final primaryColor = Theme.of(context).colorScheme.primary;
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 10,
          backgroundColor: primaryColor,
          child: Text(
            step,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                desc,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).textTheme.bodySmall?.color ??
                      Colors.grey,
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

void showVddGuideDialog(BuildContext context) {
  final isZh = localeName.startsWith('zh');
  const vddReleaseUrl =
      'https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23';

  gFFI.dialogManager.show((setState, close, ctx) {
    return CustomAlertDialog(
      title: Row(
        children: [
          Icon(Icons.monitor, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Text(
            isZh ? 'VDD 虚拟显示驱动安装与极速配置指南' : 'VDD Virtual Display Driver Guide',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
        ],
      ),
      contentBoxConstraints:
          const BoxConstraints(maxWidth: 620, maxHeight: 520),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary.withOpacity(0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color:
                      Theme.of(context).colorScheme.primary.withOpacity(0.2),
                ),
              ),
              child: Text(
                isZh
                    ? '💡 优势原理：VDD (Virtual-Display-Driver) 基于微软 IddCx 架构，支持原生 GPU 硬件加速与 DXGI 显存直通抓屏，可解锁 120Hz/144Hz 高刷并完美匹配平板原生分辨率（如 16:10 1920x1200），比通用虚拟驱动延迟更低、操作更加丝滑跟手。'
                    : '💡 Why VDD: Virtual-Display-Driver uses Microsoft IddCx indirect display architecture with native GPU acceleration and zero-copy DXGI capture, supporting 120Hz/144Hz and custom tablet aspect ratios for ultra-low latency.',
                style: const TextStyle(fontSize: 13, height: 1.45),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              isZh ? '【安装与配置指南】' : '【Installation & Setup Steps】',
              style:
                  const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
            ),
            const SizedBox(height: 10),
            _buildVddGuideStep(
              context,
              step: '1',
              title: isZh ? '下载驱动包与 VDD Control 控制台' : 'Download VDD & VDD Control',
              desc: isZh
                  ? '点击下方“打开发布页”按钮进入 GitHub，下载 Virtual-Display-Driver (包含 VDD Control) 并解压到电脑本地。'
                  : 'Click "Open GitHub Release" below to download Virtual-Display-Driver (with VDD Control) and extract it.',
            ),
            _buildVddGuideStep(
              context,
              step: '2',
              title: isZh ? '安装驱动程序' : 'Install Driver',
              desc: isZh
                  ? '右键以管理员身份运行解压目录中的 install.bat 或驱动安装程序，根据提示完成证书导入与驱动安装。'
                  : 'Right click install.bat and Run as Administrator to import certificate and register the IddCx driver.',
            ),
            _buildVddGuideStep(
              context,
              step: '3',
              title: isZh ? '在 VDD Control 中配置平板高刷分辨率' : 'Configure Resolution & 120Hz',
              desc: isZh
                  ? '运行 VDD Control (或编辑 vdd_settings.xml)，添加匹配你平板屏幕的原生分辨率与高刷新率（例如 1920x1200 @ 120Hz 或 2560x1600 @ 120Hz），并开启至少 1 个虚拟屏幕。'
                  : 'Open VDD Control (or edit vdd_settings.xml), add your tablet resolution (e.g. 1920x1200 or 2560x1600 @ 120Hz), and enable at least 1 virtual display.',
            ),
            _buildVddGuideStep(
              context,
              step: '4',
              title: isZh ? 'RustDesk 自动极速接管' : 'Enjoy Low Latency in RustDesk',
              desc: isZh
                  ? '当前虚拟显示器驱动保持选择“VDD”。插上 USB 数据线或发起副屏连接，RustDesk 会自动识别并复用 VDD 虚拟显示器，以 120FPS 极速帧率流畅运行！'
                  : 'Keep "VDD" selected. When connecting via USB or secondary display, RustDesk will automatically reuse the VDD display at 120FPS.',
            ),
          ],
        ),
      ),
      actions: [
        dialogButton(
          isZh ? '打开下载页面 (GitHub)' : 'Open GitHub Release',
          icon: const Icon(Icons.open_in_new, size: 16),
          onPressed: () async {
            await launchUrl(Uri.parse(vddReleaseUrl));
          },
        ),
        dialogButton(
          'Close',
          isOutline: true,
          onPressed: close,
        ),
      ],
    );
  });
}

Future<void> showWebTrustedClientsDialog(BuildContext context) async {
  String fmtTs(dynamic raw) {
    final ts = int.tryParse('${raw ?? 0}') ?? 0;
    if (ts <= 0) return '未知';
    final dt = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
        '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  }

  List<Map<String, dynamic>> items = [];
  var loading = true;

  Future<void> reload(void Function(VoidCallback) setDlgState) async {
    final raw = await bind.mainGetCommon(key: 'web-trusted-clients-list');
    List<Map<String, dynamic>> parsed = [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      parsed =
          list.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    } catch (_) {}
    setDlgState(() {
      items = parsed;
      loading = false;
    });
  }

  var started = false;
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlgState) {
        if (!started) {
          started = true;
          reload(setDlgState);
        }
        return AlertDialog(
          title: const Text('已记忆的 Web 客户端授权'),
          content: SizedBox(
            width: 520,
            height: 360,
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : items.isEmpty
                    ? const Center(child: Text('暂无已记忆的客户端'))
                    : ListView.separated(
                        itemCount: items.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (ctx, i) {
                          final it = items[i];
                          final cid = '${it['client_id'] ?? ''}';
                          final ip = '${it['ip'] ?? ''}';
                          final mode = '${it['auth_mode'] ?? ''}';
                          final firstTs = fmtTs(it['first_auth_ts']);
                          final lastTs = fmtTs(it['last_access_ts']);
                          return ListTile(
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 2),
                            title: Text(
                              'ID: $cid',
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              'IP: ${ip.isEmpty ? '未知' : ip}  ·  方式: ${mode.isEmpty ? '未知' : mode}\n'
                              '最近访问: $lastTs  |  首次授权: $firstTs',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            trailing: IconButton(
                              tooltip: '删除此设备授权',
                              icon: const Icon(Icons.delete_outline,
                                  color: Colors.redAccent),
                              onPressed: () async {
                                await bind.mainSetCommon(
                                  key: 'remove-web-trusted-client',
                                  value: cid,
                                );
                                if (ctx.mounted) {
                                  await reload(setDlgState);
                                }
                              },
                            ),
                          );
                        },
                      ),
          ),
          actions: [
            TextButton(
              onPressed: () => reload(setDlgState),
              child: const Text('刷新'),
            ),
            if (items.isNotEmpty)
              TextButton(
                onPressed: () async {
                  await bind.mainSetOption(
                      key: 'web-trusted-clients', value: '');
                  if (ctx.mounted) {
                    await reload(setDlgState);
                  }
                },
                child: const Text('全部清空', style: TextStyle(color: Colors.red)),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Close')),
            ),
          ],
        );
      },
    ),
  );
}

Future<void> showWebAccessHistoryDialog(BuildContext context) async {
  String fmtTs(dynamic raw) {
    final ts = int.tryParse('${raw ?? 0}') ?? 0;
    if (ts <= 0) return '未知';
    final dt = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
        '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  }

  String fmtDur(dynamic raw) {
    final secs = int.tryParse('${raw ?? 0}') ?? 0;
    if (secs < 60) return '$secs秒';
    final m = secs ~/ 60;
    final s = secs % 60;
    if (m < 60) return '$m分$s秒';
    final h = m ~/ 60;
    final rm = m % 60;
    return '$h小时$rm分$s秒';
  }

  List<Map<String, dynamic>> records = [];
  var loading = true;

  Future<void> reload(void Function(VoidCallback) setDlgState) async {
    final raw = await bind.mainGetCommon(key: 'web-access-history');
    List<Map<String, dynamic>> parsed = [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      parsed =
          list.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    } catch (_) {}
    setDlgState(() {
      records = parsed;
      loading = false;
    });
  }

  var started = false;
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlgState) {
        if (!started) {
          started = true;
          reload(setDlgState);
        }
        return AlertDialog(
          title: const Text('Web 客户端接入历史记录'),
          content: SizedBox(
            width: 560,
            height: 380,
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : records.isEmpty
                    ? const Center(child: Text('暂无接入历史记录'))
                    : ListView.separated(
                        itemCount: records.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (ctx, i) {
                          final r = records[i];
                          final active = r['active'] == true;
                          final ip = '${r['ip'] ?? ''}';
                          final ipLoc = '${r['ip_location'] ?? ''}';
                          final cid = '${r['client_id'] ?? ''}';
                          final method = '${r['auth_method'] ?? ''}';
                          final connTs = fmtTs(r['connect_ts']);
                          final dur = fmtDur(r['duration_secs']);
                          final ipText = ip.isEmpty
                              ? '未知'
                              : (ipLoc.isNotEmpty ? '$ip ($ipLoc)' : ip);
                          return ListTile(
                            dense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 2),
                            title: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 1),
                                  margin: const EdgeInsets.only(right: 8),
                                  decoration: BoxDecoration(
                                    color: active
                                        ? Colors.green.withOpacity(0.18)
                                        : Colors.grey.withOpacity(0.18),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    active ? '在线' : '已断开',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color:
                                          active ? Colors.green : Colors.grey,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    'IP: $ipText  ·  ID: ${cid.isEmpty ? '未提供' : cid}',
                                    style: const TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                            subtitle: Text(
                              '方式: $method  ·  接入: $connTs  ·  时长: $dur',
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            trailing: active
                                ? TextButton(
                                    onPressed: () async {
                                      final rid = '${r['id'] ?? ''}';
                                      if (rid.isEmpty) return;
                                      await bind.mainSetCommon(
                                        key: 'kick-web-client',
                                        value: rid,
                                      );
                                      if (ctx.mounted) {
                                        await reload(setDlgState);
                                      }
                                    },
                                    style: TextButton.styleFrom(
                                      foregroundColor: Colors.red,
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8),
                                    ),
                                    child: const Text('踢除'),
                                  )
                                : null,
                          );
                        },
                      ),
          ),
          actions: [
            TextButton(
              onPressed: () => reload(setDlgState),
              child: const Text('刷新'),
            ),
            if (records.any((r) => r['active'] == true))
              TextButton(
                onPressed: () async {
                  await bind.mainSetCommon(
                      key: 'kick-web-client', value: 'ALL');
                  if (ctx.mounted) {
                    await reload(setDlgState);
                  }
                },
                child: const Text('踢除全部在线',
                    style: TextStyle(color: Colors.red)),
              ),
            if (records.isNotEmpty)
              TextButton(
                onPressed: () async {
                  await bind.mainSetCommon(
                      key: 'clear-web-access-history', value: '');
                  if (ctx.mounted) {
                    await reload(setDlgState);
                  }
                },
                child:
                    const Text('清空历史', style: TextStyle(color: Colors.red)),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Close')),
            ),
          ],
        );
      },
    ),
  );
}

//#endregion
