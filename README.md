<h1 align="center">
  <img src="docs/images/mic-phone.png" width="48" height="48" align="absmiddle" alt="">
  Mic Phone
</h1>

<p align="center"><strong>按住 iPhone 说话，在 Mac 上输入文字。</strong></p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#skydive">Skydive 遥控</a> ·
  <a href="docs/user-guide/README.md">图文手册</a> ·
  <a href="#常见问题">常见问题</a> ·
  <a href="#隐私与权限">隐私与权限</a> ·
  <a href="LICENSE">MITNC 1.1</a>
</p>

<p align="center">
  <img src="docs/images/overview.webp" width="100%" alt="语音输入示例。iPhone 选中豆包的右 Control 预设，Mac 显示按键已松开、已收到声音，测试框中出现了识别结果。">
  <br>
  <sub>v0.6.0 开发版界面示例 · iOS 17+ · macOS 14+</sub>
</p>

Mic Phone 把 iPhone 变成 Mac 的无线麦克风和快捷键遥控器。**在手机上按多久，Mac 就按住快捷键多久。** 松手时，手机停止收音并立即通知 Mac 松键。语音识别由 Mac 上的输入法完成。

两端在局域网内通过 TLS 1.3 加密传输按键和音频，无需蓝牙或连续互通相机。

## 三种使用方式

手机默认进入「语音输入」，点左上角的模式名称即可切换。

| 手机模式 | 使用场景 | 首次设置 |
| --- | --- | --- |
| [语音输入](docs/user-guide/README.md#dictation) | 口述转文字 | 按键和收音 |
| [无线麦克风](docs/user-guide/README.md#wireless) | 开会、录音、[对 Skydive 说话](#skydive) | 收音，使用遥控时还需授权按键 |
| [键盘遥控](docs/user-guide/README.md#remote) | 触发快捷键 | 仅按键 |

- **按键**需要在 Mac [授权模拟按键](docs/user-guide/README.md#mac-permission)并设置键位。
- **收音**需要在 Mac [安装虚拟麦克风驱动](docs/user-guide/README.md#driver)，并允许 iPhone 使用麦克风。

## 快速开始

本仓库提供 **v0.6.0 开发版源码**。下载并解压源码，或克隆仓库。准备好 Xcode、带私钥的 [Apple Development 证书](docs/user-guide/README.md#mac-signing)和一条连接 iPhone 的数据线。

### 1. 安装两端应用

**Mac** · 退出旧版 Mic Phone，在仓库根目录运行以下命令。首次构建成功后，脚本会记住本机的签名证书。

```sh
./scripts/build-app.sh
open "build/Mic Phone.app"
```

**iPhone** · 用 Xcode 打开 [iOS/MicPhone.xcodeproj](iOS/MicPhone.xcodeproj)，在 `MicPhoneIOS → Signing & Capabilities → Team` 选择自己的开发团队。连接并解锁 iPhone，选它作为运行设备，按 <kbd>⌘</kbd> + <kbd>R</kbd> 安装。遇到签名或开发者模式提示，参见 [iPhone 真机安装](docs/user-guide/README.md#iphone)。

### 2. 扫码配对

让两台设备接入同一局域网，并允许 Mic Phone 访问「本地网络」。

1. 在 Mac 打开 **设备概览 → 开始配对**，点「继续并显示配对码」。已启用本地网络时可直接点「显示配对码」。
2. 在 iPhone 点 **扫码或导入二维码**，用相机扫码或从照片导入。配对码 90 秒内有效，只能使用一次。
3. 在 Mac 点 **设备概览 → 权限引导**，按当前模式完成[权限设置](docs/user-guide/README.md#permissions)。打开系统设置后，跟着[浮窗演示](docs/user-guide/images/mac-permission-guide.gif)找到开关。需要安装驱动时，点「安装驱动…」并按系统提示操作。

如果家里和公司各有一台 Mac，在 iPhone **设置 → 扫码添加 Mac** 里配对第二台。换 Wi-Fi 后打开 App，首页会提示当前网络里发现的已配对电脑，点 **连接** 即可[切换电脑](docs/user-guide/README.md#reconnect)。

### 3. 配置长按快捷键

先用实体键盘确认哪个键能唤起语音输入，再打开 Mac 的 **快捷键 → 主按钮预设 → 添加预设**，选择模板或录制自己的组合键。

| 输入法 | 长按键示例 |
| --- | --- |
| 微信输入法 | <kbd>Fn</kbd> |
| 豆包输入法 | <kbd>右 Control</kbd> 或 <kbd>右 Command</kbd> |

核对左右键后点「保存」。Mac 最多保存 **12 组预设**。只有一组时，iPhone 直接显示键名。有多组时，在 Mac 切换输入法后，到 iPhone [点选对应预设](docs/user-guide/README.md#keys)，看到勾选标记再按主按钮。

### 4. 试说第一句

1. 在 iPhone 点 **启用语音输入**，允许访问麦克风，等到「语音就绪」。如果显示「手机已就绪」，请在 Mac 的「系统设置 → 声音 → 输入」或输入法的麦克风设置里选择 **Mic Phone**。
2. 在 Mac 的「设备概览」点 **试说一句**，光标会进入测试输入框。
3. 在 iPhone 选择「按住说话」，按住主按钮说「明天下午三点开会，记得带上设计稿」，然后松手。
4. 查看测试框里的文字。点 **查看本次结果**，可以分别检查按键、收音和输入法使用的麦克风。

日常使用时，让手机 App 保持在前台，把光标放到要输入文字的位置。

- **说话**时按住主按钮，手指滑出圆圈仍会收音，抬手才结束。长时间口述可以选「点击开关」，点一下开始，再点一下结束。
- **改字**时轻点底部的「删除」删一个字，长按连续删除。松手或滑出删除按钮就停。

> **开会时请选「无线麦克风」。** 语音输入在两句话之间保持静音。会议软件如果也在使用 Mic Phone，松手后对方就听不到你的声音了。

<a id="skydive"></a>

## 用 iPhone 和 Mac 上的 Skydive 对话

在 Mac 上打开一张支出表，对着手机问「这张表里哪三项开销最大？」手机负责收音，Mac 上的 Skydive 处理请求。[查看交互演示](https://kaelinda.github.io/mic-phone-pages/#skydive)

1. 更新两端 Mic Phone，完成配对和收音设置。在 Mac 的 ChatGPT 里[设置 Skydive](https://help.openai.com/zh-hans-cn/articles/20001745-using-skydive-on-mac-and-windows)，允许麦克风访问，用键盘确认 <kbd>Control</kbd> + <kbd>空格</kbd> 能唤起它。
2. 在 Mac 的 Mic Phone 授权模拟按键，打开「快捷键 → Skydive 遥控」。这个开关默认关闭。
3. 在 iPhone 选「无线麦克风 → 开始收音」。等 Mac 收到声音且系统输入显示 **Mic Phone**，点「唤起」。若 Skydive 处于打字模式，再点「切换语音」。

**「停止任务」和「停止收音」分开操作。** 停止任务会向 Skydive 连发两次 Esc。若输入框里有闪烁的光标，请直接在 Mac 点「停止」，避免清空草稿。用完再点「停止收音」。[按键说明与排查](docs/user-guide/README.md#skydive)

## 常见问题

<details>
<summary><strong>按住按钮，为什么没有弹出语音输入窗口？</strong></summary>

先确认手机处于「语音输入」，再检查 Mac 输入框里是否有光标。用实体键盘长按同一个键，确认能唤起输入法。然后在 Mac 打开「设备概览 → 设备自检」，核对[模拟按键权限](docs/user-guide/README.md#mac-permission)和主按钮预设。

如果「诊断日志」显示「仅按键」，这次操作只发送了快捷键。回到手机启用语音输入，再按住说话。

</details>

<details>
<summary><strong>Mac 已收到声音，为什么没有文字？</strong></summary>

「已收到声音」表示音频已传到 Mac。打开[设备自检](docs/user-guide/README.md#self-check)，查看输入法实际使用的麦克风。如果输入法固定使用内置麦克风，请改选 **Mic Phone**，或在系统输入已切到 Mic Phone 时选择「自动检测」。

[按顺序排查没有出字的问题](docs/user-guide/README.md#diagnose)

</details>

<details>
<summary><strong>怎么切换预设，或自定义取消、删除和发送？</strong></summary>

语音输入和键盘遥控共用主按钮预设。松开按键后，在计时上方点选预设。四组及以上时，前两组直接显示，其余在「更多」里。同一台 Mac 重连时沿用上次选择。

底部的取消、删除、发送分别对应 <kbd>Esc</kbd>、<kbd>Delete</kbd>、<kbd>Enter</kbd>。这些按键会直接作用于 Mac 前台应用。两端都可以管理[辅助按钮](docs/user-guide/README.md#remote)，键位在 Mac 上录制。

如果看不到「长按连删」，确认手机处于「语音输入」模式，且「删除」按钮的触发方式是「单击」，键位是单独的 <kbd>Delete</kbd>。

</details>

<details>
<summary><strong>怎么切回原来的麦克风？</strong></summary>

「自动切换麦克风」默认开启。使用无线麦克风时，在 iPhone 点「开始收音」，Mac 收到第一帧音频后切换系统输入。在任一端点「停止收音」即可恢复原输入。使用语音输入时，在 Mac 菜单栏点「退出语音输入」。

断开时，Mic Phone 会撤回本次自动切换，并保留你手动更换的输入。若菜单栏出现橙色提醒，点击它就能切回原设备，或选择可用的内置麦克风。会议软件仍在使用 Mic Phone 时，请在该软件里把麦克风改为「系统默认」。[麦克风切换与恢复](docs/user-guide/README.md#restore)

</details>

<details>
<summary><strong>Wi-Fi 卡顿或掉线，快捷键会一直按住吗？</strong></summary>

网络短暂抖动时，Mic Phone 会跳过过期音频。约 2 秒没有有效心跳回复，Mac 会松键，满 6 秒仍无回复才断开。系统明确报告断开时会立即松键。需要手动结束时，可在 Mac 菜单栏点「立即释放」。

意外掉线后，保持手机 App 在前台，等它自动重连。语音就绪后重新按住说话。无线麦克风模式需要重新点「开始收音」。主动断开后，在手机点「重新连接」。[重连与更换设备](docs/user-guide/README.md#reconnect)

Mac 的[网络监测](docs/network-monitor.md)可以检查网关、DNS 和外网响应。持续检测默认关闭，开启后显示最近 60 秒的变化。图中的 HTTPS 延迟测量的是 Mac 到外网站点的响应时间，手机到 Mac 的传输情况请看「诊断日志」。

</details>

<details>
<summary><strong>诊断日志会记录语音或输入的文字吗？</strong></summary>

Mac「诊断日志」只在内存中保留本次运行最近 200 条记录，不含录音、测试输入框里的文字或配对码。分享前请检查预设名、快捷键和输入设备名称，截图时遮住配对二维码。

</details>

## 隐私与权限

- **配对**时，手机可以用相机扫码，也可以在本机识别你选取的二维码图片。两端将配对凭据保存在系统钥匙串中。
- **收音**时，iPhone 通过局域网把声音传给已配对的 Mac。语音输入在松手或再次点击关闭时结束收音。无线麦克风可以在锁屏后继续收音，结束时请点「停止收音」。接收声音的输入法、会议软件或 Skydive 可能使用云服务。
- **快捷键**由 Mac 模拟按键发送给前台应用。录制自定义组合键时，只有录制窗口获得焦点才会接收键盘事件。
- **网络检测**会访问 Apple 和百度来测量延迟，请求不携带音频、按键或配对凭据。点「立即检测」可测一次，持续检测默认关闭。详见[检测范围与流量](docs/network-monitor.md#检测范围与流量)。

## 开发与验证

[产品需求](docs/PRD.md) · [技术方案](docs/technical-design.md) · [早期界面设计](docs/mockups/README.md) · [网络监测](docs/network-monitor.md)

在仓库根目录运行 `swift test` 可执行单元测试。iOS 工程已包含在仓库中，修改工程结构后才需要运行 `xcodegen generate --spec iOS/project.yml`。

<details>
<summary><strong>Mac 按键与跨进程验证</strong></summary>

在 Mac 的「快捷键 → 按键测试」中，选择 1 秒、10 秒或 5 分钟，再点「测试 Fn」。接收窗口会显示按下、松开两次 `flagsChanged` 事件和保持时长。也可以点「显示悬浮按钮」，测试按住后滑出、松手和点击开关。

要测试实际输入法，开启「允许悬浮按钮控制其他前台应用」，让目标输入框保持焦点，再按悬浮按钮。系统快捷键可能直接生效，建议先试单个修饰键。测试窗口的快捷键和手机预设分开保存。

```sh
swift build --product MicPhoneProbe
.build/debug/MicPhoneProbe --fn
.build/debug/MicPhoneProbe --hold 10 --codes 63
.build/debug/MicPhoneProbe --smoke
.build/debug/MicPhoneProbe --hold 10 --codes 61,40
.build/debug/MicPhoneProbe --targeted --hold 300 --codes 63
```

常规测试只在接收窗口位于前台时发键。切出窗口会停止测试并请求释放。`--targeted` 只向测试进程投递事件，适合后台长时间测试。

以下命令分别运行调试版窗口交互测试和跨进程测试。界面截图保存在 `build/checks/`。

```sh
swift build --product MicPhone
.build/debug/MicPhone --self-check
mkdir -p build/checks
swiftc Sources/MicPhoneCore/*.swift scripts/check-cross-process.swift -o build/checks/CrossCheck
build/checks/CrossCheck
```

运行 `swift test -Xswiftc -DMICPHONE_LIVE_DISCOVERY --filter KnownMacTests`，可在本机用两个临时 Bonjour 服务验证多台 Mac 的发现、切换和重连。测试使用临时身份和内存配对记录。

[P0 · 本机发键验证](docs/p0/README.md) · [P1 · 手机遥控与 Bonjour 联调](docs/p1/README.md)

</details>

<details>
<summary><strong>虚拟麦克风与 iPhone 模拟器联调</strong></summary>

**无需安装驱动**。以下命令分别验证驱动、模拟收音和语音联动。模拟器测试使用测试音和模拟的 Mac 按键与音频设备。

```sh
./scripts/test-driver.sh
./scripts/check-simulator.sh --audio-mock
./scripts/check-simulator.sh --voice-mock
```

`--audio-mock` 会检查 Skydive 的三组快捷键及收音是否持续。`--voice-mock` 会检查轻点删除、长按连删和滑出停止。两组测试均在模拟的 Mac 接收端核对按键，不会启动 Skydive 或修改前台文稿。

**使用已安装的驱动**。运行 `./scripts/package-driver.sh` 可生成 `build/driver/MicPhoneDriver.pkg`。安装需要管理员授权。请在 Mic Phone 没有用于通话或录音时运行以下测试。

- `build/driver/MicPhoneAudioProbe tone 10` 向虚拟麦克风输入 10 秒测试音，可在录音软件中选择 Mic Phone 监听。
- `./scripts/verify-installed-driver.sh` 从多个进程验证收音和静音。
- `./scripts/check-simulator.sh --audio` 检查模拟器配对、1 kHz 测试音的转码和传输、停止后静音。
- `./scripts/check-simulator.sh --voice` 检查滑出松手、点击开关、Fn 事件、辅助键与空闲静音。

[P2 · 无线麦克风与驱动安装](docs/p2/README.md) · [P3 · 语音输入联动](docs/p3/README.md)

</details>

<details>
<summary><strong>版本记录</strong></summary>

| 版本 | 主要变化 |
| --- | --- |
| v0.6.0 开发中 | 可选的 Skydive 遥控、语音输入长按连删、新版 Mac 侧边栏、设备概览、权限引导、设备自检、测试输入框和网络监测 |
| v0.5.3 | 网络恢复后自动重连，控制连接正常时可单独恢复语音待命 |
| v0.5.2 | Wi-Fi 短暂卡顿时跳过过期音频，继续收音 |
| v0.5.1 | 松手后核对按键状态，增加麦克风使用情况和诊断日志 |
| v0.5.0 | 在 Mac 保存多组单键或组合键，手机随时切换预设 |

</details>

## 许可

Mic Phone 以 [MIT + No Capture License 1.1（MITNC-1.1）](LICENSE) 公开源码。第 2 条规定了授权对象和使用限制。分发本项目的副本或实质部分时，请保留完整许可、版权声明和 SPDX 标识。

虚拟麦克风驱动的设计参考了 Apple 的 [Audio Server Driver 示例](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) 和 BlackHole 的[镜像设备说明](https://github.com/ExistentialAudio/BlackHole#mirror-device)。
