<p align="center">
  <img src="res/logo-header.svg" alt="RustDesk - Your remote desktop"><br>
  <a href="#raw-steps-to-build">Build</a> •
  <a href="#how-to-build-with-docker">Docker</a> •
  <a href="#file-structure">Structure</a> •
  <a href="#snapshot">Snapshot</a><br>
  [<a href="docs/README-UA.md">Українська</a>] | [<a href="docs/README-CS.md">česky</a>] | [<a href="docs/README-ZH.md">中文</a>] | [<a href="docs/README-HU.md">Magyar</a>] | [<a href="docs/README-ES.md">Español</a>] | [<a href="docs/README-FA.md">فارسی</a>] | [<a href="docs/README-FR.md">Français</a>] | [<a href="docs/README-DE.md">Deutsch</a>] | [<a href="docs/README-PL.md">Polski</a>] | [<a href="docs/README-ID.md">Indonesian</a>] | [<a href="docs/README-FI.md">Suomi</a>] | [<a href="docs/README-ML.md">മലയാളം</a>] | [<a href="docs/README-JP.md">日本語</a>] | [<a href="docs/README-NL.md">Nederlands</a>] | [<a href="docs/README-IT.md">Italiano</a>] | [<a href="docs/README-RU.md">Русский</a>] | [<a href="docs/README-PTBR.md">Português (Brasil)</a>] | [<a href="docs/README-EO.md">Esperanto</a>] | [<a href="docs/README-KR.md">한국어</a>] | [<a href="docs/README-AR.md">العربي</a>] | [<a href="docs/README-VN.md">Tiếng Việt</a>] | [<a href="docs/README-DA.md">Dansk</a>] | [<a href="docs/README-GR.md">Ελληνικά</a>] | [<a href="docs/README-TR.md">Türkçe</a>] | [<a href="docs/README-NO.md">Norsk</a>] | [<a href="docs/README-RO.md">Română</a>]<br>
  <b>We need your help to translate this README, <a href="https://github.com/rustdesk/rustdesk/tree/master/src/lang">RustDesk UI</a> and <a href="https://github.com/rustdesk/doc.rustdesk.com">RustDesk Doc</a> to your native language</b>
</p>

> [!Caution]
> **Misuse Disclaimer:** <br>
> The developers of RustDesk do not condone or support any unethical or illegal use of this software. Misuse, such as unauthorized access, control or invasion of privacy, is strictly against our guidelines. The authors are not responsible for any misuse of the application.

> [!IMPORTANT]
> **免责声明 / Disclaimer:** <br>
> 本软件基于rustdesk官方源码用AI工具修改后编译而成，为个人自用，使用本软件造成的一切后果由使用者承担，如不接受请删除本软件。建议从官方拉取源码，根据功能说明自行修改编译。修改版支持txt:dns连接，使用方法：https://ken.nasnas.site/archives/lucky-stun-txt-rustdesk <br>
> *(This software is modified and compiled using AI tools based on the official RustDesk source code for personal use. All consequences arising from the use of this software are assumed by the user. If you do not accept this, please delete this software. It is recommended to pull the source code from the official repository and modify/compile it yourself based on the feature descriptions.)*

Chat with us: [Discord](https://discord.gg/nDceKgxnkV) | [Twitter](https://twitter.com/rustdesk) | [Reddit](https://www.reddit.com/r/rustdesk) | [YouTube](https://www.youtube.com/@rustdesk)

[![RustDesk Server Pro](https://img.shields.io/badge/RustDesk%20Server%20Pro-Advanced%20Features-blue)](https://rustdesk.com/pricing.html)

Yet another remote desktop solution, written in Rust. Works out of the box with no configuration required. You have full control of your data, with no concerns about security. You can use our rendezvous/relay server, [set up your own](https://rustdesk.com/server), or [write your own rendezvous/relay server](https://github.com/rustdesk/rustdesk-server-demo).

### Key Mod Features
This modified edition integrates several core productivity enhancements based on the official RustDesk codebase:
- **Dynamic DNS Direct Connect (txt:dns)**: Resolves dynamic `IP:Port` directly from DNS TXT records. Paired with Lucky STUN penetration, it enables full-speed P2P direct connection without requiring any dedicated cloud rendezvous or relay server (Tutorial: [Lucky STUN + DNS TXT Guide](https://ken.nasnas.site/archives/lucky-stun-txt-rustdesk)).
- **Android Secondary Display (USB Cast Mode & VDD)**: Leverages high-speed physical USB connection or local network to extend an Android phone/tablet as an independent virtual secondary monitor for Windows with <0.5ms latency and full physical bandwidth, featuring automatic wake-up, resolution/position persistence, in-app ADB service management, and 120 FPS high refresh-rate streaming.
- **Smart Soft Keyboard & Cursor Text Auto-Popup**: Automatically pops up the mobile soft keyboard when the remote cursor turns into a text editing cursor. Features customizable popup delay (0~1000ms), safe margin distance, dismiss options (gesture/touch vs tap-only), zero canvas shift for floating keyboards (e.g. Doubao/Gboard small floating IME), and automatic canvas restoration to the exact pre-keyboard position on dismiss.
- **Redesigned Floating Mobile Control Bar**: Collapsible floating toolbar with long-press horizontal/vertical orientation toggle, independent ⌘ shortcut key tools toggle, and high-contrast touch vs mouse modes with direct tap configuration.
- **Single App Immersive Mode & App Dock (VDD Powered)**:
  - **Dedicated Virtual Display Hosting**: Automatically binds to or creates a VDD virtual screen matched to the phone/tablet's native aspect ratio (e.g. 2800x1264), with contain-fit letterboxing when needed. Selected applications are automatically routed and resized to fit the virtual canvas, delivering a distraction-free, native-app experience.
  - **Reactive App Launcher Grid**: When the active single-app window is closed or minimized, automatically displays a large-icon application grid directly on the canvas for instant one-tap switching or restoration.
  - **Compact Mobile Task Dock**: A sleek bottom dock lists active desktop applications (with smart Alt-Tab filtering, minimized window support via `GetWindowPlacement`, and RustDesk self-filtering) for instant one-tap switching and Windows Start menu invocation.
  - **Per-Application Scale Memory**: Independent scale factor (1.0x - 3.0x, 2.0x recommended) remembered per app with transition de-bouncing and aspect re-computation.
  - **Zero-Latency Touch & Dedicated Two-Finger Pinch Zoom**: Eliminated the 300ms double-tap recognition delay for instant touch response, paired with dedicated two-finger local canvas pinch-to-zoom & pan (with live pointer tracking to prevent stuck-pointer zoom and zero scroll-vs-zoom conflict).
  - **Windows Start Menu Integration**: Dedicated Start logo on the Dock instantly summons the Windows Start Menu and zooms into the bottom-left `800x1200` region, properly anchored above the soft keyboard.
- **Left Anchor Gesture Zone (Scroll, Swipe-Down Box Select, Quick Actions & Live Drag Adjustment)**: Specially designed for mobile/tablet mouse mode. Holding the anchor zone on the lower-left edge (default bottom 80-180px, width 100px) displays a translucent status overlay. While holding:
  - **Hold + Drag**: Sliding another finger anywhere triggers continuous 4-way remote mouse wheel scrolling (horizontal & vertical); tapping another finger sends a direct left click at that position.
  - **Hold + Swipe Down + Drag**: Swiping down inside the gesture zone switches to left-button box/text selection mode; dragging with another finger selects content and pops up a floating Copy / Cut / Delete quick menu upon release.
  - **Anchor Swipe Shortcuts**: Swipe Up for Paste (or Copy after selection), Swipe Down for Cut (after selection), Swipe Left for Backspace, and Swipe Right for Escape.
  - Features an interactive on-screen drag adjustment overlay (live vertical repositioning along screen edge, corner resize handle, front-placed save button, and pinned quick-done button), plus one-click reset to default (80-180px, W:100px) and toggleable in gesture settings or via long-press on the Mouse Mode toolbar icon.
- **Windows Explorer "Send to RustDesk Client"**:
  - Registers **"发送到 RustDesk 客户端"** in Windows Explorer file and folder context menus.
  - Pops up a native Windows client picker menu at the cursor (`Device Name (ID) [Platform]`) so files are pushed only to the selected connected client without disturbing other clients.
  - Mobile clients automatically download and save pushed files/folders directly to `/storage/emulated/0/Download/RustDesk` with start and completion toast notifications.
- **VDD Phone & Tablet Resolutions with Native Aspect-Ratio Auto-Matching & Multi-Ratio Scaling (1:1 / 1.5:1 / 2:1)**:
  - Pre-populated common mobile resolutions into `vdd_settings.xml`: `1264x2800` (1.5K flagships), `1080x2400` (20:9 FHD+), `1080x2340` (19.5:9), `1080x1920` (16:9), along with tablet 16:10 resolutions (`1920x1200`, `2000x1280`, `2560x1600`), in both portrait and landscape up to 120Hz.
  - Automatic aspect-ratio matching: Automatically calculates exact hardware-aligned (even dimensions) resolutions directly from the connecting client's physical display.
  - Three convenient scaling presets available in Display Settings and Resolution menus:
    - **1:1 Native**: Pixel-perfect dot-to-dot display (${W}x${H}) for absolute sharpness.
    - **1.5:1 Comfortable**: Balanced scaling (e.g. 842x1866 / 720x1600) for ideal desktop readability on high-DPI screens.
    - **2:1 Large UI**: Scaled up UI (e.g. 632x1400) for comfortable touch targets on smaller mobile displays, and **2800x2160** large canvas for single app mode.
  - Supports automatic orientation following (switching seamlessly between landscape and portrait while preserving the selected scale ratio) and dynamic runtime driver hot-reload via named pipe (`RELOAD_DRIVER`).
- **DXGI Screen Duplication Robustness & UAC Elevation**: Completely resolves frame freeze caused by spurious `DXGI_ERROR_INVALID_CALL` / `Kind(InvalidData)`, with frame state tracking and auto-recreation of output duplication. Resolves VDD driver install permission error via automatic UAC elevation.
- **Built-in Web Remote Desktop & `.avi` Disguised Tunnel (v1.4.6.11)**: Built-in Web remote desktop server on port `21120` (`/t/<sid>/live.avi` streaming + optional `avi:` HTTP disguised tunnel for native clients), featuring independent Web password + Email Key Auth + 2FA, anti-bot gate, trusted devices, IP geolocation access history, active client kick, CM approval prompt, view-only mode, audio streaming, and mobile trackpad/pinch-zoom gestures.
- **Remote Microphone Injection & Settings Unlock Password (v1.4.6.11)**: Supports injecting client microphone audio to the remote Windows host via Virtual Audio Cable with unified desktop/mobile Mic toolbar toggles and auto-accept voice call; locks host settings during remote sessions unless unlocked with a preset settings password.
- **Bidirectional Explorer File Transfer & Mobile Transfer Progress Badge (v1.4.6.11)**:
  - **"发送到 RustDesk 客户端"**: Supports multi-file batch selection in Windows Explorer and mapped/network drives by staging files into a `ProgramData` cache before transfer.
  - **"从 RustDesk 客户端获取文件"**: Works on both folder right-click and inside-folder background right-click (including drive roots), writing fetched files directly into the target directory.
  - **Android Share Receiver & Anchor Fetch**: Supports sharing files/text from Android system share sheet directly into the active (or selected) remote host's `Documents\RustDesk\ShareCache` folder (with a quick-open cache folder icon next to the host ID); the anchor selection menu also includes a **Fetch (取回)** button to pull selected remote files/folders.
  - **Mobile Transfer Controls & Isolation**: Unifies incoming & outgoing transfer progress (with multi-file count badge, 30s stall timeout `!` badge & one-tap clear, pause/resume/terminate controls, 5-minute auto-hide after completion, and clickable thumbnails on Android) without interrupting or freezing the remote video stream.
- **iOS & macOS Build Support (v1.4.6.11)**: Fixed iOS Rust compilation issues and enabled unsigned `.ipa` artifact packaging alongside Intel & Apple Silicon macOS `.dmg` builds.

### Ultra-Low Latency Secondary Display with VDD (Virtual Display Driver)

> [!IMPORTANT]
> **Key Requirement for Ultra-Low Latency & 120 FPS:** <br>
> To achieve millisecond ultra-low latency (<10ms / ~0ms) and 120 FPS high refresh-rate streaming, **you MUST go to [Settings] -> [General / Other] -> [Virtual display driver] in the Windows host menu and select [VDD]**! <br>
> Selecting VDD activates direct GPU hardware acceleration and zero-copy DXGI desktop replication under Microsoft's IddCx architecture. If VDD is not selected in the menu, it falls back to standard drivers and cannot achieve ultra-low latency.

For the lowest possible latency and smooth 120Hz/144Hz refresh rate when using your Android tablet/phone as a secondary monitor, we highly recommend using **VDD (Virtual Display Driver / VDD Control)**:

- **Why VDD?**: VDD is built on Microsoft's modern Indirect Display Driver (IddCx) architecture. It enables native GPU hardware rendering, direct DXGI Desktop Duplication frame grabbing, custom tablet resolutions (such as 16:10 `1920x1200` or `2560x1600`), and unlocks up to 120Hz/144Hz refresh rates, slashing input-to-display latency to under 2ms.
- **Recommended Release**: [VDD Control & Virtual-Display-Driver v25.7.23](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23).

#### Quick Setup Guide:
1. **Download & Extract**: Grab the latest release archive from [Virtual-Display-Driver Releases (v25.7.23)](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23) and unpack it.
2. **Install Driver**: Right-click `install.bat` and select **Run as Administrator** to import certificates and register the virtual display driver.
3. **Configure Resolution & Refresh Rate in VDD Control**:
   - Launch `VDD Control` (or edit `vdd_settings.xml`).
   - Add your tablet's native resolution and desired high refresh rate (e.g., `1920 x 1200 @ 120Hz` or `2560 x 1600 @ 120Hz`).
   - Enable at least one virtual display.
4. **Select VDD in RustDesk**:
   - In RustDesk Windows client, go to **Settings** -> **General/Other** -> **Virtual display driver** and select **VDD** (click the **VDD Guide** button on the right for quick reference).
5. **Connect & Enjoy**:
   - Plug in your Android device via USB (or initiate a secondary display session). RustDesk will automatically detect, configure, and reuse the active VDD display at full 120FPS with hardware direct streaming!

### Remote Microphone Injection with Virtual Audio Cable (VB-Cable)

To forward your phone/client microphone to the remote Windows host as a real system microphone (for voice calls, meetings, games, or voice-to-text on the remote PC), install **VB-Cable (Virtual Audio Cable)** on the Windows host:

1. **Download & Extract**: Download [VB-Cable Virtual Audio Device](https://vb-audio.com/Cable/) (`VBCABLE_Driver_PackXX.zip`) and extract it.
2. **Install Driver**: Right-click `VBCABLE_Setup_x64.exe` and select **Run as Administrator**, click **Install Driver**, and reboot Windows if prompted.
3. **Configure RustDesk Host**:
   - Open RustDesk on the Windows host -> **Settings** -> **Audio**.
   - Under **Remote Microphone / Virtual Audio Card**, keep **Auto-accept remote microphone** enabled.
   - Set **Voice call output device** to **`CABLE Input (VB-Audio Virtual Cable)`**.
4. **Select Virtual Microphone in Remote Apps**:
   - In Windows apps on the host (WeChat, DingTalk, Zoom, OBS, etc.), choose **`CABLE Output (VB-Audio Virtual Cable)`** as the microphone input device.
5. **One-Tap Mic on Client**:
   - During a remote session, tap the **Mic** icon on the mobile or desktop toolbar. If the session was muted, RustDesk automatically unmutes and connects the microphone stream.

### Screenshots & Features Showcase

#### 1. USB Secondary Display Auto Detection
![USB Secondary Display Detection](res/rustdesk-usb-prompt.jpg)

#### 2. VDD 120 FPS Ultra-Low Latency Streaming & Vertical Control Bar
![VDD 120FPS Streaming](res/rustdesk-desktop-vdd.jpg)

#### 3. Display Settings (120 FPS, Direct Surface <2ms, AV1 / H.265 Hardware Decoding)
![Display Settings](res/rustdesk-display-settings.jpg)

#### 4. Smart Soft Keyboard & Cursor Text Auto-Popup Options
![Smart Keyboard Options](res/rustdesk-keyboard-settings.jpg)

#### 5. Mobile Single Application View & App Dock
![Mobile Single Application View](res/rustdesk-single-app-view.jpg)

RustDesk welcomes contribution from everyone. See [CONTRIBUTING.md](docs/CONTRIBUTING.md) for help getting started.

[**FAQ**](https://github.com/rustdesk/rustdesk/wiki/FAQ)

[**BINARY DOWNLOAD**](https://github.com/rustdesk/rustdesk/releases)

[**NIGHTLY BUILD**](https://github.com/rustdesk/rustdesk/releases/tag/nightly)

[<img src="https://f-droid.org/badge/get-it-on.png"
    alt="Get it on F-Droid"
    height="80">](https://f-droid.org/en/packages/com.carriez.flutter_hbb)
[<img src="https://flathub.org/api/badge?svg&locale=en"
    alt="Get it on Flathub"
    height="80">](https://flathub.org/apps/com.rustdesk.RustDesk)

## Dependencies

Desktop versions use Flutter or Sciter (deprecated) for GUI, this tutorial is for Sciter only, since it is easier and more friendly to start. Check out our [CI](https://github.com/rustdesk/rustdesk/blob/master/.github/workflows/flutter-build.yml) for building Flutter version.

Please download Sciter dynamic library yourself.

[Windows](https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.win/x64/sciter.dll) |
[Linux](https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.lnx/x64/libsciter-gtk.so) |
[macOS](https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.osx/libsciter.dylib)

## Raw Steps to build

- Prepare your Rust development env and C++ build env

- Install [vcpkg](https://github.com/microsoft/vcpkg), and set `VCPKG_ROOT` env variable correctly

  - Windows: vcpkg install libvpx:x64-windows-static libyuv:x64-windows-static opus:x64-windows-static aom:x64-windows-static
  - Linux/macOS: vcpkg install libvpx libyuv opus aom

- run `cargo run`

## [Build](https://rustdesk.com/docs/en/dev/build/)

## How to Build on Linux

### Ubuntu 18 (Debian 10)

```sh
sudo apt install -y zip g++ gcc git curl wget nasm yasm libgtk-3-dev clang libxcb-randr0-dev libxdo-dev \
        libxfixes-dev libxcb-shape0-dev libxcb-xfixes0-dev libasound2-dev libpulse-dev cmake make \
        libclang-dev ninja-build libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libpam0g-dev
```

### openSUSE Tumbleweed

```sh
sudo zypper install gcc-c++ git curl wget nasm yasm gcc gtk3-devel clang libxcb-devel libXfixes-devel cmake alsa-lib-devel gstreamer-devel gstreamer-plugins-base-devel xdotool-devel pam-devel
```

### Fedora 28 (CentOS 8)

```sh
sudo yum -y install gcc-c++ git curl wget nasm yasm gcc gtk3-devel clang libxcb-devel libxdo-devel libXfixes-devel pulseaudio-libs-devel cmake alsa-lib-devel gstreamer1-devel gstreamer1-plugins-base-devel pam-devel
```

### Arch (Manjaro)

```sh
sudo pacman -Syu --needed unzip git cmake gcc curl wget yasm nasm zip make pkg-config clang gtk3 xdotool libxcb libxfixes alsa-lib pipewire
```

### Install vcpkg

```sh
git clone https://github.com/microsoft/vcpkg
cd vcpkg
git checkout 2023.04.15
cd ..
vcpkg/bootstrap-vcpkg.sh
export VCPKG_ROOT=$HOME/vcpkg
vcpkg/vcpkg install libvpx libyuv opus aom
```

### Fix libvpx (For Fedora)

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

### Build

```sh
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
source $HOME/.cargo/env
git clone --recurse-submodules https://github.com/rustdesk/rustdesk
cd rustdesk
mkdir -p target/debug
wget https://raw.githubusercontent.com/c-smile/sciter-sdk/master/bin.lnx/x64/libsciter-gtk.so
mv libsciter-gtk.so target/debug
VCPKG_ROOT=$HOME/vcpkg cargo run
```

## How to build with Docker

Begin by cloning the repository and building the Docker container:

```sh
git clone https://github.com/rustdesk/rustdesk
cd rustdesk
git submodule update --init --recursive
docker build -t "rustdesk-builder" .
```

Then, each time you need to build the application, run the following command:

```sh
docker run --rm -it -v $PWD:/home/user/rustdesk -v rustdesk-git-cache:/home/user/.cargo/git -v rustdesk-registry-cache:/home/user/.cargo/registry -e PUID="$(id -u)" -e PGID="$(id -g)" rustdesk-builder
```

Note that the first build may take longer before dependencies are cached, subsequent builds will be faster. Additionally, if you need to specify different arguments to the build command, you may do so at the end of the command in the `<OPTIONAL-ARGS>` position. For instance, if you wanted to build an optimized release version, you would run the command above followed by `--release`. The resulting executable will be available in the target folder on your system, and can be run with:

```sh
target/debug/rustdesk
```

Or, if you're running a release executable:

```sh
target/release/rustdesk
```

Please ensure that you run these commands from the root of the RustDesk repository, or the application may not find the required resources. Also note that other cargo subcommands such as `install` or `run` are not currently supported via this method as they would install or run the program inside the container instead of the host.

## File Structure

- **[libs/hbb_common](https://github.com/rustdesk/rustdesk/tree/master/libs/hbb_common)**: video codec, config, tcp/udp wrapper, protobuf, fs functions for file transfer, and some other utility functions
- **[libs/scrap](https://github.com/rustdesk/rustdesk/tree/master/libs/scrap)**: screen capture
- **[libs/enigo](https://github.com/rustdesk/rustdesk/tree/master/libs/enigo)**: platform specific keyboard/mouse control
- **[libs/clipboard](https://github.com/rustdesk/rustdesk/tree/master/libs/clipboard)**: file copy and paste implementation for Windows, Linux, macOS.
- **[src/ui](https://github.com/rustdesk/rustdesk/tree/master/src/ui)**: obsolete Sciter UI (deprecated)
- **[src/server](https://github.com/rustdesk/rustdesk/tree/master/src/server)**: audio/clipboard/input/video services, and network connections
- **[src/client.rs](https://github.com/rustdesk/rustdesk/tree/master/src/client.rs)**: start a peer connection
- **[src/rendezvous_mediator.rs](https://github.com/rustdesk/rustdesk/tree/master/src/rendezvous_mediator.rs)**: Communicate with [rustdesk-server](https://github.com/rustdesk/rustdesk-server), wait for remote direct (TCP hole punching) or relayed connection
- **[src/platform](https://github.com/rustdesk/rustdesk/tree/master/src/platform)**: platform specific code
- **[flutter](https://github.com/rustdesk/rustdesk/tree/master/flutter)**: Flutter code for desktop and mobile
- **[flutter/web/js](https://github.com/rustdesk/rustdesk/tree/master/flutter/web/v1/js)**: JavaScript for Flutter web client

## Screenshots

![Connection Manager](https://github.com/rustdesk/rustdesk/assets/28412477/db82d4e7-c4bc-4823-8e6f-6af7eadf7651)

![Connected to a Windows PC](https://github.com/rustdesk/rustdesk/assets/28412477/9baa91e9-3362-4d06-aa1a-7518edcbd7ea)

![File Transfer](https://github.com/rustdesk/rustdesk/assets/28412477/39511ad3-aa9a-4f8c-8947-1cce286a46ad)

![TCP Tunneling](https://github.com/rustdesk/rustdesk/assets/28412477/78e8708f-e87e-4570-8373-1360033ea6c5)

