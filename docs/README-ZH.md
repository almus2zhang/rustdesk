<p align="center">
  <img src="../res/logo-header.svg" alt="RustDesk - Your remote desktop"><br>
  <a href="#免费的公共服务器">服务器</a> •
  <a href="#基本构建步骤">编译</a> •
  <a href="#使用-Docker-编译">Docker</a> •
  <a href="#文件结构">结构</a> •
  <a href="#截图">截图</a><br>
  [<a href="../README.md">English</a>] | [<a href="README-UA.md">Українська</a>] | [<a href="README-CS.md">česky</a>] | [<a href="README-HU.md">Magyar</a>] | [<a href="README-ES.md">Español</a>] | [<a href="README-FA.md">فارسی</a>] | [<a href="README-FR.md">Français</a>] | [<a href="README-DE.md">Deutsch</a>] | [<a href="README-PL.md">Polski</a>] | [<a href="README-ID.md">Indonesian</a>] | [<a href="README-FI.md">Suomi</a>] | [<a href="README-ML.md">മലയാളം</a>] | [<a href="README-JP.md">日本語</a>] | [<a href="README-NL.md">Nederlands</a>] | [<a href="README-IT.md">Italiano</a>] | [<a href="README-RU.md">Русский</a>] | [<a href="README-PTBR.md">Português (Brasil)</a>] | [<a href="README-EO.md">Esperanto</a>] | [<a href="README-KR.md">한국어</a>] | [<a href="README-AR.md">العربي</a>] | [<a href="README-VN.md">Tiếng Việt</a>] | [<a href="README-GR.md">Ελληνικά</a>]<br>
</p>

> [!CAUTION]
> **免责声明:** <br>
> RustDesk 的开发人员不纵容或支持任何不道德或非法的软件使用行为。滥用行为，例如未经授权的访问、控制或侵犯隐私，严格违反我们的准则。作者对应用程序的任何滥用行为概不负责。

> [!IMPORTANT]
> **免责声明与说明:** <br>
> 本软件基于rustdesk官方源码用AI工具修改后编译而成，为个人自用，使用本软件造成的一切后果由使用者承担，如不接受请删除本软件。建议从官方拉取源码，根据功能说明自行修改编译。修改版支持txt:dns连接，使用方法：https://ken.nasnas.site/archives/lucky-stun-txt-rustdesk

与我们交流: [知乎](https://www.zhihu.com/people/rustdesk) | [Discord](https://discord.gg/nDceKgxnkV) | [Reddit](https://www.reddit.com/r/rustdesk) | [YouTube](https://www.youtube.com/@rustdesk)

[![RustDesk Server Pro](https://img.shields.io/badge/RustDesk%20Server%20Pro-%E9%AB%98%E7%BA%A7%E5%8A%9F%E8%83%BD-blue)](https://rustdesk.com/pricing.html)

远程桌面软件，开箱即用，无需任何配置。您完全掌控数据，不用担心安全问题。您可以使用我们的注册/中继服务器，
或者[自己设置](https://rustdesk.com/server)，
亦或者[开发您的版本](https://github.com/rustdesk/rustdesk-server-demo)。

### 核心定制特性 (Mod Features)
本项目针对个人自用与生产力场景，基于官方源码进行了深度拓展与优化：
- **动态 DNS 直连 (txt:dns)**：支持通过 DNS TXT 记录自动解析动态公网 `IP:端口`，配合 Lucky 等 STUN 打洞工具，实现 0 云服务器成本、独享物理宽带的极速 P2P 一键直连（使用教程详见：[Lucky STUN + DNS TXT 直连教程](https://ken.nasnas.site/archives/lucky-stun-txt-rustdesk)）。
- **安卓设备当独立副屏 (USB 设备投屏与 VDD 驱动)**：支持物理 USB 数据线免驱连接，将 Android 手机/平板极速扩展为 Windows 电脑的独立虚拟副屏。独享数百兆物理带宽与低于 0.5ms 超低延迟，免去物理显卡欺骗锁，支持自动唤醒、位置分辨率自动记忆、软件内一键重启 ADB 服务及 120 FPS 高帧率极速直通。
- **智能文本光标软键盘联动**：移动端检测到远程文本输入光标时自动弹出软键盘，支持可调延迟（0~1000ms）、光标与键盘安全间距调节、非文本光标触摸滑动收回方式选择；支持系统悬浮小键盘（豆包/小键盘模式）零偏移不挪动画布，软键盘收起后自动平滑复原画面原始位置。
- **全新移动端悬浮控制条与快捷键栏**：支持长按收起按钮自由切换横排/竖排布局、独立 ⌘ 快捷键工具栏一键折叠/展开、触控模式与鼠标模式高亮区分与快速切换。
- **单程序沉浸式操控与独立虚拟屏托管 (Single App Mode & App Dock)**：
  - **独立 VDD 虚拟屏生命周期托管**：进入单程序模式时，自动按手机/平板物理比例（如 2800x1264）寻找或动态创建最匹配的 VDD 虚拟屏幕。选定程序后，电脑端窗口自动迁移至该虚拟屏并自适应满屏居中，彻底消除多窗口杂乱与黑边干扰。
  - **底部紧凑型任务栏 (App Dock)**：底部常驻半透明精简任务栏，自动完整枚举前台应用与最小化窗口（基于 `GetWindowPlacement` 真实尺寸与 Alt-Tab 规则，智能过滤 RustDesk 本身及后台无用工具窗口），支持一键跨应用顺畅切换。
  - **按程序独立记忆缩放倍率**：支持 1.0x ~ 3.0x 自由缩放（推荐 2.0x），各程序独立持久化记忆放大倍率。切换窗口时自带过渡帧防抖重算，杜绝尺寸反复拉扯跳动。
  - **极速零延迟触控与双指捏合缩放**：移除了触控模式原有的 300ms 双击识别延迟，单点指令即点即达，跟手度大幅提升；支持单程序双指捏合缩放（Pinch-to-zoom）与单指平滑滚动。
  - **Windows 开始菜单与徽标键联动**：Dock 栏集成 Windows 开始徽标键，点击即可在当前屏幕快速呼出 Windows 开始菜单，画面智能贴合在软键盘正上方，操作自然高效。
- **屏幕左侧快捷手势区 (四向滚轮 / 原位左键单击 / 屏幕拖动调节)**：专为平板/手机鼠标模式打造。在屏幕左下侧（默认距底 80-180px，宽 100px）握持拇指自然下落处设立独立手势锚点区，按住即呈现 30% 灰度半透明遮罩：
  - **四向滚轮**：保持按住该区域，另一只手指在屏幕任意位置滑动即可连续触发四向远程鼠标滚轮滚动（上下/左右平滑滚动）；
  - **原位左键**：保持按住该区域，另一只手指在目标位置轻点（按下即抬起），鼠标指针瞬间移动至该点击位置并直接执行左键单击；
  - **松开瞬间复原**：左手拇指松开，遮罩瞬间消失，瞬间恢复常规轨迹球鼠标操控，与其他触控手势完全解耦且最高优先级拦截；
  - **屏幕实时拖动与尺寸调节**：在手势菜单中点击【在屏幕上拖动调整区域】，可直接在屏幕上上下自由拖动手势区位置（实时显示距底像素高度），拖动右上角调节手柄自由缩放宽/高；顶部提供最前位【完成保存】与【重置(80-180)】，调节框上方随动常驻绿色【✔ 完成】按钮；支持在手势面板一键开启/关闭，或长按控制栏【鼠标模式】图标一键快速切换。
- **VDD 手机/平板常用分辨率预置与屏幕比例自动匹配 (1:1 / 1.5:1 / 2:1 多档缩放)**：
  - 自动预置主流手机与平板常用分辨率到 `vdd_settings.xml`（包括 `1264x2800`、`1080x2400`、`1080x2340`、`1080x1920` 及平板 `1920x1200`、`2000x1280`、`2560x1600` 等横竖屏完整组合与 120Hz 高刷新率）。
  - **屏幕比例自动匹配**：连接 VDD 或切换分辨率时，可直接自动匹配客户端设备的物理屏幕长宽比，消除画面黑边。
  - **三档比例缩放一键切换**：在显示设置面板与分辨率菜单中提供三档即选即用比例：
    - **1:1 原生点对点**：极致清晰的物理级像素点对点显示（如 1264x2800 / 1080x2400）；
    - **1.5:1 舒适缩放**：在高清手机屏幕上兼顾清晰度与系统文字图标大小（如 842x1866 / 720x1600）；
    - **2:1 大图标缩放**：专为小尺寸手机优化的触控级大图标模式（如 632x1400），以及单程序模式下的 **2800x2160** 超大宽屏画布。
  - 完美支持横竖屏自动旋转保持比例，并支持命名管道 `RELOAD_DRIVER` 瞬间热重载。
- **DXGI 画面防冻结与驱动安装 UAC 提权修复**：修复 DXGI 显存直通时误释放帧导致的 `Kind(InvalidData)` 画面卡住问题，增加状态跟踪与异常自动重建；客户端内安装 VDD 驱动自动触发管理员 UAC 提权，彻底解决系统错误码 5 权限拒绝问题。
- **内置 Web 远程桌面与 `.avi` 伪装隧道 (v1.4.6.11)**：内置 `21120` 端口轻量级 Web 远程桌面服务（支持 `live.avi` 视频流与可选 `avi:` HTTP 伪装隧道），提供独立 Web 密码、邮箱密钥验证与 2FA 双重认证、防机器人校验、受信任设备、带 IP 归属地的访问历史、主动踢下线、桌面端弹窗授权、只读模式、音频流及移动端双指捏合缩放/触控板手势。
- **远程麦克风注入与设置解锁密码 (v1.4.6.11)**：支持通过虚拟声卡将控制端麦克风注入被控端（桌面/移动端控制栏统一麦克风按钮，默认自动接听语音）；被控期间默认锁定设置修改，支持输入预设设置密码临时解锁修改设置。
- **资源管理器双向文件传输与移动端进度角标 (v1.4.6.11)**：
  - **“发送到 RustDesk 客户端”**：支持 Windows 资源管理器多选文件批量发送，并兼容挂载盘/网络盘文件（自动暂存至 `ProgramData` 缓存后推送）。
  - **“从 RustDesk 客户端获取文件”**：同时支持文件夹右键与文件夹内空白处右键（含盘符根目录），修复服务端接收写入逻辑确保文件准确落盘至目标目录。
  - **安卓系统分享接收与手势区快捷取回**：支持从安卓系统分享文件/文本直接发送至当前（或选择的）被控端缓存文件夹（`Documents\RustDesk\ShareCache`，桌面端主界面 ID 旁新增一键打开图标）；手势区框选抬手菜单新增 **「取回」** 按钮可直接拉取远端选中的文件/文件夹。
  - **移动端传输控制与画面隔离**：控制栏统一合并展示接收/发送文件进度（支持多文件角标、30 秒无响应超时叹号提示与点击清除、暂停/继续/终止控制、完成后 5 分钟自动隐藏及点击缩略图打开），并将文件传输错误/发包节流与视频通道隔离，避免传输异常拖垮画面。
- **iOS 与 macOS 编译支持 (v1.4.6.11)**：修复 iOS 端 Rust 编译报错并支持打包上传未签名 `.ipa`，同步输出 Intel 与 Apple Silicon macOS `.dmg` 安装包。

### 借助 VDD 虚拟显示驱动获得极致低延迟副屏体验

> [!IMPORTANT]
> **获得极致超低延迟与 120 FPS 的核心设置**：<br>
> 要达到毫秒级极低延迟（<10ms / ~0ms）与 120 FPS 高刷直通，**必须在 Windows 电脑端（被控端）进入【设置】->【常规】（或【其他】）->【虚拟显示器驱动】下拉菜单，明确选择【VDD】**！<br>
> 选择 VDD 驱动后，RustDesk 才会调用微软现代 IddCx 架构的原生 GPU 硬件显存直通零拷贝抓屏；若未在菜单中选择 VDD，系统将降级使用通用虚拟驱动，无法达到极致低延迟。

为了在将安卓手机/平板作为电脑副屏时获得极致的流畅度与更低的操作延迟，强烈推荐配合 **VDD (Virtual Display Driver / VDD Control)** 使用：

- **为什么推荐 VDD？**：VDD 基于微软现代 IddCx (Indirect Display Driver) 架构，支持原生 GPU 硬件加速渲染与 DXGI 显存直通零拷贝抓屏。它不仅支持自定义任意平板专属原生分辨率（如 16:10 的 `1920x1200` 或 `2560x1600`），更可解锁 120Hz / 144Hz 高刷新率，相比通用虚拟驱动延迟大幅降低，触控跟手感显著提升。
- **推荐版本与工具**：[VDD Control & Virtual-Display-Driver v25.7.23](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23)。

#### 快速安装与配置指南：
1. **下载解压**：访问 [Virtual-Display-Driver Release v25.7.23](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23) 下载压缩包并解压至本地。
2. **安装驱动**：右键以管理员身份运行解压目录中的 `install.bat`，根据提示完成证书导入与虚拟显卡驱动注册。
3. **在 VDD Control 中配置平板高刷分辨率**：
   - 打开 `VDD Control`（或修改 `vdd_settings.xml`）。
   - 添加匹配你平板屏幕的原生分辨率与高刷新率（例如 `1920 x 1200 @ 120Hz` 或 `2560 x 1600 @ 120Hz`）。
   - 保持开启至少 1 个虚拟屏幕。
4. **RustDesk 设置**：
   - 在 RustDesk Windows 端：进入 **设置** -> **常规/其他** -> **虚拟显示器驱动**，选择 **VDD**（选项右侧设有“VDD 配置指南”按钮可随时查阅）。
5. **即插即用**：
   - 插入 USB 数据线（或开启无线副屏），RustDesk 会自动极速识别并复用该 VDD 虚拟屏幕，享受 120FPS 超低延迟副屏投屏！

### 远程麦克风注入与虚拟声卡 (VB-Cable) 安装配置指南

如需将手机或控制端电脑的麦克风实时注入到 Windows 被控端作为系统麦克风使用（可用于远程会议、微信/QQ 语音、游戏语音或语音输入），需在被控端 Windows 安装 **VB-Cable 虚拟声卡驱动**：

1. **下载解压**：前往 [VB-Audio 官网](https://vb-audio.com/Cable/) 下载 `VBCABLE_Driver_PackXX.zip` 并解压。
2. **安装驱动**：右键解压目录中的 `VBCABLE_Setup_x64.exe`，选择 **以管理员身份运行**，点击 **Install Driver** 完成安装（如提示重启请按提示重启电脑）。
3. **配置 RustDesk 被控端**：
   - 打开被控端 RustDesk -> **设置** -> **音频**。
   - 在 **远程麦克风 / 虚拟声卡** 卡片中保持勾选 **自动接听控制端麦克风（免确认直接接收语音输入）**。
   - 将 **语音输入目标设备** 下拉选择为 **`CABLE Input (VB-Audio Virtual Cable)`**。
4. **在被控端软件中选择虚拟麦克风**：
   - 在 Windows 被控端的目标软件（如微信、腾讯会议、钉钉、OBS 等）的麦克风设置中，选择 **`CABLE Output (VB-Audio Virtual Cable)`** 作为输入设备。
5. **控制端一键开启**：
   - 远控连接后直接点击控制栏的 **麦克风** 图标即可直通语音；若当前会话处于静音状态，客户端会自动先取消静音再发起接通。

### 界面截图与功能展示

#### 1. 自动检测 USB 电脑副屏连接
![自动检测 USB 副屏](../res/rustdesk-usb-prompt.jpg)

#### 2. VDD 120 FPS 极速直通与竖排悬浮控制条
![VDD 120FPS 极速直通](../res/rustdesk-desktop-vdd.jpg)

#### 3. 显示设置（120 FPS、Direct Surface <2ms 极速直通、AV1/H.265 硬解）
![显示设置](../res/rustdesk-display-settings.jpg)

#### 4. 文本光标自动弹出软键盘与触控收回配置
![软键盘设置](../res/rustdesk-keyboard-settings.jpg)

#### 5. 手机单程序沉浸视图与应用切换 Dock 栏
![手机单程序沉浸视图](../res/rustdesk-single-app-view.jpg)

RustDesk 期待各位的贡献. 如何参与开发? 详情请看 [CONTRIBUTING-ZH.md](CONTRIBUTING-ZH.md).

[**FAQ**](https://github.com/rustdesk/rustdesk/wiki/FAQ)

[**BINARY DOWNLOAD**](https://github.com/rustdesk/rustdesk/releases)

[**NIGHTLY BUILD**](https://github.com/rustdesk/rustdesk/releases/tag/nightly)

[<img src="https://fdroid.gitlab.io/artwork/badge/get-it-on.png"
    alt="Get it on F-Droid"
    height="80">](https://f-droid.org/en/packages/com.carriez.flutter_hbb)

## 依赖

桌面版本使用 Flutter 或 Sciter（已弃用）作为 GUI，本教程仅适用于 Sciter，因为它更简单且更易于上手。查看我们的[CI](https://github.com/rustdesk/rustdesk/blob/master/.github/workflows/flutter-build.yml)以构建 Flutter 版本。

请自行下载Sciter动态库。

[Windows](https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.win/x64/sciter.dll) |
[Linux](https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.lnx/x64/libsciter-gtk.so) |
[macOS](https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.osx/libsciter.dylib)

## 基本构建步骤

- 请准备好 Rust 开发环境和 C++ 编译环境

- 安装 [vcpkg](https://github.com/microsoft/vcpkg), 正确设置 `VCPKG_ROOT` 环境变量

  - Windows: vcpkg install libvpx:x64-windows-static libyuv:x64-windows-static opus:x64-windows-static aom:x64-windows-static
  - Linux/macOS: vcpkg install libvpx libyuv opus aom

- 运行 `cargo run`

## [构建](https://rustdesk.com/docs/en/dev/build/)

## 在 Linux 上编译

### Ubuntu 18 (Debian 10)

```sh
sudo apt install -y zip g++ gcc git curl wget nasm yasm libgtk-3-dev clang libxcb-randr0-dev libxdo-dev \
        libxfixes-dev libxcb-shape0-dev libxcb-xfixes0-dev libasound2-dev libpulse-dev cmake make \
        libclang-dev ninja-build libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev
```

### openSUSE Tumbleweed 

```sh
sudo zypper install gcc-c++ git curl wget nasm yasm gcc gtk3-devel clang libxcb-devel libXfixes-devel cmake alsa-lib-devel gstreamer-devel gstreamer-plugins-base-devel xdotool-devel
```

### Fedora 28 (CentOS 8)

```sh
sudo yum -y install gcc-c++ git curl wget nasm yasm gcc gtk3-devel clang libxcb-devel libxdo-devel libXfixes-devel pulseaudio-libs-devel cmake alsa-lib-devel
```

### Arch (Manjaro)

```sh
sudo pacman -Syu --needed unzip git cmake gcc curl wget yasm nasm zip make pkg-config clang gtk3 xdotool libxcb libxfixes alsa-lib pipewire
```

### 安装 vcpkg

```sh
git clone https://github.com/microsoft/vcpkg
cd vcpkg
git checkout 2023.04.15
cd ..
vcpkg/bootstrap-vcpkg.sh
export VCPKG_ROOT=$HOME/vcpkg
vcpkg/vcpkg install libvpx libyuv opus aom
```

### 修复 libvpx (仅仅针对 Fedora)

```sh
cd vcpkg/buildtrees/libvpx/src
cd *
./configure
sed -i 's/CFLAGS+=-I/CFLAGS+=-fPIC -I/g' Makefile
sed -i 's/CXXFLAGS+=-I/CXXFLAGS+=-fPIC -I/g' Makefile
make
cp libvpx.a $HOME/vcpkg/installed/x64-linux/lib/
cd
```

### 构建

```sh
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
source $HOME/.cargo/env
git clone https://github.com/rustdesk/rustdesk
cd rustdesk
mkdir -p target/debug
wget https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.lnx/x64/libsciter-gtk.so
mv libsciter-gtk.so target/debug
VCPKG_ROOT=$HOME/vcpkg cargo run
```

## 使用 Docker 编译

克隆版本库并构建 Docker 容器:

```sh
git clone https://github.com/rustdesk/rustdesk # 克隆Github存储库
cd rustdesk # 进入文件夹
docker build -t "rustdesk-builder" . # 构建容器
```

请注意：
* 针对国内网络访问问题，可以做以下几点优化：  
   1. Dockerfile 中修改系统的源到国内镜像
      ```
      在Dockerfile的RUN apt update之前插入两行：
   
      RUN sed -i "s|deb.debian.org|mirrors.aliyun.com|g" /etc/apt/sources.list && \
          sed -i "s|security.debian.org|mirrors.aliyun.com|g" /etc/apt/sources.list
      ```

   2. 修改容器系统中的 cargo 源，在`RUN ./rustup.sh -y`后插入下面代码：

      ```
      RUN echo '[source.crates-io]' > ~/.cargo/config \
       && echo 'registry = "https://github.com/rust-lang/crates.io-index"'  >> ~/.cargo/config \
       && echo '# 替换成你偏好的镜像源'  >> ~/.cargo/config \
       && echo "replace-with = 'sjtu'"  >> ~/.cargo/config \
       && echo '# 上海交通大学'   >> ~/.cargo/config \
       && echo '[source.sjtu]'   >> ~/.cargo/config \
       && echo 'registry = "https://mirrors.sjtug.sjtu.edu.cn/git/crates.io-index"'  >> ~/.cargo/config \
       && echo '' >> ~/.cargo/config
      ```

   3. Dockerfile 中加入代理的 env

      ```
      在User root后插入两行

      ENV http_proxy=http://host:port
      ENV https_proxy=http://host:port
      ```

   4. docker build 命令后面加上 proxy 参数

      ```
      docker build -t "rustdesk-builder" . --build-arg http_proxy=http://host:port --build-arg https_proxy=http://host:port
      ```

### 构建 RustDesk 程序

然后, 每次需要构建应用程序时, 运行以下命令:

```sh
docker run --rm -it -v $PWD:/home/user/rustdesk -v rustdesk-git-cache:/home/user/.cargo/git -v rustdesk-registry-cache:/home/user/.cargo/registry -e PUID="$(id -u)" -e PGID="$(id -g)" rustdesk-builder
```

请注意:  
* 因为需要缓存依赖项，首次构建一般很慢（国内网络会经常出现拉取失败，可以多试几次）。  
* 如果您需要添加不同的构建参数，可以在指令末尾的`<OPTIONAL-ARGS>` 位置进行修改。例如构建一个"Release"版本，在指令后面加上` --release`即可。
* 如果出现以下的提示，则是无权限问题，可以尝试把`-e PUID="$(id -u)" -e PGID="$(id -g)"`参数去掉。
   ```
   usermod: user user is currently used by process 1
   groupmod: Permission denied.
   groupmod: cannot lock /etc/group; try again later.
   ```
   > **原因：** 容器的 entrypoint 脚本会检测 UID 和 GID，在度判和给定的环境变量的不一致时，会强行修改 user 的 UID 和 GID 并重新运行。但在重启后读不到环境中的 UID 和 GID，然后再次进入判错重启环节


### 运行 RustDesk 程序

生成的可执行程序在 target 目录下，可直接通过指令运行调试 (Debug) 版本的 RustDesk:
```sh
target/debug/rustdesk
```

或者您想运行发行 (Release) 版本:

```sh
target/release/rustdesk
```

请注意：
* 请保证您运行的目录是在 RustDesk 库的根目录内，否则软件会读不到文件。
* `install`、`run`等 Cargo 的子指令在容器内不可用，宿主机才行。

## 文件结构

- **[libs/hbb_common](https://github.com/rustdesk/rustdesk/tree/master/libs/hbb_common)**: 视频编解码, 配置, tcp/udp 封装, protobuf, 文件传输相关文件系统操作函数, 以及一些其他实用函数
- **[libs/scrap](https://github.com/rustdesk/rustdesk/tree/master/libs/scrap)**: 屏幕截取
- **[libs/enigo](https://github.com/rustdesk/rustdesk/tree/master/libs/enigo)**: 平台相关的鼠标键盘输入
- **[libs/clipboard](https://github.com/rustdesk/rustdesk/tree/master/libs/clipboard)**: Windows、Linux、macOS 的文件复制和粘贴实现
- **[src/ui](https://github.com/rustdesk/rustdesk/tree/master/src/ui)**: 过时的 Sciter UI（已弃用）
- **[src/server](https://github.com/rustdesk/rustdesk/tree/master/src/server)**: 被控端服务音频、剪切板、输入、视频服务、网络连接的实现
- **[src/client.rs](https://github.com/rustdesk/rustdesk/tree/master/src/client.rs)**: 控制端
- **[src/rendezvous_mediator.rs](https://github.com/rustdesk/rustdesk/tree/master/src/rendezvous_mediator.rs)**: 与[rustdesk-server](https://github.com/rustdesk/rustdesk-server)保持UDP通讯, 等待远程连接（通过打洞直连或者中继）
- **[src/platform](https://github.com/rustdesk/rustdesk/tree/master/src/platform)**: 平台服务相关代码
- **[flutter](https://github.com/rustdesk/rustdesk/tree/master/flutter)**: 适用于桌面和移动设备的 Flutter 代码
- **[flutter/web/js](https://github.com/rustdesk/rustdesk/tree/master/flutter/web/js)**: Flutter Web版本中的Javascript代码

## 截图

![image](https://user-images.githubusercontent.com/71636191/113112362-ae4deb80-923b-11eb-957d-ff88daad4f06.png)

![image](https://user-images.githubusercontent.com/71636191/113112619-f705a480-923b-11eb-911d-97e984ef52b6.png)

![image](https://user-images.githubusercontent.com/71636191/113112857-3fbd5d80-923c-11eb-9836-768325faf906.png)

![image](https://user-images.githubusercontent.com/71636191/135385039-38fdbd72-379a-422d-b97f-33df71fb1cec.png)
