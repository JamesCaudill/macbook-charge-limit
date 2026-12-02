pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "jamescaudill.mac-battery-charge-limit"
  ipcTarget: moduleName
  manageIpc: false

  property var snapshot: ({ present: false, supported: false, conflict: "", conflictReason: "" })
  property string errorMessage: ""
  property string actionState: ""
  property string actionError: ""
  property int appliedLimit: 0
  property int pendingLimit: 80
  property bool loaded: false
  readonly property bool ready: loaded && !errorMessage && snapshot.supported && !snapshot.conflict && !actionProc.running
  readonly property string actionMessage: actionState === "applied"
    ? strings.t("applied").arg(Commons.I18n.formatNumber(appliedLimit))
    : actionState === "failed" ? strings.t("failed").arg(actionError)
    : actionState ? strings.t(actionState) : ""
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property string fontFamily: bar ? bar.fontFamily : Commons.Style.font.family

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // Probe only kernel-reported internal batteries; no arbitrary filesystem paths.
  readonly property string probeScript: `
set -eu
first=""; chosen=""; count=0
for d in /sys/class/power_supply/*; do
  [ -f "$d/type" ] || continue
  [ "$(cat "$d/type")" = Battery ] || continue
  if [ -f "$d/scope" ] && [ "$(cat "$d/scope")" = Device ]; then continue; fi
  if [ -f "$d/present" ] && [ "$(cat "$d/present")" = 0 ]; then continue; fi
  count=$((count + 1))
  [ -n "$first" ] || first="$d"
  if [ -z "$chosen" ] && [ -f "$d/charge_control_end_threshold" ]; then chosen="$d"; fi
done
[ -n "$first" ] || { printf 'present=0\\n'; exit 0; }
backend=unsupported; path=""
if [ -n "$chosen" ]; then
  backend=standard; path="$chosen/charge_control_end_threshold"
else
  chosen="$first"
  if [ "$count" -eq 1 ] && [ -f /sys/class/dmi/id/sys_vendor ] &&
     [ "$(cat /sys/class/dmi/id/sys_vendor)" = 'Apple Inc.' ]; then
    product=$(cat /sys/class/dmi/id/product_name)
    case "$product" in MacBook*)
      controls=0; candidate=""
      for f in /sys/bus/acpi/drivers/applesmc/APP0001:*/battery_charge_limit; do
        [ -f "$f" ] || continue
        controls=$((controls + 1)); candidate="$f"
      done
      if [ "$controls" -eq 1 ]; then backend=apple-smc; path="$candidate"; fi
    esac
  fi
fi
printf 'present=1\\nbackend=%s\\npath=%s\\n' "$backend" "$path"
if [ -n "$path" ]; then
  printf 'limit=%s\\n' "$(cat "$path")"
  if [ -f /etc/tmpfiles.d/mac-battery-charge-limit.conf ]; then
    awk -v p="$path" '$1 == "w" && $2 == p {print "saved=" $7}' /etc/tmpfiles.d/mac-battery-charge-limit.conf
  fi
fi
if systemctl is-enabled --quiet mac-battery-charge-limit.service &&
   systemctl is-active --quiet mac-battery-charge-limit.service; then
  printf 'persistent=1\\n'
else
  printf 'persistent=0\\n'
fi
conflict=""; conflict_reason=""
for unit in auto-cpufreq.service batctl.service apple-battery-guard.service battery-charge-limit.service; do
  if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit"; then
    conflict="$unit"; break
  fi
done
if [ -z "$conflict" ] && (systemctl is-active --quiet tlp.service || systemctl is-enabled --quiet tlp.service); then
  unreadable=0
  if [ -d /etc/tlp.d ] && { [ ! -r /etc/tlp.d ] || [ ! -x /etc/tlp.d ]; }; then
    unreadable=1
  fi
  set --
  if [ "$unreadable" -eq 0 ]; then
    for f in /etc/tlp.d/*.conf /etc/tlp.conf; do
      [ -e "$f" ] || continue
      [ -f "$f" ] || continue
      if [ ! -r "$f" ]; then unreadable=1; continue; fi
      set -- "$@" "$f"
    done
  fi
  if [ "$unreadable" -eq 1 ]; then
    conflict="tlp.service"; conflict_reason="unreadable"
  elif [ "$#" -gt 0 ]; then
    rc=0
    awk '
      BEGIN { dq = sprintf("%c", 34) }
      {
        line = $0
        if (line !~ /^(START|STOP)_CHARGE_THRESH_[A-Z0-9_]+[+]?=/) next
        eq = index(line, "=")
        lhs = substr(line, 1, eq - 1)
        raw = substr(line, eq + 1)
        append = (substr(lhs, length(lhs)) == "+")
        key = append ? substr(lhs, 1, length(lhs) - 1) : lhs
        if (substr(raw, 1, 1) == dq) {
          rest = substr(raw, 2)
          c = index(rest, dq)
          if (c == 0) next
          val = substr(rest, 1, c - 1)
          tail = substr(rest, c + 1)
          if (tail !~ /^[[:space:]]*(#.*)?$/) next
        } else {
          val = raw
          sub(/[[:space:]]*#.*$/, "", val)
          sub(/[[:space:]]+$/, "", val)
        }
        if (val !~ /^[0-9a-zA-Z _.:-]*$/) next
        vals[key] = (append && vals[key] != "") ? vals[key] " " val : val
      }
      END {
        for (k in vals) if (vals[k] ~ /[0-9]/) exit 0
        exit 1
      }
    ' "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then conflict="tlp.service"
    elif [ "$rc" -ne 1 ]; then conflict="tlp.service"; conflict_reason="unreadable"
    fi
  fi
fi
printf 'conflict=%s\\nconflict_reason=%s\\n' "$conflict" "$conflict_reason"
`

  // pkexec authorizes this fixed operation; all incoming values are checked again as root.
  readonly property string applyScript: `
set -eu
backend="$1"; requested_path="$2"; limit="$3"
case "$limit" in ""|*[!0-9]*) echo "Invalid charge limit" >&2; exit 1;; esac
[ "$limit" -ge 50 ] && [ "$limit" -le 100 ] || { echo "Limit must be 50-100" >&2; exit 1; }
for unit in auto-cpufreq.service batctl.service apple-battery-guard.service battery-charge-limit.service; do
  if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit"; then
    echo "Another charge manager is active or enabled: $unit" >&2; exit 1
  fi
done
if systemctl is-active --quiet tlp.service || systemctl is-enabled --quiet tlp.service; then
  unreadable=0
  if [ -d /etc/tlp.d ] && { [ ! -r /etc/tlp.d ] || [ ! -x /etc/tlp.d ]; }; then
    unreadable=1
  fi
  set --
  if [ "$unreadable" -eq 0 ]; then
    for f in /etc/tlp.d/*.conf /etc/tlp.conf; do
      [ -e "$f" ] || continue
      [ -f "$f" ] || continue
      if [ ! -r "$f" ]; then unreadable=1; continue; fi
      set -- "$@" "$f"
    done
  fi
  if [ "$unreadable" -eq 1 ]; then
    echo "Cannot inspect TLP configuration to verify charge thresholds" >&2; exit 1
  elif [ "$#" -gt 0 ]; then
    rc=0
    awk '
      BEGIN { dq = sprintf("%c", 34) }
      {
        line = $0
        if (line !~ /^(START|STOP)_CHARGE_THRESH_[A-Z0-9_]+[+]?=/) next
        eq = index(line, "=")
        lhs = substr(line, 1, eq - 1)
        raw = substr(line, eq + 1)
        append = (substr(lhs, length(lhs)) == "+")
        key = append ? substr(lhs, 1, length(lhs) - 1) : lhs
        if (substr(raw, 1, 1) == dq) {
          rest = substr(raw, 2)
          c = index(rest, dq)
          if (c == 0) next
          val = substr(rest, 1, c - 1)
          tail = substr(rest, c + 1)
          if (tail !~ /^[[:space:]]*(#.*)?$/) next
        } else {
          val = raw
          sub(/[[:space:]]*#.*$/, "", val)
          sub(/[[:space:]]+$/, "", val)
        }
        if (val !~ /^[0-9a-zA-Z _.:-]*$/) next
        vals[key] = (append && vals[key] != "") ? vals[key] " " val : val
      }
      END {
        for (k in vals) if (vals[k] ~ /[0-9]/) exit 0
        exit 1
      }
    ' "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "Another charge manager is active or enabled: tlp.service" >&2; exit 1
    elif [ "$rc" -ne 1 ]; then
      echo "Cannot inspect TLP configuration to verify charge thresholds" >&2; exit 1
    fi
  fi
fi
path=""; start=""
case "$backend" in
  standard)
    for d in /sys/class/power_supply/*; do
      [ -f "$d/type" ] || continue
      [ "$(cat "$d/type")" = Battery ] || continue
      if [ -f "$d/scope" ] && [ "$(cat "$d/scope")" = Device ]; then continue; fi
      if [ -f "$d/present" ] && [ "$(cat "$d/present")" = 0 ]; then continue; fi
      if [ "$d/charge_control_end_threshold" = "$requested_path" ] && [ -f "$requested_path" ]; then
        path="$requested_path"
        [ ! -f "$d/charge_control_start_threshold" ] || start="$d/charge_control_start_threshold"
        break
      fi
    done
    ;;
  apple-smc)
    [ "$(cat /sys/class/dmi/id/sys_vendor)" = 'Apple Inc.' ] || exit 1
    product=$(cat /sys/class/dmi/id/product_name)
    case "$product" in MacBook*) ;; *) echo "Not an Apple MacBook" >&2; exit 1;; esac
    count=0; candidate=""
    for f in /sys/bus/acpi/drivers/applesmc/APP0001:*/battery_charge_limit; do
      [ -f "$f" ] || continue
      count=$((count + 1)); candidate="$f"
    done
    if [ "$count" -eq 1 ] && [ "$candidate" = "$requested_path" ]; then path="$candidate"; fi
    ;;
esac
[ -n "$path" ] || { echo "Charge control is unavailable or unsupported" >&2; exit 1; }
config=/etc/tmpfiles.d/mac-battery-charge-limit.conf
old_end=$(cat "$path"); old_start=""; new_start=""
[ -z "$start" ] || old_start=$(cat "$start")
tmp=$(mktemp /etc/tmpfiles.d/.mac-charge-XXXXXX)
backup=$(mktemp /etc/tmpfiles.d/.mac-charge-backup-XXXXXX)
had_config=0; committed=0
if [ -f "$config" ]; then cp "$config" "$backup"; had_config=1; fi
rollback() {
  result=$?
  if [ "$committed" -eq 0 ]; then
    printf '%s\\n' "$old_end" > "$path" || echo "Could not restore previous charge limit" >&2
    if [ -n "$old_start" ]; then printf '%s\\n' "$old_start" > "$start" || echo "Could not restore start threshold" >&2; fi
    if [ "$had_config" -eq 1 ]; then
      cp "$backup" "$config" || echo "Could not restore saved preference" >&2
    else
      rm -f "$config"
    fi
  fi
  rm -f "$tmp" "$backup"
  exit "$result"
}
trap rollback EXIT
if [ -n "$old_start" ]; then
  new_start="$old_start"
  if [ "$old_start" -ge "$limit" ]; then
    new_start=$((limit - 5))
    printf '%s\\n' "$new_start" > "$start"
  fi
fi
printf '%s\\n' "$limit" > "$path"
[ "$(cat "$path")" -eq "$limit" ] || { echo "Driver rejected charge limit" >&2; exit 1; }
if [ -n "$start" ]; then
  # Some drivers derive the start threshold from the end setting.
  new_start=$(cat "$start")
  [ "$new_start" -le "$limit" ] || { echo "Driver reports start threshold above charge limit" >&2; exit 1; }
  printf 'w %s - - - - %s\\n' "$start" "$new_start" > "$tmp"
fi
printf 'w %s - - - - %s\\n' "$path" "$limit" >> "$tmp"
chmod 644 "$tmp"
mv "$tmp" "$config"
cat > /etc/systemd/system/mac-battery-charge-limit.service <<'UNIT'
[Unit]
Description=Restore saved battery charge limit
After=systemd-modules-load.service
ConditionPathExists=/etc/tmpfiles.d/mac-battery-charge-limit.conf
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=40
ExecStart=/bin/sh -ec 'for i in $(seq 1 30); do ready=1; while read -r kind path rest; do [ -e "$path" ] || ready=0; done < /etc/tmpfiles.d/mac-battery-charge-limit.conf; if [ "$ready" -eq 1 ]; then exec /usr/bin/systemd-tmpfiles --create /etc/tmpfiles.d/mac-battery-charge-limit.conf; fi; sleep 1; done; echo "Saved battery charge control unavailable" >&2; exit 1'
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/mac-battery-charge-limit.service
systemctl daemon-reload
systemctl enable --now mac-battery-charge-limit.service
[ "$(cat "$path")" -eq "$limit" ] || { echo "Charge limit changed during application" >&2; exit 1; }
committed=1
printf '%s\\n' "$limit"
`

  function refresh() { if (!statusProc.running) statusProc.running = true }

  function applyLimit(limit) {
    if (!ready || !Number.isInteger(limit) || limit < 50 || limit > 100) return
    pendingLimit = limit
    actionState = "authorize"
    actionProc.requestedLimit = limit
    actionProc.command = ["pkexec", "/bin/sh", "-c", applyScript, "mac-battery-charge-limit",
      snapshot.backend, snapshot.path, String(limit)]
    actionProc.running = true
  }

  function parseStatus(raw) {
    var values = {}
    raw.split("\n").forEach(function(line) {
      var split = line.indexOf("=")
      if (split > 0) values[line.slice(0, split)] = line.slice(split + 1)
    })
    var present = values.present === "1"
    var supported = present && (values.backend === "standard" || values.backend === "apple-smc")
    if (present && ["standard", "apple-smc", "unsupported"].indexOf(values.backend) < 0)
      throw new Error("Invalid battery backend")
    if (supported && (!/^\d+$/.test(values.limit || "") || Number(values.limit) < 0 || Number(values.limit) > 100))
      throw new Error("Invalid driver limit")
    if (values.present !== "0" && values.present !== "1")
      throw new Error("Incomplete battery status")
    return { present: present, supported: supported, backend: values.backend || "unsupported",
      path: values.path || "", limit: supported ? Number(values.limit) : null,
      saved: /^\d+$/.test(values.saved || "") ? Number(values.saved) : null,
      persistent: values.persistent === "1", conflict: values.conflict || "",
      conflictReason: values.conflict_reason || "" }
  }

  Commons.ShellIpc {
    target: root.moduleName
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): void { root.refresh() }
    function status(): string {
      var content = panel.loadedContent
      return JSON.stringify({
        snapshot: root.snapshot, error: root.errorMessage, loaded: root.loaded,
        busy: actionProc.running, ready: root.ready, opened: root.opened,
        panelRect: root.opened ? {
          x: panel.cardOrigin.x, y: panel.cardOrigin.y,
          width: panel.contentWidth, height: panel.drawnHeight
        } : null,
        content: content ? {
          width: content.width, height: content.height,
          sliderWidth: content.customSlider.width, sliderHeight: content.customSlider.height,
          pendingLimit: root.pendingLimit,
          applyWidth: content.customButton.width, applyHeight: content.customButton.height,
          applyEnabled: content.customButton.enabled
        } : null
      })
    }
  }

  Process {
    id: statusProc
    command: ["/bin/sh", "-c", root.probeScript]
    stdout: StdioCollector { id: statusOutput }
    stderr: StdioCollector { id: statusError }
    onExited: function(code) {
      root.loaded = true
      try {
        if (code !== 0) throw new Error(statusError.text.slice(0, 4096) || "Battery probe failed")
        root.snapshot = root.parseStatus(statusOutput.text.slice(0, 4096))
        root.errorMessage = ""
      } catch (error) {
        root.errorMessage = String(error)
      }
    }
  }

  Process {
    id: actionProc
    property int requestedLimit: 0
    stdout: StdioCollector { id: actionOutput }
    stderr: StdioCollector { id: actionErrorOutput }
    onExited: function(code) {
      if (code === 126) root.actionState = "cancelled"
      else if (code === 0 && actionOutput.text.trim() === String(requestedLimit)) {
        root.appliedLimit = requestedLimit
        root.actionState = "applied"
      } else {
        root.actionError = actionErrorOutput.text.slice(0, 4096) || actionOutput.text.slice(0, 4096) || "Charge change failed"
        root.actionState = "failed"
      }
      root.refresh()
    }
  }

  Timer {
    interval: root.opened ? 5000 : 30000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }
  onOpenedChanged: if (opened) {
    if (snapshot.supported) pendingLimit = Math.max(50, Math.min(100, snapshot.limit))
    refresh()
  }
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰂄"
    labelText: !vertical && root.snapshot.supported
      ? Commons.I18n.formatNumber(root.snapshot.limit) + "%" : ""
    slotSize: Commons.Style.bar.iconSlot * (labelText ? 2 : 1)
    tooltipText: strings.t("title")
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) root.refresh()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Commons.Style.space(380))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)
    content: PanelKeyCatcher {
      property alias customSlider: limitSlider
      property alias customButton: applyButton
      implicitHeight: column.implicitHeight
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        if (!root.ready) return
        root.pendingLimit = Math.max(50, Math.min(100, root.pendingLimit + (dx !== 0 ? dx : -dy)))
      }
      onActivateRequested: root.applyLimit(root.pendingLimit)
      onTextKey: function(text, modifiers) {
        if (modifiers !== Qt.NoModifier) return
        if (text === "8") root.applyLimit(80)
        else if (text === "0") root.applyLimit(100)
      }

      Column {
        id: column
        width: parent.width
        spacing: Commons.Style.space(12)
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: strings.t("title")
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Commons.Style.font.heading
          wrapMode: Text.Wrap
        }
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: !root.loaded ? strings.t("loading")
            : root.errorMessage ? strings.t("readFailed").arg(root.errorMessage)
            : !root.snapshot.present ? strings.t("noBattery")
            : !root.snapshot.supported ? strings.t("unsupported")
            : strings.t("backend." + root.snapshot.backend) + "\n"
              + strings.t("current").arg(Commons.I18n.formatNumber(root.snapshot.limit)) + "\n"
              + (root.snapshot.conflict
                ? (root.snapshot.conflictReason === "unreadable"
                    ? strings.t("managedByUnreadable").arg(root.snapshot.conflict)
                    : strings.t("managedBy").arg(root.snapshot.conflict))
                  + (root.snapshot.saved !== null
                    ? "\n" + strings.t("savedConflict").arg(Commons.I18n.formatNumber(root.snapshot.saved))
                    : "")
                : root.snapshot.persistent && root.snapshot.saved !== null
                  ? strings.t("saved").arg(Commons.I18n.formatNumber(root.snapshot.saved))
                  : strings.t("notSaved"))
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Commons.Style.font.body
          wrapMode: Text.Wrap
        }
        Row {
          width: parent.width
          spacing: Commons.Style.space(8)
          Repeater {
            model: [80, 100]
            Button {
              required property int modelData
              width: (column.width - Commons.Style.space(8)) / 2
              text: strings.t("preset").arg(Commons.I18n.formatNumber(modelData))
              active: root.snapshot.limit === modelData
              enabled: root.ready
              foreground: root.foreground
              fontFamily: root.fontFamily
              bordered: true
              focusable: true
              onClicked: root.applyLimit(modelData)
            }
          }
        }
        Text {
          textFormat: Text.PlainText
          text: strings.t("custom").arg(Commons.I18n.formatNumber(root.pendingLimit))
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Commons.Style.font.body
        }
        PanelSlider {
          id: limitSlider
          width: parent.width
          bar: root.bar
          minimum: 50
          maximum: 100
          step: 1
          integer: true
          value: root.pendingLimit
          enabled: root.ready
          onMoved: function(value) { root.pendingLimit = Math.round(value) }
        }
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: strings.t("customHint")
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Commons.Style.font.bodySmall
          wrapMode: Text.Wrap
        }
        Button {
          id: applyButton
          width: parent.width
          text: strings.t("apply").arg(Commons.I18n.formatNumber(root.pendingLimit))
          enabled: root.ready
          foreground: root.foreground
          fontFamily: root.fontFamily
          bordered: true
          focusable: true
          onClicked: root.applyLimit(root.pendingLimit)
        }
        Text {
          width: parent.width
          visible: root.actionMessage !== ""
          textFormat: Text.PlainText
          text: root.actionMessage
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Commons.Style.font.body
          wrapMode: Text.Wrap
        }
        Text {
          width: parent.width
          textFormat: Text.PlainText
          text: strings.t("hint")
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Commons.Style.font.bodySmall
          wrapMode: Text.Wrap
        }
      }
    }
  }
}
