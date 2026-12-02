# MacBook Charge Limit for Omarchy

Choose how far your laptop battery charges from the Omarchy bar.
Use **80%** for everyday charging, **100%** before a trip, or a custom
limit when your hardware supports it. The change takes effect immediately
and your preference is restored at boot.

This is a separate widget: your existing Battery icon stays in place.
It is a Linux plugin, not a macOS application.

![MacBook Charge Limit panel with 80% and 100% presets and a custom charge-limit slider](preview.png)

## Install

Requires Omarchy Quattro, systemd, and polkit/pkexec. The implementation
uses QML and embedded POSIX shell commands, with no Python or additional
runtime packages.

Install from the public repository:

```sh
omarchy plugin add https://github.com/JamesCaudill/macbook-charge-limit.git --enable
```

Alternatively, from a local checkout:

```sh
sh scripts/install-plugin
```

This adds the widget beside Battery. Installing the widget alone does not
change charging; choose a limit in the panel to apply and save it.
There is no separate privileged helper to install.

## Use

**Bar icon:** displays the current charge limit. Click to open the panel;
right-click to refresh its readings.

**Presets:** select **80%** or **100%**. Each selection asks for
administrator authorization before changing the limit.

**Custom slider:** choose a value from **50% to 100%**, then click
**Apply**. Dragging alone does not change charging. The button shows the
value you are about to apply.

**Keyboard:** `8` applies 80%, `0` applies 100%, arrows adjust the custom
value by 1%, Enter applies it, and Escape closes the panel. Up/Right
increase the value and Down/Left decrease it in left-to-right layouts.

**Status:** the panel distinguishes the live driver limit from the
preference saved for boot. A cap does not actively discharge a battery
that is already above it.

## How changing the limit works

Writing a hardware charging limit requires administrator privileges.
Read the embedded scripts in [`Panel.qml`](Panel.qml) before installing.

- **Reads are unprivileged.** The widget detects the kernel charging
  interface and reads its current value as your normal user.
- **Every change requires authorization.** `pkexec /bin/sh` runs the
  apply operation. Its arguments are checked again after authorization;
  only a detected charging interface and a whole-number 50-100% limit
  are accepted. Cancelling the dialog leaves charging unchanged.
- **Actual values are verified.** The script checks the driver's
  readback before saving. If a write or persistence step fails, it
  reports the error and attempts to restore the previous live and
  saved values.
- **The preference survives reboot.** Threshold writes are saved in
  `/etc/tmpfiles.d/mac-battery-charge-limit.conf`.
  `mac-battery-charge-limit.service` waits for the kernel controls and
  restores them at boot, without needing the desktop to be running.
- **100% is saved too.** Unlike plugins that delete their policy when
  selecting 100%, this plugin retains the full-charge preference until
  you change it or remove the boot policy.

There are no sudoers rules, setuid helpers, background root daemons,
network requests, automatic calibration, or forced-discharge features.

On standard Linux interfaces, a start threshold at or above the requested
end threshold is first lowered to five points below it. Start readback is
verified after the end write so drivers such as Asahi can derive it
automatically. The actual start value is saved; other valid start
thresholds are left alone.

## Hardware support

Support is detected from available kernel controls, not a list of model names.

| Hardware | Required interface |
| --- | --- |
| Intel / T2 MacBook | Apple's `applesmc` `battery_charge_limit` attribute |
| Apple Silicon / Asahi | `charge_control_end_threshold` under `/sys/class/power_supply` |
| Other Linux laptops | The same standard Linux end-threshold interface |
| Unsupported hardware or kernels | Read-only explanation; charging controls disabled |

**Physically tested:** MacBookPro16,1 with a T2 Linux kernel, and
MacBookAir6,1 (Intel) using the standard `charge_control_end_threshold`
interface alongside TLP (without TLP charge thresholds). This does not
establish compatibility with every MacBook.

**Apple Silicon / Asahi:** checked against driver source and simulated
tests, not physical Apple Silicon hardware. Some firmware accepts only
**80% or 100%**. Other custom values may be rounded by the driver; the
plugin detects the mismatch, reports an error, and attempts to restore
the previous settings instead of claiming success.

**Other laptops:** standard controls are covered by simulated tests,
not physical testing across vendors. Drivers may impose narrower limits
or different charging behavior. Verify that charging stops near the
requested value on your device.

**Missing kernel support:** the plugin cannot add a control that the
driver does not expose. This includes Apple Silicon kernels without
threshold support.

**Other charge managers:** the panel stays read-only (showing the live
limit with controls disabled) and changes are refused if batctl,
auto-cpufreq, apple-battery-guard, or `battery-charge-limit.service` is
active or enabled, or if TLP is active or enabled with
`START_CHARGE_THRESH_*` / `STOP_CHARGE_THRESH_*` configured in
`/etc/tlp.conf` or `/etc/tlp.d/*.conf` (or if TLP configs are
unreadable). If a saved boot rule from this plugin already exists when a
conflict is detected, the panel warns you to disable
`mac-battery-charge-limit.service` and remove
`/etc/tmpfiles.d/mac-battery-charge-limit.conf`. Resolve the conflict
first; the plugin never disables these services automatically.

The first supported internal battery is controlled. Per-battery settings
on multi-battery machines are not implemented.

Reference: [T2 Linux](https://wiki.t2linux.org/).

## Remove

Choose **100%** first if you want full charging restored, then remove
the widget:

```sh
omarchy plugin remove jamescaudill.mac-battery-charge-limit
```

Removing the widget does not delete its boot policy. If you have applied
a limit and also want to remove persistence:

```sh
sudo systemctl disable --now mac-battery-charge-limit.service
sudo rm /etc/systemd/system/mac-battery-charge-limit.service
sudo rm /etc/tmpfiles.d/mac-battery-charge-limit.conf
sudo systemctl daemon-reload
```

Removing the service does not change the live hardware limit.

## Development

```sh
node --test tests/charge.test.mjs
omarchy plugin validate .
```

Tests exercise the shell commands extracted from QML using temporary
fake sysfs files, including Asahi-style derived start thresholds.
They do not modify real hardware. Node is a development dependency only.

English UI strings live in [`i18n/en.json`](i18n/en.json). Additional
language catalogs can be added using Omarchy's `Translations` component;
missing translations fall back to English.

## License

[MIT](LICENSE). This is a community project, not an official Apple or
Omarchy plugin.
