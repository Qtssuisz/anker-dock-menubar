# Anker Dock Menu Bar

A native macOS menu bar app for the Anker Prime Docking Station (14-in-1, 8K, Thunderbolt 5). Tested with model **A83B5** on Apple Silicon. Requires macOS 14 or later.

- See the dock connection, upstream link speed, serial number, firmware versions, and connected USB devices.
- See dock displays, their pixel resolution, and refresh rates.
- Adjust display brightness and select inputs when the display and connection support DDC/CI.
- Open Anker Dock Manager from the panel. Firmware update and flashing are outside this app's scope.

| Light | Dark |
| --- | --- |
| ![Light panel](docs/light.png) | ![Dark panel](docs/dark.png) |

## Install and uninstall

Install the Xcode Command Line Tools, then run:

```sh
make install
open "$HOME/Applications/Dock Menu Bar.app"
```

Open the gear menu to enable **Launch at Login**. It is off by default and may require approval in macOS Login Items settings. Before uninstalling, turn it off and quit the app from the panel, then run `make uninstall`.

`make build SIGN=0` builds an unsigned application bundle. The regular build uses local ad hoc signing.

## Display controls

DDC/CI uses macOS's private IOAVService interface. Some displays, cables, and adapters block DDC. The panel shows an unavailable status for that display and leaves its other information visible. If a display answers the current input query but has never returned a capability list, the panel marks the fallback input options as unconfirmed. Confirmed capability lists are cached by display serial number while the current input is read live.

Switching away from the Mac's input can make the display disappear from macOS and interrupt DDC. Before switching, note which port the Mac uses. To recover, open the monitor's on-screen input menu using its physical controls and reselect that port.

The dock panel uses system data for status and topology. If installed, Anker Dock Manager's A83B5-specific read command supplies the full dock serial. If the read fails, the panel marks the USB Billboard serial as potentially incomplete. See the [interoperability notes](docs/protocol.md).

## Known issues

The A83B5 HDMI display can fail to appear if a USB-C display connects first. See [HDMI display missing after connecting a USB-C display](docs/hdmi-after-usb-c.md) for recovery steps and test results.

## License and acknowledgments

This project is MIT-licensed. The Apple Silicon DDC implementation references [m1ddc](https://github.com/waydabber/m1ddc) by waydabber, whose [MIT license](docs/m1ddc-LICENSE.txt) is included.

This is an unofficial project and is not affiliated with Anker. Anker is a trademark of Anker Innovations.

## 中文说明

适用于 Apple Silicon 和 macOS 14 以上，已在 Anker Prime 雷电 5 坞站（14 合 1，A83B5）上验证。运行 `make install` 安装，面板齿轮可开启登录自启。卸载前关闭自启并退出，再运行 `make uninstall`。显示器或转接链路不支持 DDC/CI 时，面板会标出不可调节。切离 Mac 的输入源可能导致画面和 DDC 控制同时断开，请用显示器实体按键切回原接口。本项目为非官方工具，与 Anker 无关。
