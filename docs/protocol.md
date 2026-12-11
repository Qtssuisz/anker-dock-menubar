# A83B5 interoperability notes

These notes document observations from Anker Dock Manager 1.1.7 for interoperability. They describe its A83B5 device-information path in our own words. The repository contains no code or assets extracted from that application.

For USB VID/PID `291A:83B5`, the official application delegates to its model-specific VIA ConsoleTool.

| Argument | Operation | Observed response |
| --- | --- | --- |
| `/CKSN` | Read serial number | A line with the `Information_in_flash:` prefix followed by the serial. A successful macOS run can return exit status 1. |
| `/BCDDEV` | Read USB device version | A hexadecimal value follows `Return_Value = `. On the tested dock, `0x0100` denotes 1.0. |

The executable wraps the device transport. This investigation did not establish the underlying packet layout or a HID GET report for those operations. The app requests only `/CKSN` from the optional official tool. The USB descriptor and the Thunderbolt controller's version are read from macOS and shown separately. The local USB interface label may be shorter than the official serial.

The A83B5 page in the observed release exposed device information and a firmware page. No A83B5-specific lighting, port-control or factory-reset command was established through those interfaces. Display controls in this app use each monitor's DDC/CI connection. Firmware update, flashing and serial programming are excluded.
