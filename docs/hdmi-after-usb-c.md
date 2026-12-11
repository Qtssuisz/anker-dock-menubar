# HDMI display missing after connecting a USB-C display

With an Anker Prime Thunderbolt 5 Dock (A83B5), an HDMI display may fail to appear in macOS after a display is connected to a downstream Thunderbolt port over USB-C.

## Workaround

1. Connect the HDMI display to the dock and wait for it to show an image.
2. Connect the USB-C display to a downstream Thunderbolt port on the dock.

If both are already connected, turn off the USB-C display with its physical power button. Wait for the HDMI display to show an image, then turn the USB-C display back on. This restored both displays in our tests. Anker describes a similar wake issue and suggests connecting the lower-bandwidth display first. [A83B5 manual, FAQ 12](https://lp.ankerjapan.com/hubfs/aoos/manual/A83B5Manual.pdf#page=18)

## What we observed

The test setup was a MacBook Pro with M4 Pro running macOS 27.2, an ASUS XG27UCG at 4K 120 Hz over USB-C, and an ASUS XG27UCS at 4K 60 Hz over HDMI.

- With both displays working, the Mac showed separate HBR3 and HBR2 DisplayPort tunnels. In the failure state, the USB-C display stayed on HBR3, while the other path reported Hot Plug Detect (HPD) high, no link, no sink, and no HDMI display EDID or mode.
- On successful connections, the dock's logical DP OUT 12 carried the HDMI path and OUT 11 carried the USB-C path. In a failure trace, activation of OUT 12 instead preceded enumeration of the USB-C display, which also moved to the Mac display controller previously used by HDMI. The traces show that these assignments can change. They do not establish a fixed physical connection between OUT 12 and the HDMI converter or distinguish path allocation from link training and EDID failures.
- During a successful manual recovery, the dock logged HPD going low before HDMI re-enumerated on OUT 12. USB-C then returned on OUT 11. Disabling the Mac-side output alone left the dock reporting HPD high and the same bandwidth values, and neither external display came back until manual recovery.

## Software tests

| Test | Result |
| --- | --- |
| Lower USB-C to 60 Hz and request an IOKit probe | The mode change succeeded, but both targeted services reported the probe unsupported. HDMI remained missing. |
| Request a display scan with `SLSDetectDisplays` | No change after 10 seconds. |
| Temporarily disable USB-C with `CGSConfigureDisplayEnabled` | The display left the active list, but the USB-C path still reported HBR3. HDMI remained missing. |
| Request `IOAVControllerForceHotPlugDetect` on the active USB-C controller | The call succeeded and the host stopped driving both DP tunnels. Neither external display returned within 15 seconds, and manual recovery was needed. |
| Use DDC to switch the USB-C display to its unused DisplayPort input | The write returned success, but subsequent reads still reported USB-C. The tunnel stayed up and HDMI remained missing. |
| Use DDC to power off the USB-C display | The `0xD6=0x05` command did not release the link. On this display, `0xD6=0x04` turned it off and HDMI appeared after about 2.6 seconds. The DDC connection disappeared with the USB-C tunnel, so turning the screen back on required its physical power button. |

The app does not attempt automatic reconnection. None of these software tests reliably restored both displays without manual recovery.
