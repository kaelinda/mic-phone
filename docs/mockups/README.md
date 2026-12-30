# Mic Phone 首版界面概念

[产品需求](../PRD.md) · [技术方案](../technical-design.md) · 使用内置 imagegen 生成

两张效果图展示同一次语音输入。右 Option 是示例映射，用户可在 Mac 上重新录制。

## iPhone

左侧展示浅色待机，右侧展示深色使用中。深浅外观跟随系统，按下时只改变主按钮颜色、提示、波形、计时和按键状态。手指盖住按钮时，仍能从上方看见收音进度。底部辅助按钮在保持期间置灰，避免误触组合键。

![iPhone 语音输入界面，左侧待机，右侧已按住 12 秒](iphone.png)

## macOS

日常使用只需打开右上角的菜单栏面板，查看手机连接、收音和按键状态，必要时点「立即释放」。左侧设置窗口用于录制主按钮快捷键、管理辅助按钮和修改触发方式。

![macOS 快捷键设置窗口及正在收音的菜单栏面板](macos.png)

## 生成提示词

<details>
<summary>iPhone 双状态</summary>

```text
Use case: ui-mockup. Beautiful, shippable native Apple utility for a wireless microphone and push-to-talk keyboard remote called "Mic Phone". Art direction: a precise designer recording instrument, calm and tactile, generous whitespace, disciplined Apple typography, subtly machined control rims. Brand mark: a compact vermilion rounded square with five white vertical rounded sound-wave bars of unequal height. Primary accent a single warm vermilion #FF542F, carbon graphite #202124, warm silver #F4F4F2, one discreet green dot for connection. Use immaculate, screen-printed, sharp readable Simplified Chinese PingFang SC glyphs and SF Pro Latin. All UI strings must be accurate. No extra captions, no marketing slogans, no explanatory callouts, no watermarks.
Asset type: high fidelity paired iOS app product mockup. Balanced nearly SQUARE canvas, front-on, two identical titanium iPhones side by side, perfectly upright on the same baseline. Both complete handsets are extremely large filling 92% of image height, same size, same comfortable gap. Very thin realistic graphite bezels, dynamic islands, authentic 9:41 status bars, and home indicators. Neutral light warm gray studio paper backdrop, soft natural contact shadows. No people, no hands or props. The point is to compare the EXACT SAME screen with two states. Left LIGHT appearance idle, right DARK appearance while holding the microphone for 12 seconds.
Layout for BOTH screens, same coordinates, header to bottom:
• Top left small five-bar brand mark next to bold title "Mic Phone", far right a restrained gear outline. Under title a centered thin line with green status dot, small laptop symbol and "MacBook Pro 已连接".
• Inset native iOS three-way segmented control spanning the content width. EXACT three segments "语音输入" (first selected), "麦克风", "遥控器".
• Generous metering area in open space, with center large crisp timer in tabular digits, then a fine horizontal waveform built from 50 rounded vertical dashes. LEFT timer "00:00", waveform flatline of tiny gray dots. RIGHT timer "00:12", lively sculptural orange-red sound wave of varied bars tapering to faint dots at edges.
• Compact two text choices "按住说话" and "点击开关". "按住说话" shown selected with a tiny orange underline.
• The thumb-friendly hero in lower middle, a huge circular push-to-talk key, 55% of phone screen width. A thin ring of precision radial ticks around its edge like a Braun audio dial, no numerals, subtle sculpted inset groove with one restrained edge highlight. Left face matte near-black graphite, right face bright solid warm vermilion with a very subtle orange aura. Dead center big clean white SF Symbols microphone silhouette and a clear, bold Chinese action legend below it INSIDE the button. Left "按住说话", right "松开结束". No red dot or any other buttons inside. Below the key, on left show keyboard keycap "右 Option ⌥"; on right an orange-tinted keycap "右 Option ⌥" next to "已按下".
• Bottom row of three equal-width softly rounded rectangular utility keys each with matching SF Symbol above its caption. Esc circle above "取消", backspace outline above "删除", return arrow above "发送". On right phone these are softly dimmed but legible. Room above home indicator.
Keep this ultra realistic, usable, calm and composed. Pixel-perfect consistent control positions, top safe area, sharp edges. Avoid gradients on typography, sci-fi glow, excess decoration, random lines, duplicate controls or extra text.
```

</details>

<details>
<summary>macOS 菜单栏与设置</summary>

```text
Use case: ui-mockup. Beautiful, shippable native Apple utility for a wireless microphone and push-to-talk keyboard remote called "Mic Phone". Art direction: a precise designer recording instrument, calm and tactile, generous whitespace, disciplined Apple typography, subtly machined control rims. Brand mark: a compact vermilion rounded square with five white vertical rounded sound-wave bars of unequal height. Primary accent a single warm vermilion #FF542F, carbon graphite #202124, warm silver #F4F4F2, one discreet green dot for connection. Use immaculate, screen-printed, sharp readable Simplified Chinese PingFang SC glyphs and SF Pro Latin. All UI strings must be accurate. No extra captions, no marketing slogans, no explanatory callouts, no watermarks.
Asset type: landscape 3:2 desktop screenshot of the actual macOS companion app with two clearly readable native macOS surfaces shown together. Full bleed desktop wallpaper, no physical hardware. Elegant atmospheric photographic wallpaper of layers of distant slate blue mountain ridges at sunrise with pale warm peach sky and mist. The desktop itself is quiet and empty. Slim translucent macOS system menu bar along the top edge, tiny Apple symbol at far left followed by "Mic Phone", far right small menu extra icons for five-bar sound wave, Wi-Fi, battery, time "09:41". No Dock. No labels outside the UI.
Left 60%: A perfectly front-facing light macOS settings window, fully visible, offset just below the menu, title bar with three small real red yellow green traffic lights at upper left, centered title "Mic Phone 设置". Refined light warm translucent material, elegant soft shadow, larger legible text. Under title a single horizontal native toolbar of three icons with labels "通用", "快捷键" (selected with orange keyboard icon), "设备". NO sidebar. Inside a comfortable inset content area left-align bold heading "主按钮". Under it a grouped setting with a black microphone symbol, then "语音输入", a small raised right Option keycap labelled "右 Option ⌥", and far right a native outlined button "重新录制". Below, bold section heading "辅助按钮" with an icon-only + aligned to right. A native three-row list with thin system separators. Left column icon and title, middle column nice pale keycap, right dropdown. Row one "取消" maps to "Esc" and "单击". Row two "删除" maps to "Delete" and "单击". Row three "发送" maps to "Enter" and "单击". Keep this window simple without any paragraphs or footer text.
Right 33%: entirely separate smaller floating macOS menu-bar popover opening from the highlighted waveform menu bar icon at the top right. Dainty upward pointer below selected icon, softly rounded frosted off-white material with hairline outline, soft ambient shadow, no traffic lights here. Top row brand square next to bold "Mic Phone" then gear on right. Small green dot, iPhone glyph and "iPhone 已连接". Center clear elapsed timer "00:12" above a gorgeous lively horizontal audio waveform of fine vermilion rounded vertical bars tapering to dots. Beneath it small orange "右 Option 已按下" and a native white button "立即释放". Thin divider. Two rows "当前输入" with value "Mic Phone", "自动切换麦克风" with a native ON switch. Bottom a quiet "断开连接" action.
App surfaces take up most of the image, large and sharply legible. Exact controlled spacing. Leave a visible gap between settings and popover, no overlap. Native Apple styling, precise window shadows, no unrelated items or fake tiny paragraphs.
```

</details>
