本版修复 USB 转发在输入管理员密码后闪退的问题。
This build fixes Moonlight quitting right after the administrator password is entered for USB forwarding.

## 修复 | Fixes

- 修复选择 USB 设备转发、输入管理员密码后应用闪退（[#153](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/153)）。
  Fixed the app quitting after a USB device is chosen for forwarding and the administrator password is entered ([#153](https://github.com/skyhua0224/moonlight-macos-enhanced/issues/153)).
- 停止 USB 转发或连接失败后，设备会被正确释放，不再一直被占用。
  Stopping USB forwarding, or a failed connection, now releases the device instead of leaving it held.
