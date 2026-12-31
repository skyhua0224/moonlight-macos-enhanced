本版修复了配对、鼠标定位和退出全屏串流时的问题，并加入对 2026 款 Steam 手柄的实验性支持。
This build fixes issues with pairing, mouse positioning and leaving a full-screen stream, and adds experimental support for the 2026 Steam Controller.

## 新功能 | What’s New

- 实验性支持 2026 款 Steam 手柄。暂未用实物验证 USB、蓝牙、无线接收器、震动和背键（[#162](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/162)）。
  Experimental support for the 2026 Steam Controller. USB, Bluetooth, the wireless receiver, rumble and back buttons have not yet been tested on a physical controller ([#162](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/162)).

## 修复 | Fixes

- 配对时不再通过网络直接发送 PIN，诊断日志也不再记录配对请求和响应（[#151](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/151)）。
  Pairing no longer sends the PIN itself over the network. Pairing requests and responses are also omitted from diagnostic logs ([#151](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/151)).
- 修复自由鼠标模式下画面有黑边时点击位置不准的问题，重连后也会按画面位置重新定位。
  Fixed misplaced clicks in free mouse mode when the picture has black bars, including after reconnecting.
- 按住 Command 点击或滚动时，主机也能收到 Command 键。开启“捕获系统快捷键”后，默认仍可按 ⌘W 打开断开选项（[#155](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/155)）。
  The host now receives Command when you hold it while clicking or scrolling. By default, ⌘W still opens the disconnect options when system shortcuts are captured ([#155](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/155)).
- 修复在随航显示器上已经出画面，启动提示却一直不消失的问题（[#157](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/157)）。
  Fixed a startup message that could stay on a Sidecar display after video appeared ([#157](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/157)).
- 修复全屏切换时断开串流后，其他窗口有时无法点击的问题（[#163](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/163)）。
  Fixed other windows sometimes ignoring clicks after disconnecting during a full-screen transition ([#163](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/163)).
- 修复切换主机后第二台主机一直显示“正在连接”的问题。减少串流期间的后台搜索和重复测速。
  Fixed a second host getting stuck on “Connecting” after switching hosts. Reduced background searches and repeated latency checks during streaming.
- 减少长时间搜索主机或串流时的内存占用（[#142](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/142)）。
  Reduced memory use during prolonged host searches and streaming ([#142](https://github.com/skyhua0224/moonlight-macos-enhanced/pull/142)).

## 已知限制 | Known Limitations

- “手柄驱动”选择 HID 时，部分手柄同时连接多个，只有第一个会震动。
  With the HID controller driver, only the first of several connected controllers may rumble on some models.
- 本版已通过自动测试，尚未完成真实串流验证。
  This build has passed automated tests; streaming on real hosts has not been fully verified yet.
