#!/usr/bin/env bash
#
# rootfs-script-test.sh — run the firmware's own first-boot scripts against the
# REAL aarch64 uci binary, on the host, without root.
#
# Why this exists: the first-boot defaults were written, reviewed, and "verified"
# with a shell mock of uci — and shipped a bug that made both headline features
# silently do nothing.  The script called
#
#     uci -q set "wireless.radio0.disabled='0'"
#
# where the quotes sit INSIDE the double-quoted argument, so uci stores the value
# as the literal `'0'` rather than `0`.  OpenWrt's config_get_bool does not
# recognise `'0'` as false and falls back to the default, so the radio stayed
# disabled while /etc/config/wireless looked correct.  A mock that echoes back
# whatever string it is handed cannot catch that; the real parser can.  Note that
# `uci batch` DOES strip the quotes, so both forms are in use in this tree and
# only one of them is wrong.
#
# How it works: the rootfs tarball is extracted, and the aarch64 uci from that
# rootfs is executed under qemu-aarch64-static with `-c` pointing at a scratch
# config directory.  qemu-user alone would resolve absolute paths against the
# host, and `-L` only fixes the loader, so `-c` is what keeps the test away from
# the host's own /etc — verified: this never writes to the host /etc/config.
#
# Requirements: qemu-aarch64-static on PATH or in $QEMU_AARCH64.
#   curl -sfL -o ~/.local/bin/qemu-aarch64-static \
#     https://github.com/multiarch/qemu-user-static/releases/latest/download/qemu-aarch64-static
#   chmod +x ~/.local/bin/qemu-aarch64-static
#
# Usage: scripts/rootfs-script-test.sh [path/to/rootfs.tar.gz]
#
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The real artifact name ends in -targz-rootfs.tar.gz: image.mk builds device
# images as $(IMG_PREFIX)-$(PROFILE)-<fs>-<image>, i.e.
# openwrt-mediatek-filogic-hiveton_h5000m-targz-rootfs.tar.gz.  A hardcoded
# ...-rootfs.tar.gz guess made this script refuse its own build output, so with
# no argument pick whatever rootfs tarball the last local build produced.
ROOTFS_TARBALL="${1:-}"
if [ -z "$ROOTFS_TARBALL" ]; then
	for f in "${ROOT_DIR}"/artifacts/*-targz-rootfs.tar.gz "${ROOT_DIR}"/artifacts/*-rootfs.tar.gz; do
		if [ -f "$f" ]; then
			ROOTFS_TARBALL="$f"
			break
		fi
	done
fi
: "${ROOTFS_TARBALL:=${ROOT_DIR}/artifacts/openwrt-mediatek-filogic-hiveton_h5000m-targz-rootfs.tar.gz}"
QEMU_AARCH64="${QEMU_AARCH64:-$(command -v qemu-aarch64-static || true)}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0

ok() {
	printf '  \033[1;32mPASS\033[0m %s\n' "$1"
	pass=$((pass + 1))
}
bad() {
	printf '  \033[1;31mFAIL\033[0m %s\n' "$1"
	fail=$((fail + 1))
}
check() { # check <description> <expected> <actual>
	if [ "$2" = "$3" ]; then ok "$1 ($3)"; else bad "$1 — expected [$2], got [$3]"; fi
}

# A script under test that exits nonzero used to abort this harness on the spot
# (set -e), so a real artifact defect reported only "rc=2" and none of the
# checks that would have named it ever ran.  Report it as a failed check and
# carry on: the per-field checks below then say which values are still wrong.
run_script() { # run_script <label> <command...>
	local label="$1"
	shift
	"$@" && return 0
	bad "$label — the script exited nonzero (its own output above says why)"
	return 0
}

[ -n "$QEMU_AARCH64" ] || {
	echo "qemu-aarch64-static not found; see the header of this script" >&2
	exit 2
}
[ -f "$ROOTFS_TARBALL" ] || {
	echo "rootfs tarball not found: $ROOTFS_TARBALL" >&2
	exit 2
}

echo "== extracting $(basename "$ROOTFS_TARBALL")"
mkdir -p "$WORK/root"
tar -xzf "$ROOTFS_TARBALL" -C "$WORK/root"

UCI="$WORK/root/sbin/uci"
[ -x "$UCI" ] || {
	echo "no uci in the rootfs" >&2
	exit 2
}
file "$UCI" | grep -q aarch64 || {
	echo "$UCI is not aarch64 — wrong artifact?" >&2
	exit 2
}

# CRLF guard.  Every shell script in this rootfs starts with `#!/bin/sh`, and a
# Windows checkout without .gitattributes stores them with CRLF, which makes
# `#!/bin/sh\r` an interpreter that does not exist: sh then reports
# "`: not found`" against lines it cannot parse and the first-boot pass silently
# does nothing on the device.  This was shipped once (artifact built from a
# CRLF working tree) and the only symptom was four "not found" lines, so it is
# now a fatal, self-describing failure rather than a puzzle.
crlf_hits=""
for f in "$WORK"/root/usr/sbin/h5000m-* "$WORK"/root/etc/h5000m-*.conf \
	"$WORK"/root/etc/uci-defaults/*h5000m* "$WORK"/root/etc/hotplug.d/*/*h5000m*; do
	[ -f "$f" ] || continue
	if grep -q $'\r' "$f"; then
		crlf_hits="$crlf_hits ${f#"$WORK/root"}"
	fi
done
if [ -n "$crlf_hits" ]; then
	printf '  \033[1;31mFAIL\033[0m the image ships CRLF line endings:%s\n' "$crlf_hits" >&2
	printf '       a shell script with \r in it cannot run; rebuild from an LF working tree\n' >&2
	exit 1
fi

# The real uci, with -c so it reads and writes our scratch config dir and never
# the host's /etc/config.
mkdir -p "$WORK/bin" "$WORK/config"
cat >"$WORK/bin/uci" <<EOF
#!/bin/sh
exec "${QEMU_AARCH64}" -L "$WORK/root" "$UCI" -c "$WORK/config" "\$@"
EOF
chmod +x "$WORK/bin/uci"
export PATH="$WORK/bin:$PATH"

# Commands that reach outside the scratch config are stubbed once, here, before
# any profile runs.  `ubus` matters for the wireless path: configure_wireless
# nudges netifd with `ubus call network.wireless retry`, and on the host that
# would either find the host's own ubus or nothing at all.  A stub keeps the
# harness from depending on which of those the runner happens to have.
for t in sysctl modprobe logger ubus; do
	printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/$t"
	chmod +x "$WORK/bin/$t"
done

# The script under test, with its absolute runtime paths redirected.  Only the
# paths change; the uci invocations are exactly what ships.
SCRIPT="$WORK/root/usr/sbin/h5000m-firstboot"
[ -f "$SCRIPT" ] || {
	echo "h5000m-firstboot missing from the rootfs" >&2
	exit 2
}
sed -e "s|/etc/config/|$WORK/config/|g" \
	-e "s|/etc/h5000m-defaults.conf|$WORK/h5000m-defaults.conf|g" \
	-e "s|/etc/h5000m-wifi-applied|$WORK/marker-wifi|g" \
	-e "s|/etc/h5000m-offload-applied|$WORK/marker-offload|g" \
	-e 's|^\[ -n "${IPKG_INSTROOT:-}" \]|false|' \
	"$SCRIPT" >"$WORK/firstboot"

# /etc/h5000m-defaults.conf as the package installs it.
cp "$WORK/root/etc/h5000m-defaults.conf" "$WORK/h5000m-defaults.conf"
# shellcheck source=/dev/null
. "$WORK/h5000m-defaults.conf"

seed_wireless() { # seed_wireless <ssid>
	cat >"$WORK/config/wireless" <<EOF
config wifi-device 'radio0'
	option type 'mac80211'
	option band '2g'
	option disabled '1'

config wifi-device 'radio1'
	option type 'mac80211'
	option band '5g'
	option disabled '1'

config wifi-iface 'default_radio0'
	option device 'radio0'
	option mode 'ap'
	option ssid '$1'

config wifi-iface 'default_radio1'
	option device 'radio1'
	option mode 'ap'
	option ssid '$1'
EOF
	printf "config defaults\n\toption input 'REJECT'\n" >"$WORK/config/firewall"
	rm -f "$WORK/marker-wifi" "$WORK/marker-offload"
}

echo
echo "== profile: untouched first boot — WiFi must come up and offload turn on"
seed_wireless OpenWrt
run_script 'untouched first boot' sh "$WORK/firstboot"

check "radio0.country" "$H5000M_WIFI_COUNTRY" "$(uci -q get wireless.radio0.country)"
check "radio0.disabled" "0" "$(uci -q get wireless.radio0.disabled)"
check "radio0.htmode" "$H5000M_WIFI_HTMODE_2G" "$(uci -q get wireless.radio0.htmode)"
check "radio1.htmode" "$H5000M_WIFI_HTMODE_5G" "$(uci -q get wireless.radio1.htmode)"
# The channel is what keeps hostapd out of a 60 s CAC.  Asserting it, not just
# the width, because "WiFi comes up late on every boot" is exactly this value
# reverting to the upstream `auto` pick (channel 36 on 5 GHz = DFS).
check "radio0.channel" "$H5000M_WIFI_CHANNEL_2G" "$(uci -q get wireless.radio0.channel)"
check "radio1.channel" "$H5000M_WIFI_CHANNEL_5G" "$(uci -q get wireless.radio1.channel)"
check "default_radio0.ssid" "$H5000M_WIFI_SSID" "$(uci -q get wireless.default_radio0.ssid)"
check "default_radio0.key" "$H5000M_WIFI_KEY" "$(uci -q get wireless.default_radio0.key)"
check "default_radio0.enc" "$H5000M_WIFI_ENCRYPTION" "$(uci -q get wireless.default_radio0.encryption)"
check "flow_offloading" "$H5000M_FLOW_OFFLOAD" "$(uci -q get firewall.@defaults[0].flow_offloading)"
check "flow_offloading_hw" "$H5000M_FLOW_OFFLOAD_HW" "$(uci -q get firewall.@defaults[0].flow_offloading_hw)"

# The bug this test was written for: a value stored with literal quotes still
# reads back looking plausible, so assert on the raw file too.
if grep -q "disabled ''" "$WORK/config/wireless"; then
	bad "wireless config holds quote-wrapped values (uci set \"k='v'\" bug)"
else
	ok "wireless config has no quote-wrapped values"
fi

echo
echo "== profile: owner already changed the SSID — nothing may be touched"
seed_wireless MyOwnWiFi
run_script 'owner already changed the SSID' sh "$WORK/firstboot"
check "ssid preserved" "MyOwnWiFi" "$(uci -q get wireless.default_radio0.ssid)"
check "radio0.disabled kept" "1" "$(uci -q get wireless.radio0.disabled)"
check "offload still applied" "$H5000M_FLOW_OFFLOAD" "$(uci -q get firewall.@defaults[0].flow_offloading)"

echo
echo "== profile: the SSID in the image IS the build-time default — must still apply"
# The default set used to be the hardcoded `OpenWrt|openwrt` pair.  Any image
# built with a different SSID then mistook its own value for an owner
# customisation, returned 1 before touching anything, and shipped with both
# radios disabled — the exact defect this profile exists to catch.
cat >"$WORK/h5000m-defaults.conf" <<'DEFEOS'
H5000M_WIFI_SSID='MyBuildSSID'
H5000M_WIFI_KEY=''
H5000M_WIFI_COUNTRY='CN'
H5000M_WIFI_ENCRYPTION='none'
H5000M_WIFI_CHANNEL_2G='1'
H5000M_WIFI_CHANNEL_5G='149'
H5000M_WIFI_HTMODE_2G='EHT40'
H5000M_WIFI_HTMODE_5G='EHT80'
H5000M_FLOW_OFFLOAD='1'
H5000M_FLOW_OFFLOAD_HW='1'
DEFEOS
seed_wireless MyBuildSSID
run_script 'build-time SSID is not an owner customisation' sh "$WORK/firstboot"
check "radio0.disabled" "0" "$(uci -q get wireless.radio0.disabled)"
check "default_radio0.ssid" "MyBuildSSID" "$(uci -q get wireless.default_radio0.ssid)"
check "the wifi marker was written" "yes" "$([ -e "$WORK/marker-wifi" ] && echo yes || echo no)"

echo
echo "== profile: a PSK mode with no key must become an open network"
# hostapd does not degrade a keyless psk2 into an open network, it refuses the
# whole AP: no SSID, only log noise.  The build allows this combination, so the
# only sane reading is "they meant open".
sed -i "s/^H5000M_WIFI_ENCRYPTION=.*/H5000M_WIFI_ENCRYPTION='psk2'/" "$WORK/h5000m-defaults.conf"
seed_wireless OpenWrt
run_script 'psk2 without a key' sh "$WORK/firstboot"
check "encryption falls back to none" "none" "$(uci -q get wireless.default_radio0.encryption)"
check "no key is left behind" "" "$(uci -q get wireless.default_radio0.key)"
check "no PMF on an open network" "" "$(uci -q get wireless.default_radio0.ieee80211w)"

echo
echo "== profile: a PSK mode WITH a key must be applied verbatim"
sed -i "s/^H5000M_WIFI_KEY=.*/H5000M_WIFI_KEY='secret123'/" "$WORK/h5000m-defaults.conf"
seed_wireless OpenWrt
run_script 'psk2 with a key' sh "$WORK/firstboot"
check "encryption" "psk2" "$(uci -q get wireless.default_radio0.encryption)"
check "key" "secret123" "$(uci -q get wireless.default_radio0.key)"
check "PMF is on" "1" "$(uci -q get wireless.default_radio0.ieee80211w)"

# Back to the shipped defaults for the profiles that follow.
cp "$WORK/root/etc/h5000m-defaults.conf" "$WORK/h5000m-defaults.conf"

echo
echo "== profile: /etc/config/wireless exists but is EMPTY (as the image ships it)"
# The image ships an empty wireless file.  If the marker is written on the
# strength of the file merely existing, the ieee80211 hotplug that later fills in
# the radios finds the marker and skips for ever, and WiFi is never enabled.
cat >"$WORK/config/firewall" <<'FWEOS'
config defaults
	option input 'REJECT'
FWEOS
: >"$WORK/config/wireless"
rm -f "$WORK/marker-wifi" "$WORK/marker-offload"
run_script 'empty wireless file' sh "$WORK/firstboot"
if [ -e "$WORK/marker-wifi" ]; then
	bad "wifi marker written with no radios present — WiFi would never be configured"
else
	ok "wifi marker not written (no radios yet) and the hotplug pass can still apply it"
fi
check "offload still applied independently" "$H5000M_FLOW_OFFLOAD" "$(uci -q get firewall.@defaults[0].flow_offloading)"

echo
echo "== profile: marker present — second boot must be a no-op"
seed_wireless OpenWrt
touch "$WORK/marker-wifi" "$WORK/marker-offload"
run_script 'marker present (second boot)' sh "$WORK/firstboot"
check "radio0.disabled kept" "1" "$(uci -q get wireless.radio0.disabled)"
check "offload not applied" "" "$(uci -q get firewall.@defaults[0].flow_offloading)"

echo
echo "== the acceleration applier against the real uci (the eBPF IPv6 bypass repair)"
# Why this is here, and why a mock cannot do it: the applier answers "is this
# entry already in the bypass list?" while adding the router's own IPv6 to
# Nikki-RS's eBPF bypass list.  Written against a mock that printed a list one
# value per line, it looked right — but THIS uci prints a list on a SINGLE line
# with the values separated by a space (cli.c: uci_show_value, UCI_TYPE_LIST), so
# the whole-line comparison never matched and every run appended a second copy of
# every entry.  Measured: 7 entries became 17 after two applies, and the list
# would grow by five on every boot.  Only the real parser shows that.
ACCEL_SRC="$WORK/root/usr/sbin/h5000m-accel"
[ -f "$ACCEL_SRC" ] || {
	echo "h5000m-accel missing from the rootfs" >&2
	exit 2
}
# Only the absolute runtime paths change; the uci invocations are what ships.
sed -e "s|/etc/config/|$WORK/config/|g" \
	-e "s|/proc/net/if_inet6|$WORK/if_inet6|g" \
	-e "s|/etc/sysctl.d/|$WORK/sysctl.d/|g" \
	-e "s|/proc/sys/net/ipv4/tcp_available_congestion_control|$WORK/tcp_available|g" \
	-e "s|/etc/init.d/nikki-rs|$WORK/no-such-initd|g" \
	-e "s|/etc/init.d/firewall|$WORK/no-such-initd|g" \
	"$ACCEL_SRC" >"$WORK/accel"

# What the kernel offers is a host property: the runner may or may not have bbr.
printf 'reno cubic bbr\n' >"$WORK/tcp_available"

# sysctl, modprobe, logger and ubus are already stubbed above, before the
# first profile, so the wireless path never touches the host either.

# Two prefixes on the filtered interface, plus the three shapes that have to be
# ignored: link-local (scope 0x20), host scope (0x10), and a global address on an
# interface the hook does not filter.  Field order is address, ifindex,
# prefixlen, scope, flags, devname.
cat >"$WORK/if_inet6" <<'IFINET6'
fd12000000000000000000000000002a 02 40 00 00 br-lan
20010db800000000000000000000002a 02 40 00 00 br-lan
fe80000000000000000000000000002a 02 40 20 80 br-lan
00000000000000000000000000000001 01 80 10 80 lo
20010db800000001000000000000002a 03 40 00 00 wan0
IFINET6

seed_ebpf() { # seed_ebpf <enabled>
	cat >"$WORK/config/nikki-rs" <<EOF
config ebpf 'ebpf'
	option enabled '${1:-1}'
	list lan_interface 'br-lan'
	list bypass_dst_ips '127.0.0.0/8'
	list bypass_dst_ips '169.254.0.0/16'
	list bypass_dst_ips '192.168.0.0/16'
	list bypass_dst_ips '224.0.0.0/4'
	list bypass_dst_ips '::1/128'
	list bypass_dst_ips 'fe80::/10'
	list bypass_dst_ips 'ff00::/8'
EOF
	# The applier refuses to touch the firewall before this section exists.
	#
	# No profile / flow_offload / bbr / ebpf_proxy keys: the applier does not read
	# or write any of them any more (offload belongs to luci-app-firewall's Zones
	# page, BBR to kmod-tcp-bbr's own 12-tcp-bbr.conf, and the eBPF switch to
	# Nikki-RS's own eBPF page).  Seeding them would test a contract that no
	# longer exists — and seeding ebpf_proxy would hide the regression where the
	# applier starts honouring it again.
	printf "config defaults\n\toption input 'REJECT'\n" >"$WORK/config/firewall"
	printf "config settings 'settings'\n\toption fullcone '0'\n" >"$WORK/config/h5000m_accel"
}

# Count tokens, not lines: counting lines would itself encode the bug this test
# exists for.
bypass_count() { uci -q get nikki-rs.ebpf.bypass_dst_ips | tr ' ' '\n' | grep -c .; }
bypass_has() {
	case " $(uci -q get nikki-rs.ebpf.bypass_dst_ips) " in
		*" $1 "*) return 0 ;;
		*) return 1 ;;
	esac
}

seed_ebpf 1
run_script 'accel apply (first)' sh "$WORK/accel" apply
check "bypass entries after the first apply" "10" "$(bypass_count)"
for entry in 'fc00::/7' 'fd12:0:0:0:0:0:0:0/64' '2001:db8:0:0:0:0:0:0/64'; do
	if bypass_has "$entry"; then
		ok "the router's own IPv6 is in the bypass list: $entry"
	else
		bad "the router's own IPv6 is missing from the bypass list: $entry"
	fi
done
for entry in 'fe80:0:0:0:0:0:0:0/64' '2001:db8:0:1:0:0:0:0/64'; do
	if bypass_has "$entry"; then
		bad "added an address the hook does not filter: $entry"
	else
		ok "not added (not a global address on the filtered interface): $entry"
	fi
done

run_script 'accel apply (second)' sh "$WORK/accel" apply
check "a second apply adds nothing (the whole-line bug appended copies)" "10" "$(bypass_count)"
if grep -q "''" "$WORK/config/nikki-rs"; then
	bad "bypass config holds quote-wrapped values (uci set \"k='v'\" bug)"
else
	ok "the bypass list has no quote-wrapped values"
fi
check "check-bypass reports nothing missing once repaired" "" "$(sh "$WORK/accel" check-bypass)"

# The applier must not write the offload keys any more.  Those two belong to
# luci-app-firewall's Zones page (one tristate writing exactly
# firewall.@defaults[0].flow_offloading / _hw); while this applier also wrote
# them, the two UIs disagreed — and h5000m-firstboot wrote them a third time.
# Asserting their absence is what stops a future edit from quietly bringing the
# conflict back.
run_script 'accel apply (must not touch the offload keys)' sh "$WORK/accel" apply
for knob in flow_offloading flow_offloading_hw; do
	if [ -n "$(uci -q get "firewall.@defaults[0].${knob}" 2>/dev/null)" ]; then
		bad "the applier wrote firewall.${knob}, which luci-app-firewall owns"
	else
		ok "the applier leaves firewall.${knob} alone (upstream Zones page owns it)"
	fi
done

seed_ebpf 0
run_script 'accel apply (eBPF disabled)' sh "$WORK/accel" apply
check "with eBPF disabled the list is left exactly as it was" "7" "$(bypass_count)"

# The eBPF switch belongs to Nikki-RS's own page.  This applier used to expose a
# tristate that wrote nikki-rs.ebpf.enabled, so saving an unrelated page could
# rewrite another package's config.  Assert the switch is never touched, in both
# directions, and with the config key present as a stale leftover from an
# upgraded device.  This is the regression guard: re-adding the tristate would
# flip this to FAIL.
printf "config settings 'settings'\n\toption fullcone '0'\n\toption ebpf_proxy 'on'\n" >"$WORK/config/h5000m_accel"
seed_ebpf 0
run_script 'accel apply (stale ebpf_proxy=on must be ignored)' sh "$WORK/accel" apply
check "a stale ebpf_proxy=on does not switch Nikki-RS's eBPF on" \
	"0" "$(uci -q get nikki-rs.ebpf.enabled)"
printf "config settings 'settings'\n\toption fullcone '0'\n\toption ebpf_proxy 'off'\n" >"$WORK/config/h5000m_accel"
seed_ebpf 1
run_script 'accel apply (stale ebpf_proxy=off must be ignored)' sh "$WORK/accel" apply
check "a stale ebpf_proxy=off does not switch Nikki-RS's eBPF off" \
	"1" "$(uci -q get nikki-rs.ebpf.enabled)"

# BBR is no longer this applier's business.
#
# kmod-tcp-bbr installs /etc/sysctl.d/12-tcp-bbr.conf (contents:
# `net.ipv4.tcp_congestion_control=bbr`) plus /etc/modules.d/tcp-bbr, so BBR is
# on by default and survives a reboot without any help from this package.  The
# 90- drop-in this applier used to write is gone, because a page that "turned
# BBR off" by deleting it just let upstream's 12- file take over again.
#
# What is worth asserting now is the retirement: a device upgraded from the
# version that did write 90-h5000m-accel.conf still has that file on disk, and
# while it exists it silently pins BBR ahead of upstream's policy.
ACCEL_DROPIN="$WORK/sysctl.d/90-h5000m-accel.conf"
mkdir -p "${ACCEL_DROPIN%/*}" 2>/dev/null
printf 'net.ipv4.tcp_congestion_control=cubic\n' >"$ACCEL_DROPIN"

printf "config settings 'settings'\n\toption fullcone '0'\n" >"$WORK/config/h5000m_accel"
seed_ebpf 1
run_script 'accel apply (legacy bbr drop-in present)' sh "$WORK/accel" apply
if [ -e "$ACCEL_DROPIN" ]; then
	bad 'a legacy 90-h5000m-accel.conf survived, so it still overrides BBR'
else
	ok 'the legacy BBR drop-in is removed (BBR follows kmod-tcp-bbr again)'
fi

# And the applier must not write a replacement: BBR's owner is upstream now.
if grep -rqs 'tcp_congestion_control' "$WORK/sysctl.d" 2>/dev/null; then
	bad 'the applier wrote a congestion-control drop-in even though it no longer owns BBR'
else
	ok 'the applier writes no BBR drop-in of its own'
fi

printf '\n\033[1m== summary ==\033[0m\n  passed: %s\n  failed: %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
echo "  the first-boot scripts and the acceleration applier behave correctly under the real uci"
