import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, existsSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import test from "node:test";

const qml = readFileSync(new URL("../Panel.qml", import.meta.url), "utf8");
function script(name) {
  const match = qml.match(new RegExp("property string " + name + ": `([\\s\\S]*?)`"));
  assert.ok(match, `Missing ${name}`);
  return match[1].replace(/\\\\/g, "\\");
}

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "mac-charge-test-"));
  t.after(() => rmSync(root, { recursive: true }));
  const file = (path, value) => {
    const full = join(root, path);
    mkdirSync(join(full, ".."), { recursive: true });
    writeFileSync(full, String(value) + "\n");
    return full;
  };
  mkdirSync(join(root, "etc/tmpfiles.d"), { recursive: true });
  mkdirSync(join(root, "etc/systemd/system"), { recursive: true });
  const shim = file("bin/systemctl", `#!/bin/sh
case "$1" in
  is-active)
    if [ "$3" = "$TEST_CONFLICT" ]; then exit 0; fi
    if [ "$3" = mac-battery-charge-limit.service ] && [ -f "$TEST_ROOT/enabled" ]; then exit 0; fi
    exit 3;;
  is-enabled)
    if [ "$3" = "$TEST_ENABLED_CONFLICT" ]; then exit 0; fi
    [ "$3" = mac-battery-charge-limit.service ] && [ -f "$TEST_ROOT/enabled" ];;
  daemon-reload) [ "$TEST_FAIL" != yes ];;
  enable)
    touch "$TEST_ROOT/enabled"
    exec /usr/bin/systemd-tmpfiles --create "$TEST_ROOT/etc/tmpfiles.d/mac-battery-charge-limit.conf";;
  *) echo "Unexpected systemctl operation" >&2; exit 1;;
esac`);
  const chmod = spawnSync("/bin/chmod", ["755", shim]);
  assert.equal(chmod.status, 0);
  const catShim = file("bin/cat", `#!/bin/sh
if [ "$TEST_DERIVED_START" = yes ] || [ "$TEST_BAD_START" = yes ]; then
  if [ "$1" = "$TEST_ROOT/sys/class/power_supply/macsmc-battery/charge_control_start_threshold" ]; then
    end=$(/bin/cat "$TEST_ROOT/sys/class/power_supply/macsmc-battery/charge_control_end_threshold")
    if [ "$TEST_BAD_START" = yes ] || [ "$end" -ge 100 ]; then printf '100\\n'
    else printf '%s\\n' "$((end - 5))"; fi
    exit 0
  fi
fi
exec /bin/cat "$@"`);
  assert.equal(spawnSync("/bin/chmod", ["755", catShim]).status, 0);
  const translate = code => code.replaceAll("/sys/", root + "/sys/")
    .replaceAll("/etc/", root + "/etc/");
  const run = (name, args = [], extraEnv = {}) => spawnSync("/bin/sh",
    ["-c", translate(script(name)), "charge-test", ...args],
    { encoding: "utf8", env: { ...process.env, PATH: root + "/bin:" + process.env.PATH,
      TEST_ROOT: root, TEST_CONFLICT: "", TEST_ENABLED_CONFLICT: "", TEST_FAIL: "",
      TEST_DERIVED_START: "", TEST_BAD_START: "", ...extraEnv } });
  return { root, file, run, translate };
}

function apple(f) {
  f.file("sys/class/power_supply/BAT0/type", "Battery");
  f.file("sys/class/dmi/id/sys_vendor", "Apple Inc.");
  f.file("sys/class/dmi/id/product_name", "MacBookPro16,1");
  return f.file("sys/bus/acpi/drivers/applesmc/APP0001:00/battery_charge_limit", 100);
}

function standard(f, name = "BAT0") {
  f.file(`sys/class/power_supply/${name}/type`, "Battery");
  f.file(`sys/class/power_supply/${name}/charge_control_start_threshold`, 95);
  return f.file(`sys/class/power_supply/${name}/charge_control_end_threshold`, 100);
}

test("T2 limit is applied, saved, read back, and restored by the boot command", t => {
  const f = fixture(t);
  const path = apple(f);
  const result = f.run("applyScript", ["apple-smc", path, "80"]);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout.trim(), "80");
  assert.equal(readFileSync(path, "utf8").trim(), "80");
  const probe = f.run("probeScript");
  assert.equal(probe.status, 0, probe.stderr);
  assert.match(probe.stdout, /backend=apple-smc/);
  assert.match(probe.stdout, /saved=80/);
  assert.match(probe.stdout, /persistent=1/);
  // Unlike sysfs attributes, regular files retain trailing bytes after a tmpfiles write.
  writeFileSync(path, "");
  const unit = readFileSync(join(f.root, "etc/systemd/system/mac-battery-charge-limit.service"), "utf8");
  const boot = unit.match(/ExecStart=\/bin\/sh -ec '([^\n]+)'/)[1];
  const reapplied = spawnSync("/bin/sh", ["-ec", boot], { encoding: "utf8" });
  assert.equal(reapplied.status, 0, reapplied.stderr);
  assert.equal(readFileSync(path, "utf8").trim(), "80");
});

test("standard thresholds lower the start threshold only when needed", t => {
  const f = fixture(t);
  const path = standard(f);
  const other = standard(f, "BAT1");
  const result = f.run("applyScript", ["standard", path, "80"]);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(readFileSync(join(path, "../charge_control_start_threshold"), "utf8").trim(), "75");
  assert.equal(readFileSync(other, "utf8").trim(), "100");
  const full = f.run("applyScript", ["standard", path, "100"]);
  assert.equal(full.status, 0, full.stderr);
  assert.equal(readFileSync(path, "utf8").trim(), "100");
  assert.match(readFileSync(join(f.root, "etc/tmpfiles.d/mac-battery-charge-limit.conf"), "utf8"), /100\n$/);
});

test("Apple Silicon derived start thresholds support 100 to 80 and back", t => {
  const f = fixture(t);
  const path = standard(f, "macsmc-battery");
  f.file("sys/class/power_supply/macsmc-battery/charge_control_start_threshold", 100);
  assert.match(f.run("probeScript").stdout, /backend=standard/);
  const start = join(path, "../charge_control_start_threshold");
  const config = join(f.root, "etc/tmpfiles.d/mac-battery-charge-limit.conf");
  for (const [limit, derivedStart] of [[80, 75], [100, 100]]) {
    const result = f.run("applyScript", ["standard", path, String(limit)], { TEST_DERIVED_START: "yes" });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(readFileSync(path, "utf8").trim(), String(limit));
    assert.ok(readFileSync(config, "utf8").includes(`w ${start} - - - - ${derivedStart}\n`));
  }
});

test("a start threshold still above the applied end rolls back without saving", t => {
  const f = fixture(t);
  const path = standard(f, "macsmc-battery");
  f.file("sys/class/power_supply/macsmc-battery/charge_control_start_threshold", 100);
  const result = f.run("applyScript", ["standard", path, "80"], { TEST_BAD_START: "yes" });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /start threshold above/);
  assert.equal(readFileSync(path, "utf8").trim(), "100");
  assert.equal(existsSync(join(f.root, "etc/tmpfiles.d/mac-battery-charge-limit.conf")), false);
});

test("unsupported batteries stay read-only and external devices are excluded", t => {
  const f = fixture(t);
  f.file("sys/class/power_supply/mouse/type", "Battery");
  f.file("sys/class/power_supply/mouse/scope", "Device");
  f.file("sys/class/power_supply/mouse/charge_control_end_threshold", 100);
  assert.match(f.run("probeScript").stdout, /present=0/);
  f.file("sys/class/power_supply/BAT0/type", "Battery");
  assert.match(f.run("probeScript").stdout, /backend=unsupported/);
});

test("invalid limits and arbitrary paths cannot be applied", t => {
  const f = fixture(t);
  const path = apple(f);
  for (const limit of ["49", "101", "80.5", "80; touch anything"]) {
    const result = f.run("applyScript", ["apple-smc", path, limit]);
    assert.notEqual(result.status, 0);
  }
  assert.notEqual(f.run("applyScript", ["standard", "/etc/passwd", "80"]).status, 0);
  assert.equal(readFileSync(path, "utf8").trim(), "100");
  assert.equal(existsSync(join(f.root, "etc/tmpfiles.d/mac-battery-charge-limit.conf")), false);
});

test("another active charge manager prevents changes", t => {
  const f = fixture(t);
  const path = apple(f);
  const result = f.run("applyScript", ["apple-smc", path, "80"], { TEST_CONFLICT: "auto-cpufreq.service" });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Another charge manager/);
  assert.equal(readFileSync(path, "utf8").trim(), "100");
});

test("TLP is allowed unless effective charge thresholds are configured", t => {
  const f = fixture(t);
  const path = standard(f);
  f.file("etc/tlp.d/01-macbook.conf", "WIFI_PWR_ON_BAT=off\nSTOP_CHARGE_THRESH_BAT0=80");
  f.file("etc/tlp.conf", '#STOP_CHARGE_THRESH_BAT0=80\nSTOP_CHARGE_THRESH_BAT0=""\nCPU_BOOST_ON_BAT=0');
  const probeOk = f.run("probeScript", [], { TEST_CONFLICT: "tlp.service" });
  assert.equal(probeOk.status, 0, probeOk.stderr);
  assert.match(probeOk.stdout, /conflict=\n/);
  const ok = f.run("applyScript", ["standard", path, "80"], { TEST_CONFLICT: "tlp.service" });
  assert.equal(ok.status, 0, ok.stderr);
  assert.equal(readFileSync(path, "utf8").trim(), "80");

  f.file("etc/tlp.conf", "STOP_CHARGE_THRESH_BAT0+=80");
  const probeAppend = f.run("probeScript", [], { TEST_CONFLICT: "tlp.service" });
  assert.equal(probeAppend.status, 0, probeAppend.stderr);
  assert.match(probeAppend.stdout, /limit=80\n/);
  assert.match(probeAppend.stdout, /saved=80\n/);
  assert.match(probeAppend.stdout, /persistent=1\n/);
  assert.match(probeAppend.stdout, /conflict=tlp\.service\n/);
  const blocked = f.run("applyScript", ["standard", path, "100"], { TEST_CONFLICT: "tlp.service" });
  assert.notEqual(blocked.status, 0);
  assert.match(blocked.stderr, /Another charge manager.*tlp\.service/);
  assert.equal(readFileSync(path, "utf8").trim(), "80");

  // Invalid TLP lines (indented, single-quoted, trailing text) must not clear an earlier threshold.
  f.file("etc/tlp.d/01-macbook.conf", "STOP_CHARGE_THRESH_BAT0=80");
  f.file("etc/tlp.conf", "  STOP_CHARGE_THRESH_BAT0=\"\"\nSTOP_CHARGE_THRESH_BAT0=''\nSTOP_CHARGE_THRESH_BAT0=\"\" extra");
  const probeInvalidOverride = f.run("probeScript", [], { TEST_CONFLICT: "tlp.service" });
  assert.equal(probeInvalidOverride.status, 0, probeInvalidOverride.stderr);
  assert.match(probeInvalidOverride.stdout, /conflict=tlp\.service\n/);
  const blockedInvalidOverride = f.run("applyScript", ["standard", path, "100"], { TEST_CONFLICT: "tlp.service" });
  assert.notEqual(blockedInvalidOverride.status, 0);

  if (process.getuid && process.getuid() !== 0) {
    const secretCfg = f.file("etc/tlp.d/99-secret.conf", "STOP_CHARGE_THRESH_BAT0=75");
    assert.equal(spawnSync("/bin/chmod", ["000", secretCfg]).status, 0);
    t.after(() => spawnSync("/bin/chmod", ["644", secretCfg]));
    const probeUnreadable = f.run("probeScript", [], { TEST_CONFLICT: "tlp.service" });
    assert.equal(probeUnreadable.status, 0, probeUnreadable.stderr);
    assert.match(probeUnreadable.stdout, /conflict=tlp\.service\n/);
    assert.match(probeUnreadable.stdout, /conflict_reason=unreadable\n/);
  }
});

test("an enabled but stopped charge manager cannot overwrite the next boot", t => {
  const f = fixture(t);
  const path = apple(f);
  const result = f.run("applyScript", ["apple-smc", path, "80"], { TEST_ENABLED_CONFLICT: "battery-charge-limit.service" });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /active or enabled/);
  assert.equal(readFileSync(path, "utf8").trim(), "100");
});

test("persistence failure restores live thresholds and the previous preference", t => {
  const f = fixture(t);
  const path = standard(f);
  const config = f.file("etc/tmpfiles.d/mac-battery-charge-limit.conf", `w ${path} - - - - 100`);
  const before = readFileSync(config, "utf8");
  const result = f.run("applyScript", ["standard", path, "80"], { TEST_FAIL: "yes" });
  assert.notEqual(result.status, 0);
  assert.equal(readFileSync(path, "utf8").trim(), "100");
  assert.equal(readFileSync(join(path, "../charge_control_start_threshold"), "utf8").trim(), "95");
  assert.equal(readFileSync(config, "utf8"), before);
});

test("ambiguous Apple controls are not selected", t => {
  const f = fixture(t);
  const path = apple(f);
  f.file("sys/bus/acpi/drivers/applesmc/APP0001:01/battery_charge_limit", 100);
  assert.match(f.run("probeScript").stdout, /backend=unsupported/);
  assert.notEqual(f.run("applyScript", ["apple-smc", path, "80"]).status, 0);
});

test("slider arrows increase up/right, decrease down/left, and respect bounds", () => {
  const handler = qml.match(/onMoveRequested: function\(dx, dy\) \{([\s\S]*?)\}/);
  assert.ok(handler);
  const move = new Function("root", "dx", "dy", handler[1]);
  for (const [initial, dx, dy, expected] of [
    [80, 0, -1, 81], [80, 0, 1, 79], [80, 1, 0, 81], [80, -1, 0, 79],
    [100, 0, -1, 100], [50, 0, 1, 50], [100, 1, 0, 100], [50, -1, 0, 50]
  ]) {
    const root = { pendingLimit: initial, ready: true };
    move(root, dx, dy);
    assert.equal(root.pendingLimit, expected);
  }
  const readOnly = { pendingLimit: 80, ready: false };
  move(readOnly, 1, 0);
  assert.equal(readOnly.pendingLimit, 80);
});
