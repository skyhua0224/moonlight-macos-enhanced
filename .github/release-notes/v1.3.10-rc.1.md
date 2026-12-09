本版修复最小化后画面卡在加载动画、唤醒主机迟迟不发包、非 DualSense 手柄被丢弃、关闭主窗口后无法重新打开，并补齐若干输入细节。
This build fixes the picture sticking on the loading animation after a minimize, the slow Wake-on-LAN packets, non-DualSense controllers being dropped, and the main window that could not be reopened, and it finishes several input details.

## 修复 | Fixes

- 修复最小化或 ⌘H 隐藏后恢复窗口，画面一直停在加载动画、音频仍在播放（[#149](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/149)）。
  Fixed the picture staying on the loading animation, with audio still playing, after the window was restored from a minimize or ⌘H ([#149](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/149)).
- 修复点击“唤醒”后约 60 秒才发出第一个唤醒包（[#148](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/148)）。
  Fixed the first wake packet going out only about 60 seconds after pressing Wake ([#148](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/148)).
- 修复手柄驱动默认选 HID 时，非 DualSense 手柄被直接丢弃（[#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)）。
  Fixed controllers other than the DualSense being dropped when the controller driver is HID, the default ([#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)).
- 修复 Xbox 手柄（蓝牙）在 HID 驱动下什么都发不出去；按键布局改为读手柄自己声明的（15 键或 10 键），并支持 Guide 与 Share 键（[#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)）。
  Fixed Xbox controllers (Bluetooth) sending nothing under the HID driver; the button layout is now read from what the pad itself declares (15 or 10 buttons), and the Guide and Share buttons are mapped ([#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)).
- 修复关闭主窗口后无法再次打开：点击 Dock 图标或在“窗口”菜单选“主窗口”即可（[#129](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/129)）。
  Fixed the main window not coming back after it was closed: click the Dock icon or choose Main Window in the Window menu ([#129](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/129)).
- 修复其他应用代发 ⌘C 这类按键时，主机的 Win 键被一直按住、约 20 秒后弹出开始菜单（[#144](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/144)）。
  Fixed the host's Win key staying down, and the Start menu opening about 20 seconds later, when another app posts a chord such as ⌘C ([#144](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/144)).
- 修复排队中的按下之后，鼠标按键释放顺序错误；限定游戏鼠标侧键的范围（[#141](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/141)）。
  Fixed mouse buttons being released out of order behind a queued press, and bounded the side buttons of game mice ([#141](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/141)).

## 其他改进 | More improvements

- 释放鼠标的快捷键现在可以是“至少两个修饰键加一个按键”，并提供官方 Moonlight 的 Ctrl+Option+Shift+Z 预设（[#131](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/131)）。
  The release-mouse shortcut can now be at least two modifiers plus a key, with the official Moonlight Ctrl+Option+Shift+Z as a preset ([#131](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/131)).
- “捕获系统快捷键”现在包含 Option+空格，并可添加自定义透传按键（[#145](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/145)）。
  Capture System Shortcuts now includes Option+Space and accepts a list of custom pass-through keys ([#145](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/145)).

<details><summary>详细变更 | Detailed changes</summary>

#### 串流与窗口 | Stream and window

- 加载遮罩只在窗口第一次出现时显示一次；窗口从 Dock 或 ⌘H 回来时不再重新盖上一层永远等不到“首帧”的遮罩。
  The loading cover is shown once, when the window first appears; coming back from the Dock or ⌘H no longer puts up a cover that waits for a first frame that will not be announced again.
- 点击 Dock 图标时，只要主窗口不在（被关闭，或仅剩设置、关于等窗口），就会重新打开它；已最小化的窗口按系统规则恢复。串流进行中保持原行为。
  A Dock click reopens the main window whenever it is gone (closed, or only Settings or About is open); a minimized window is restored by the system as usual. While a stream is running the behavior is unchanged.
- “窗口”菜单新增“主窗口”（⌘0）。
  The Window menu gains Main Window (⌘0).

#### 唤醒 | Wake-on-LAN

- 先发 255.255.255.255 广播，再处理已保存的地址；保存地址里的“:端口”会先去掉；数字地址立即发出，主机名在后台解析，解析完成再补发，慢速 DNS 不再拖住第一个包。
  The 255.255.255.255 broadcast goes out first, then the stored addresses; a stored ":port" is stripped; numeric addresses are sent at once and host names are resolved in the background and sent when they resolve, so a slow DNS no longer holds back the first packet.
- 解析时指定 UDP，每个地址不再重复发送三次。
  Resolution now asks for UDP, so each address is no longer sent three times.

#### 手柄 | Controllers

- 驱动为 HID、但 HID 一直没有收到某只手柄的报告时，连续 3 次扫描后改由 GameController 接管；HID 已有报告时不抢；DualSense 与 MFi 手柄行为不变。
  When the driver is HID and no HID report ever arrives for a pad, GameController takes it after 3 scans; a pad with HID reports is left alone, and DualSense and MFi pads behave as before.
- Xbox 与 KingKong 手柄的第一个可识别按键或摇杆值就会打开 HID 的发送开关（此前只有 PlayStation 与 Switch 的解析器会打开）；若 GameController 已先接管该手柄，会先放手，同一只手柄不会走两条通路。
  The first recognised button or axis value of an Xbox or KingKong pad opens the HID send gate (before, only the PlayStation and Switch parsers did); if GameController had already taken that pad it lets go first, so one pad never sends on both paths.
- Xbox 扳机按 0..1023 的声明范围换算为 0..255（此前只取低 8 位），方向键换方向时会松开上一个方向；Xbox One S 的 Windows 模式（Rx/Ry 右摇杆、Z/Rz 扳机）与 Linux/蓝牙 LE 模式（Z/Rz 右摇杆、模拟控制扳机）各按自己的描述符解析。
  Xbox triggers are scaled from their declared 0..1023 range to 0..255 (before, only the low 8 bits were kept), the d-pad releases the previous direction when it changes, and the Xbox One S Windows mode (Rx/Ry right stick, Z/Rz triggers) and the Linux / Bluetooth LE mode (Z/Rz right stick, Simulation Controls triggers) are each read from their own descriptor.
- 日志 `[hid-pad]` 行记录每个手柄的布局，以及前 60 秒（或开启输入诊断时一直）每次按键、方向键和摇杆/扳机变化所对应的控件与原始 usage。
  `[hid-pad]` log lines record each pad's layout and, for the first 60 seconds of its input (or always while input diagnostics are on), every button, d-pad and stick or trigger change with the control it decoded to and the raw usage.

#### 输入 | Input

- 释放鼠标快捷键在按键按下时响应，先释放主机上仍按住的修饰键再交还鼠标，按住不会重复触发。
  The release shortcut answers on key down, releases the modifiers the host still holds and gives the mouse back; holding the key does not repeat the action.
- Option+空格不含 Shift 才会被捕获；强制退出（⌥⌘Esc）与锁屏（⌃⌘Q）始终留给 macOS，也不能加入透传列表。
  Option+Space is taken only without Shift; Force Quit (⌥⌘Esc) and Lock Screen (⌃⌘Q) always stay with macOS and cannot be added to the pass-through list.

#### 日志 | Logs

- 串流结束时写入的“输入统计摘要”归在日志“输入”分类下（回归测试已加入）。
  The input statistics summary written when a stream ends is filed under the Input log category (a regression test is added).

</details>
