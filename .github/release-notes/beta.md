本版修复 Xbox 手柄在 HID 驱动下的摇杆与识别问题。
This build fixes the stick and identification problems of Xbox controllers under the HID driver.

## 修复 | Fixes

- 修复 Xbox 手柄摇杆静止时漂移、行程不是正圆（[#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)）。
  Fixed the sticks of an Xbox controller drifting at rest and not covering a full circle ([#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)).
- 修复 Xbox 与 DualSense 同时连接时，两只手柄在主机上共用一个手柄（[#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)）。
  Fixed an Xbox controller and a DualSense sharing one controller on the host when both are connected ([#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)).
- 修复 Xbox 手柄被识别为 DualSense（[#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)）。
  Fixed an Xbox controller being identified as a DualSense ([#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)).
- 串流开始后再连接 DualSense，不再影响已连接的其他手柄（[#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)）。
  Connecting a DualSense after a stream has started no longer affects the other connected controllers ([#139](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/139)).
