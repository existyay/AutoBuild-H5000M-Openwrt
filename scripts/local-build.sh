#!/usr/bin/env bash
#
# local-build.sh — build mainline OpenWrt for the Hiveton H5000M.
#
# This is the migrated successor of existyay/Auto-H5000M-BIN's local-build.sh.
# The pipeline, the CLI, the ENABLE_* switch names and the artifact layout are
# kept deliberately familiar; what changed is the upstream (ImmortalWrt ->
# openwrt/openwrt) and the H5000M feature stack (QModem/ModemManager ->
# ddimension/wwand, luci-app-Airpifanctrl -> luci-app-h5000m-fancontrol).
#
# Usage: see `scripts/local-build.sh --help`.
#
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Upstream baseline (repo, branch, pinned revision, target triple).
# shellcheck source=../configs/upstream.env
. "${ROOT_DIR}/configs/upstream.env"

# 版本钉（sing-box 等）：与 scripts/verify-apk-repo.sh 和 build.yml 共读同一份。
# shellcheck source=../configs/pins.env
. "${ROOT_DIR}/configs/pins.env"

# ---------------------------------------------------------------- knobs ------
REPO_URL="${REPO_URL:-${OPENWRT_REPO_URL}}"
REPO_BRANCH="${REPO_BRANCH:-${OPENWRT_REPO_BRANCH}}"
SOURCE_DIR="${SOURCE_DIR:-openwrt}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-artifacts}"
THREADS="${THREADS:-$(nproc 2>/dev/null || echo 2)}"
HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL:-300}"

TARGET_BOARD="${OPENWRT_TARGET}"
TARGET_SUBTARGET="${OPENWRT_SUBTARGET}"
TARGET_PROFILE="${OPENWRT_PROFILE}"
TARGET_ARCH="${OPENWRT_ARCH}"
IMAGE_PREFIX="${OPENWRT_IMAGE_PREFIX}"

# Upstream tracking: `latest` follows the branch head (the point of a scheduled
# auto-build); `pinned` builds the revision this harness was validated against.
OPENWRT_TRACK="${OPENWRT_TRACK:-latest}"

# Exact revision to build, overriding the track above.  This is what CI sets:
# the workflow resolves the revision once, keys every cache on that value, and
# then has to build THAT revision — otherwise `ls-remote` can hand out a branch
# head that moves again before the clone, and the caches end up describing a
# tree the build never used.
OPENWRT_REVISION="${OPENWRT_REVISION:-}"

GIT_TIMEOUT="${GIT_TIMEOUT:-1800}"
FEEDS_TIMEOUT="${FEEDS_TIMEOUT:-3600}"
CONFIG_TIMEOUT="${CONFIG_TIMEOUT:-1800}"
DOWNLOAD_TIMEOUT="${DOWNLOAD_TIMEOUT:-7200}"
TOOLCHAIN_TIMEOUT="${TOOLCHAIN_TIMEOUT:-7200}"
COMPILE_TIMEOUT="${COMPILE_TIMEOUT:-28800}"

# Download accelerators — the same defaults the previous harness used; they are
# harmless outside mainland China and can be overridden to the empty string.
GOPROXY="${GOPROXY:-https://goproxy.cn,https://proxy.golang.org,direct}"
GOSUMDB="${GOSUMDB:-sum.golang.google.cn}"
DOWNLOAD_MIRROR="${DOWNLOAD_MIRROR:-https://mirrors.tuna.tsinghua.edu.cn/openwrt/sources;https://mirrors.ustc.edu.cn/openwrt/sources;https://mirrors.bfsu.edu.cn/openwrt/sources}"
export GOPROXY GOSUMDB DOWNLOAD_MIRROR
export MAKEFLAGS="-j${THREADS}"

# ----------------------------------------------------------- H5000M stack ----
# Fan control — luci-app-h5000m-fancontrol (userspace PWM policy; the tree
# patch in patches/ removes the three kernel cooling maps that would race it).
ENABLE_FANCONTROL="${ENABLE_FANCONTROL:-true}"

# Egress priority — luci-app-h5000m-netmode arbitrates wired WAN vs cellular.
ENABLE_NETMODE="${ENABLE_NETMODE:-true}"

# WWAN dialer — ddimension/wwand.  The H5000M's built-in TD Tech MT5700M
# (3466:3301, cdc_ncm) is dialled by wwand-ncm; the other backends cover QMI,
# MBIM and PCIe/MHI modules in the USB and M.2 slots.
ENABLE_WWAND="${ENABLE_WWAND:-true}"

# luci-app-mt5700m — FAN789's panel + NCM/DHCP dialer for the same module.
# MUTUALLY EXCLUSIVE with wwand on the data path: both would drive the MT5700M's
# cdc_ncm data interface and both want to own network.MT5700M.  Enabling it
# turns wwand off (see resolve_modem_stack).  It is also the only source of the
# modem temperature cache luci-app-h5000m-fancontrol reads, so a box that wants
# module temperature in the fan curve should pick this and give up wwand.
ENABLE_MT5700M="${ENABLE_MT5700M:-false}"

# ------------------------------------------------------- optional services ---
ENABLE_UPNP="${ENABLE_UPNP:-true}"
# Not built in by default.  Adblock and HomeProxy are both useful and both
# available from this project's apk repository, so they ship as =m and the owner
# decides — the image stays smaller and nothing is installed that was not asked
# for.  Turn either on with ENABLE_ADBLOCK=true / ENABLE_HOMEPROXY=true.
ENABLE_ADBLOCK="${ENABLE_ADBLOCK:-false}"
ENABLE_DOCKERMAN="${ENABLE_DOCKERMAN:-false}"
# Nikki-RS (clash-rs), replacing the old mihomo-based Nikki.  See
# install_external_packages().
ENABLE_NIKKI="${ENABLE_NIKKI:-false}"
ENABLE_OPENCLASH="${ENABLE_OPENCLASH:-false}"

# eBPF proxy kernel support.  Nikki-RS's eBPF fast path attaches TC (clsact)
# programs to the LAN/WAN interfaces and, when cgroup v2 is mounted, cgroup
# programs for host/process matching.  The TC half needs only the BPF syscall
# and the cls_bpf/act_bpf modules, which the kernel already has / the
# kmod-sched-* packages already carry.  The host half needs CONFIG_CGROUPS and
# CONFIG_CGROUP_BPF, which mainline OpenWrt leaves off, so this switch turns
# them on.
#
# Default true: the whole point of shipping Nikki-RS is the eBPF fast path, and
# a firmware that ships the app but not the kernel support would make the page's
# eBPF switch a no-op.  Turn it off only for a deliberately minimal build.
ENABLE_EBPF_PROXY_KERNEL="${ENABLE_EBPF_PROXY_KERNEL:-true}"
# Built into the image by default, matching the workflow.  A default that
# differs between a local build and CI produces two different firmwares from the
# same commit, which is worse than either choice on its own.
ENABLE_MOSDNS="${ENABLE_MOSDNS:-true}"
# Repository only, like the other proxy front-ends: built into the apk
# repository as =m, not installed into the image.  It is in the list a user sees
# after `apk update`, and `apk add luci-app-homeproxy` pulls its core.
ENABLE_HOMEPROXY="${ENABLE_HOMEPROXY:-false}"

# Mesh.  lean's luci-app-easymesh is not the OpenWrt easymesh daemon — mainline
# dropped that package.  Its LUCI_DEPENDS are kmod-cfg80211, batctl-default,
# kmod-batman-adv and dawn, i.e. a DAWN + batman-adv mesh, all of which ARE in
# the official feeds.  So this is a front-end to software mainline already has,
# not a port of something removed.
ENABLE_EASYMESH="${ENABLE_EASYMESH:-true}"
ENABLE_ADGUARDHOME="${ENABLE_ADGUARDHOME:-false}"

# Build the service packages into the apk repository even when they are not
# installed into the image.  On by default: the whole point is that a user can
# `apk add luci-app-dockerman` on the running router instead of having every
# option baked into the firmware.  Turn it off for a fast iteration build — it
# costs real time, because the Docker and proxy stacks are large Go programs.
ENABLE_REPO_PACKAGES="${ENABLE_REPO_PACKAGES:-true}"

# Clone and build the third-party proxy frontends (PassWall, PassWall2, Momo,
# fcshark, NeKoBox, luci-xray, Daed, HiJpass) alongside the ones already handled.
# They are built into the apk repository as =m, never installed into the image.
# Turn off together with ENABLE_REPO_PACKAGES for a fast iteration build — these
# pull in a lot of Go compilation.
ENABLE_PROXY_REPOS="${ENABLE_PROXY_REPOS:-true}"

# Every third-party tree clone_external() puts into package/.  Filled in as the
# clones happen; fix_mirror_hashes() consumes it.  Declared here rather than in
# main() so that it exists before the first clone under `set -u`.
CLONED_PACKAGE_DIRS=()

# Every CONFIG_PACKAGE_* name emit_service writes, recorded as `name=mode` as it
# is written.  verify_config() checks each against the build system's own package
# list, because `make defconfig` drops an unknown CONFIG_PACKAGE_x line with exit
# 0 and NO diagnostic — so an upstream rename would otherwise shrink the
# repository while every other gate stayed green.  Measured: three names in
# these emit lists (shadowsocksr-libev, simple-obfs, shadowsocks-libev) were
# bare names no package ever had, and every build dropped all three silently.
#
# The mode is part of the record because `=n` entries are a different claim: they
# say "keep this out", not "build this".  With ENABLE_REPO_PACKAGES=false the
# trees that define most of these names are not cloned at all, so asserting their
# existence would fail every repository-less build for a name that is deliberately
# switched off.  Only `=m` / `=y` entries are asserted.
EMITTED_PACKAGES=()

# ------------------------------------------------- first-boot product setup ---
# Applied once by /usr/sbin/h5000m-firstboot (uci-defaults + ieee80211 hotplug)
# and written into the image as /etc/h5000m-defaults.conf.
#
# WiFi: a freshly flashed OpenWrt leaves every radio disabled until someone logs
# in and picks a country, which reads as "WiFi does not work" on a 5G CPE.  The
# defaults below turn both radios on with one shared SSID.  CHANGE THE KEY
# before flashing anything you care about.
H5000M_WIFI_SSID="${H5000M_WIFI_SSID:-openwrt}"
# No password by default.  Encryption is `none` and there is no key, so the
# first boot brings up an open network: a fresh device is reachable without
# anyone having to know a credential that is printed nowhere.  Owners are
# expected to set their own; the first-boot script never overwrites an SSID that
# has already been changed.
H5000M_WIFI_KEY="${H5000M_WIFI_KEY:-}"
H5000M_WIFI_COUNTRY="${H5000M_WIFI_COUNTRY:-CN}"
H5000M_WIFI_ENCRYPTION="${H5000M_WIFI_ENCRYPTION:-none}"
# The channel is part of the defaults for a reason that is not cosmetic.
#
# Upstream generates `/etc/config/wireless` from what nl80211 reports
# (`wifi-detect.uc` takes `default_channel` from the first enabled frequency),
# and on the mt7996 that first 5 GHz frequency is channel 36 — the bottom of the
# DFS band.  With the country set to CN and `ieee80211h=1` on 5 GHz, hostapd's
# `hostapd_is_dfs_required()` sees a radar channel and starts a CAC before a
# single beacon goes out: 60 s of silence on that radio, on every boot, and the
# AP cannot even be brought up until it finishes.  That is the "WiFi takes a
# long time to come up" symptom.
#
# Pinning a radar-free channel removes the CAC entirely.  CN allows 149–165 for
# 5 GHz without DFS, and 2.4 GHz channel 1 is radar-free everywhere; both are
# also inside the regulatory domain of every other market this device ships to.
#
# The width follows from the channel: a 160 MHz block only exists at 36–64 (all
# DFS) and at 100–128 (also DFS), so asking for EHT160 on a radar-free channel
# is a contradiction the driver resolves by refusing the width — which is why
# the 5 GHz htmode below is EHT80 on 149–161.  Override both if your domain
# allows more.
H5000M_WIFI_CHANNEL_2G="${H5000M_WIFI_CHANNEL_2G:-1}"
H5000M_WIFI_CHANNEL_5G="${H5000M_WIFI_CHANNEL_5G:-149}"
H5000M_WIFI_HTMODE_2G="${H5000M_WIFI_HTMODE_2G:-EHT40}"
H5000M_WIFI_HTMODE_5G="${H5000M_WIFI_HTMODE_5G:-EHT80}"

# Hardware acceleration.  On mainline this is the netfilter flowtable offload
# driving the MTK PPE — the same hardware the vendor's TurboACC/hnat panel
# controls, reached through a different interface.  fw4 defaults both options to
# "0" and the stock firewall config sets neither, so nothing happens until they
# are turned on.  flow_offloading is software, flow_offloading_hw is the PPE.
H5000M_FLOW_OFFLOAD="${H5000M_FLOW_OFFLOAD:-1}"
H5000M_FLOW_OFFLOAD_HW="${H5000M_FLOW_OFFLOAD_HW:-1}"

# Base URL of this project's own apk repository, published as the apk-repo/
# build artifact.  It is baked into the firmware as
# /etc/apk/repositories.d/50-h5000m.list so the service packages (built as =m,
# not installed) and every kmod can be installed on the running router.
#
# Empty by default, and that default is deliberate.  An earlier revision derived
# a GitHub Pages URL from the repository name and baked it in unconditionally;
# the repository did not exist, so every device shipped with a source entry that
# 404'd and `apk update` reported "wget: exited with error 8" against it.  A
# source that cannot be reached is worse than no source at all: it makes the
# package manager look broken and hides the entries that do work.
#
# scripts/serve-apk-repo.sh serves artifacts/apk-repo/ over HTTP and prints the
# exact value to build with, which is the quickest way to a working setup.
H5000M_APK_REPO_URL="${H5000M_APK_REPO_URL:-}"

# --------------------------------------------------------------------- UI ----
# Argon is the theme the H5000M builds in the wild use, and it is not in any
# mainline feed, so it has to be cloned in.  Installing it is sufficient to make
# it the active theme: the package ships
# root/etc/uci-defaults/30_luci-theme-argon, which sets luci.main.mediaurlbase.
# luci-app-argon-config is its settings page and is useless without the theme.
ENABLE_THEME_ARGON="${ENABLE_THEME_ARGON:-true}"
ARGON_THEME_REPO_URL="${ARGON_THEME_REPO_URL:-https://github.com/jerrykuku/luci-theme-argon.git}"
ARGON_THEME_REPO_BRANCH="${ARGON_THEME_REPO_BRANCH:-master}"
ARGON_CONFIG_REPO_URL="${ARGON_CONFIG_REPO_URL:-https://github.com/jerrykuku/luci-app-argon-config.git}"
ARGON_CONFIG_REPO_BRANCH="${ARGON_CONFIG_REPO_BRANCH:-master}"

# ------------------------------------------------------------- run modes -----
INSTALL_DEPS=false
PREPARE_ONLY="${PREPARE_ONLY:-false}"
CONFIG_ONLY="${CONFIG_ONLY:-false}"
SKIP_TOOLCHAIN="${SKIP_TOOLCHAIN:-false}"
SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-false}"
SKIP_FEEDS_UPDATE="${SKIP_FEEDS_UPDATE:-false}"
SRC="${ROOT_DIR}/${SOURCE_DIR}"
ART="${ROOT_DIR}/${ARTIFACTS_DIR}"
LOG_FILE="${ROOT_DIR}/build.log"

# Per-package build logs, enabled by passing BUILD_LOG=1 to make below.
#
# OpenWrt already has this machinery — include/subdir.mk tees each package's
# build output into $(BUILD_LOG_DIR)/<package>/<step>.txt and writes the name of
# a failing target into that directory's error.txt — but it is gated on a config
# symbol that our build could never set:
#
#   config BUILD_LOG
#           bool "Enable log files during build process" if DEVEL
#
# `if DEVEL` makes the symbol invisible unless CONFIG_DEVEL=y, and defconfig
# then drops `CONFIG_BUILD_LOG=y` from the seed without a word.  The result was
# that every build so far kept no per-package output at all, which is why a
# failure could only ever be reported as "ERROR: package/X failed to build."
# with the reason nowhere.  Measured: with the flag the seed set, the generated
# .config contains CONFIG_BUILD_LOG_DIR="" and no CONFIG_BUILD_LOG.
#
# Passing the variables to make directly sidesteps the Kconfig visibility rule
# entirely.  Besides being the only way to get the reason for a failure, it also
# keeps the CI console readable: the same measurement showed the console output
# for one package drop from 1.9 MB to 3.9 KB while the full 277 KB landed in the
# per-package file.
BUILD_LOG_DIR="${ROOT_DIR}/logs"

usage() {
	cat <<'EOF'
Usage: scripts/local-build.sh [options]

Builds mainline OpenWrt (openwrt/openwrt, branch `main`) for the
Hiveton H5000M (mediatek/filogic, profile hiveton_h5000m).

Options:
  --install-deps        Install build dependencies (apt-get, or pacman on Arch).
  --prepare-only        Clone/update source, feeds, patches and local packages, then stop.
  --config-only         Additionally run defconfig and verify the package set, then stop.
  --pinned              Build OPENWRT_PINNED_REVISION instead of the branch head.
  --revision <sha>      Build exactly this upstream commit (wins over --pinned).
  --skip-toolchain      Skip the explicit `make toolchain/install` prebuild step.
  --skip-download       Skip `make download` prefetch.
  --skip-feeds-update   Reuse the existing feeds checkout (no ./scripts/feeds update).
  -h, --help            Show this help.

Feature switches are environment variables, e.g.

  ENABLE_MT5700M=true ENABLE_WWAND=false THREADS=8 scripts/local-build.sh
  ENABLE_NIKKI=true ENABLE_ADBLOCK=false scripts/local-build.sh

Diagnostics:
  PREBUILD_PACKAGES="package/luci-app-ssr-plus/shadowsocks-libev ..."
      Build these packages (and their dependencies) before `make world`, which
      otherwise only reaches package/luci-app-* some 160 minutes in.  A failure
      there then costs a whole three-hour run to discover.  Only the order
      changes — world would have built them anyway.  The kernel is built first,
      because a package compile needs its .config.

Board stack (defaults):
  ENABLE_FANCONTROL=true   luci-app-h5000m-fancontrol + userspace fan DTS patch
  ENABLE_NETMODE=true      luci-app-h5000m-netmode (wired WAN / 5G priority)
  ENABLE_WWAND=true        ddimension/wwand dialer (QMI/MBIM/NCM/MHI)
  ENABLE_MT5700M=false     luci-app-mt5700m instead of wwand (mutually exclusive)

Optional services (defaults):
  ENABLE_UPNP=true ENABLE_ADBLOCK=false
  ENABLE_DOCKERMAN=false
  ENABLE_NIKKI=false ENABLE_OPENCLASH=false ENABLE_MOSDNS=true
  ENABLE_HOMEPROXY=false ENABLE_ADGUARDHOME=false

Acceleration (defaults):
  ENABLE_EBPF_PROXY_KERNEL=true
      Kernel support for the Nikki-RS eBPF proxy: writes CONFIG_KERNEL_CGROUPS
      and CONFIG_KERNEL_CGROUP_BPF (the TC half comes from kmod-sched-*).
      Changing it changes the kernel ABI and forces a full kernel rebuild.
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--install-deps) INSTALL_DEPS=true ;;
		--prepare-only) PREPARE_ONLY=true ;;
		--config-only) CONFIG_ONLY=true ;;
		--pinned)
			OPENWRT_TRACK=pinned
			;;
		--revision)
			shift
			[ "$#" -gt 0 ] || {
				echo "--revision needs a commit sha" >&2
				exit 2
			}
			# Exactly 40 lowercase hex characters: the value is handed to `git
			# fetch` as an argument, so anything else (a leading `--`, a refspec,
			# whitespace) is either a mistake or an argument-injection attempt.
			# `echo`+`exit` rather than `die`: this runs during argument parsing,
			# before die() is defined at line 342, so die would be "command not
			# found" and the script would continue with a bogus revision.
			case "$1" in
				*[!0-9a-f]*)
					echo "--revision expects a 40-character commit sha, got '$1'" >&2
					exit 2
					;;
			esac
			if [ "${#1}" -ne 40 ]; then
				echo "--revision expects a 40-character commit sha, got '$1'" >&2
				exit 2
			fi
			OPENWRT_REVISION="$1"
			;;
		--skip-toolchain) SKIP_TOOLCHAIN=true ;;
		--skip-download) SKIP_DOWNLOAD=true ;;
		--skip-feeds-update) SKIP_FEEDS_UPDATE=true ;;
		-h | --help)
			usage
			exit 0
			;;
		*)
			echo "Unknown argument: $1" >&2
			usage
			exit 2
			;;
	esac
	shift
done

# ------------------------------------------------------------- logging -------
log() { printf '\033[1;34m[h5000m]\033[0m %s\n' "$*" | tee -a "$LOG_FILE"; }
warn() { printf '\033[1;33m[h5000m:warn]\033[0m %s\n' "$*" | tee -a "$LOG_FILE" >&2; }
die() {
	printf '\033[1;31m[h5000m:error]\033[0m %s\n' "$*" | tee -a "$LOG_FILE" >&2
	exit 1
}

is_true() {
	case "${1,,}" in
		1 | true | yes | y | on) return 0 ;;
		*) return 1 ;;
	esac
}

run_with_timeout() {
	local timeout_s="$1"
	shift
	if command -v timeout >/dev/null 2>&1; then
		timeout --foreground -k 30 "$timeout_s" "$@"
	else
		"$@"
	fi
}

# Put the host tools on PATH, the way upstream's own Makefile does.
#
# Buildroot's top-level Makefile exports TARGET_PATH="$(STAGING_DIR_HOST)/bin:...",
# which is how `make world` finds fwtool, mktplinkfw, padjffs2 and friends.  A
# make run from a subdirectory does not inherit that: it gets whatever PATH the
# caller had.
#
# That is the v1.4.1/v1.4.2 defect.  Build/append-metadata (image-commands.mk)
# runs `echo <json> | fwtool -I - $@` with make's leading '-' prefix, which
# ignores the failure, so:
#
#   bash: line 1: fwtool: command not found
#
# in the image step left the firmware built, correctly named and correctly
# hashed — and without the metadata block the device's sysupgrade rejects with
# "Image metadata not present".  Nothing else in the pipeline looked wrong.
#
# Prepending here is the cheap half of the fix: the image step then finds the
# tool no matter which entry point invoked the build.
stack_host_bin_path() {
	local host_bin="${SRC}/staging_dir/host/bin"

	[ -d "$host_bin" ] || return 0
	case ":${PATH}:" in
		*":${host_bin}:"*) return 0 ;;
	esac
	export PATH="${host_bin}:${PATH}"
	return 0
}

# Make sure the host tools an image rule pipes through are actually there.
#
# The toolchain cache (build.yml, "Pack the toolchain for the cache") archives
# build_dir/host and staging_dir/host but deliberately excludes nothing inside
# them, so a restored tree can carry $(STAGING_DIR_HOST)/stamp/.fwtool_installed
# — the stamp include/host-build.mk checks — while the installed binary is
# missing or half-written.  make then considers fwtool built, skips it, and the
# image rule's `echo <json> | fwtool -I - $@` dies with
#
#   bash: line 1: fwtool: command not found
#
# which make's leading '-' turns into a silently metadata-less image.  That is
# not hypothetical: it is what v1.4.1 and v1.4.2 shipped.
#
# Rebuilding is cheap (a host package, seconds) and idempotent when the binary
# is present, so this asks make for it on every build rather than trusting the
# cache.  It runs before the compile so the failure cannot happen in the first
# place; diagnose_missing_metadata keeps its own re-check for older trees.
ensure_host_tool() {
	local tool="$1"
	local path="${SRC}/staging_dir/host/bin/${tool}"
	# Package subdir, so the clean/compile targets below stay correct for any
	# tool this is used for later instead of silently assuming fwtool.
	local subdir="${2:-package/system/${tool}}"

	[ -x "$path" ] && return 0

	# No source tree yet (prepare-only/first run), or this target's tree has no
	# such package at all: nothing to build from, and nothing to restore.
	[ -d "${SRC}/${subdir}" ] || return 0

	warn "${path} is missing while the toolchain cache may carry its install stamp — rebuilding it"

	# First try the cheapest and most reliable source of the binary: the host
	# build tree itself.  Host/Install is literally
	#
	#   $(INSTALL_BIN) $(HOST_BUILD_DIR)/fwtool $(1)/bin/
	#
	# and the toolchain cache archives build_dir/host together with
	# staging_dir/host, so when only the installed binary went missing the
	# executable is usually still sitting under build_dir/ and copying it needs
	# no make, no stamps and no network.
	#
	# Both roots are searched on purpose.  fwtool sets
	# `HOST_BUILD_PREFIX:=$(STAGING_DIR_HOST)` in its Makefile, which reads like
	# staging_dir/host, but run 46220429635 proved the stamps and the build tree
	# actually land under the **hostpkg** pair
	# (staging_dir/hostpkg/stamp/.fwtool_installed,
	# build_dir/hostpkg/fwtool-2025.10.03~04cd252e) because the package has a
	# target variant and IS_PACKAGE_BUILD is therefore 1.  Hard-coding either
	# root is how the previous two attempts went wrong.
	#
	# This is not a shortcut around a working recipe — the recipe does not work
	# here.  Run 46216486355 ran `make <subdir>/host/clean <subdir>/host/compile`
	# and the log shows make resolved the first goal to the package's ordinary
	# `clean` (it removed build_dir/target-aarch64_cortex-a53_musl/fwtool-… and
	# the *target* install stamp) and then finished `host-compile` in 0.04 s with
	# an empty enter/leave pair: host-build.mk defines `host-compile:
	# .host-compile`, and .host-compile was still satisfied by the two host
	# stamps the cache had restored.  Two goals in one invocation are routed
	# through the subdir machinery, so the btype-qualified form is not reliable.
	local built
	built="$(find "${SRC}/build_dir/host" "${SRC}/build_dir/hostpkg" \
		-maxdepth 2 -name "${tool}" -type f -perm -u+x 2>/dev/null | head -n 1 || true)"
	if [ -n "$built" ]; then
		mkdir -p "$(dirname "$path")"
		if cp -f "$built" "$path" && chmod 0755 "$path"; then
			log "host tool restored from its build tree: ${path} <- ${built}"
			return 0
		fi
		warn "could not install ${built} as ${path}"
	fi

	# Fall back to make, one goal per invocation and the install forced so a
	# restored stamp cannot short-circuit it (include/host-build.mk:
	#   $(HOST_STAMP_INSTALLED): $(HOST_STAMP_BUILT) $(if $(FORCE_HOST_INSTALL),FORCE)
	# ).  The stamp is deleted first wherever it lives, because
	# host-build.mk's HOST_BUILD_PREFIX switches between staging_dir/host and
	# staging_dir/hostpkg depending on IS_PACKAGE_BUILD.
	local removed
	removed="$(find "${SRC}/staging_dir" -maxdepth 3 -name ".${tool}_installed" -print -delete 2>/dev/null || true)"
	if [ -n "$removed" ]; then
		log "removed stale install stamp(s): $(printf '%s' "$removed" | tr '\n' ' ')"
	fi

	# stderr is folded in: upstream prints "Nothing to be done" there, and that
	# line is the difference between "the target was rebuilt" and "make thought
	# it was already done" — the exact ambiguity that cost two builds.
	if ! (cd "${SRC}" &&
		run_with_timeout 600 make "${subdir}/host/compile" \
			FORCE_HOST_INSTALL=1 V=s 2>&1 |
		tail -n 30 | sed 's/^/    /'); then
		warn "rebuilding ${tool} failed; images would lose their metadata"
		return 1
	fi

	if [ -x "$path" ]; then
		log "host tool rebuilt: ${path}"
		return 0
	fi
	# Say where make thinks it installed the tool.  A restored stamp without the
	# binary means one of these two paths is not the one being checked, and the
	# answer has to come from the tree rather than from a guess.
	warn "${tool} is still absent after rebuilding it; images would lose their metadata"
	warn "looked for: ${path}"
	local found_any
	found_any="$(find "${SRC}/staging_dir" -maxdepth 4 -name "${tool}" -type f 2>/dev/null || true)"
	if [ -n "$found_any" ]; then
		warn "but the tree does contain: ${found_any//$'\n'/ }"
		warn "(that path is where Host/Install put it; the image step needs it on PATH)"
	else
		warn "and no file named ${tool} exists anywhere under ${SRC}/staging_dir"
	fi
	# The stamp that made make skip the install is the other half of the story.
	local stamps
	stamps="$(find "${SRC}/staging_dir" "${SRC}/build_dir/host" -maxdepth 3 -name ".${tool}_installed" 2>/dev/null || true)"
	[ -n "$stamps" ] && warn "install stamp(s) still present: $(printf '%s' "$stamps" | tr '\n' ' ')"
	return 1
}

# Copy the files selected by a find expression into one directory.
#
# Written as `find ... -exec cp -f {} "$dir/" \;` this forks one cp per file.
# The apk repository and the artifact directory are both flat copies of a few
# thousand small files, so that is a few thousand forks for no reason.  With a
# cp that understands --target-directory, find batches them into a handful of
# invocations instead.  The per-file form stays as the fallback for busybox cp,
# where -t does not exist.
copy_files_into() {
	local dir="$1"
	shift

	[ -d "$dir" ] || return 0
	if cp --help 2>/dev/null | grep -q -- '--target-directory'; then
		"$@" -exec cp -f -t "$dir" {} + 2>/dev/null || true
	else
		"$@" -exec cp -f {} "$dir/" \; 2>/dev/null || true
	fi
	return 0
}

# --------------------------------------------------------------- network -----
github_url_candidates() {
	local url="$1" prefix
	printf '%s\n' "$url"
	for prefix in ${GITHUB_PROXY_PREFIXES:-}; do
		printf '%s%s\n' "$prefix" "$url"
	done
}

git_clone_retry() {
	local url="$1" branch="$2" dest="$3" candidate

	for candidate in $(github_url_candidates "$url"); do
		if run_with_timeout "$GIT_TIMEOUT" \
			git clone --depth 1 --branch "$branch" "$candidate" "$dest"; then
			return 0
		fi
		warn "clone failed, trying next mirror: $candidate"
		rm -rf "$dest"
	done

	return 1
}

# --------------------------------------------------------- dependencies ------
install_deps() {
	if command -v apt-get >/dev/null 2>&1; then
		log "Installing build dependencies with apt-get"

		# Non-interactive, or apt hangs.  `-y` answers apt's own questions but
		# not debconf's, so a package that wants an answer (tzdata's zone, a
		# service restart, a config-file conflict) blocks for ever on a runner
		# with no terminal.  Observed exactly that in CI: the install step sat
		# in_progress for over thirty minutes on an install that normally takes
		# five.  The dpkg options then make the remaining decisions instead of
		# asking: keep existing config files, and do not use a pty.
		export DEBIAN_FRONTEND=noninteractive
		export DEBCONF_NONINTERACTIVE_SEEN=true
		# The timeouts matter as much as the non-interactive flags.  Without
		# them a stalled connection — most often an IPv6 route that accepts the
		# SYN and then goes nowhere — makes apt wait indefinitely rather than
		# fail, which is what turned a five-minute install into a 30+ minute
		# hang in CI.  ForceIPv4 removes the cause; the timeouts bound it if it
		# happens anyway.
		local apt_opts=(
			-o Dpkg::Options::=--force-confold
			-o Dpkg::Options::=--force-confdef
			-o Dpkg::Use-Pty=0
			-o Acquire::Retries=3
			-o Acquire::ForceIPv4=true
			-o Acquire::http::Timeout=30
			-o Acquire::https::Timeout=30
		)
		sudo -E apt-get "${apt_opts[@]}" update
		# Installed in groups, with a line printed before each.  When the CI
		# install hung, the only thing the log could say was "still running" —
		# there was no way to tell which package was responsible.  Now the last
		# line printed before a timeout names the group, and a group can be
		# bisected further without another blind 20-minute run.
		local apt_groups=(
			"build-essential ccache python3 python3-pyelftools"
			"libncurses-dev libssl-dev libgmp3-dev libmbedtls-dev zlib1g-dev libelf-dev"
			"autoconf automake libtool patch gawk gettext"
			"unzip file wget curl rsync zstd git"
			"bison flex gperf haveged"
			"libltdl-dev libmpc-dev libmpfr-dev libreadline-dev"
			"ninja-build p7zip pkgconf python3-ply python3-setuptools"
			"lld llvm clang re2c scons squashfs-tools"
			"qemu-utils subversion swig texinfo uglifyjs upx-ucl"
			"vim xmlto xxd device-tree-compiler fastjar time"
		)
		local group
		for group in "${apt_groups[@]}"; do
			log "apt: installing ${group}"
			# shellcheck disable=SC2086
			sudo -E apt-get "${apt_opts[@]}" install -y --no-install-recommends $group ||
				die "apt-get failed for: ${group}"
		done
		return 0
	fi

	if command -v pacman >/dev/null 2>&1; then
		log "Installing build dependencies with pacman"
		# Only packages that live in the official Arch repositories.  `fastjar`
		# and `uglify-js` are AUR-only and `qemu-utils` is a Debian name — the
		# Arch equivalent for the image tools is qemu-img.  The AUR extras are
		# reported below rather than silently skipped.
		sudo pacman -S --needed --noconfirm \
			base-devel ccache python python-pyelftools ncurses openssl gmp mbedtls zlib \
			autoconf automake libtool patch gawk gettext unzip file wget curl rsync zstd \
			git bison flex gperf haveged libelf dtc time qemu-img re2c scons \
			squashfs-tools subversion swig texinfo upx ninja p7zip pkgconf \
			python-ply python-setuptools vim xmlto llvm lld clang cpio

		local aur_missing=()
		for cmd in fastjar uglifyjs; do
			command -v "$cmd" >/dev/null 2>&1 || aur_missing+=("$cmd")
		done
		if [ "${#aur_missing[@]}" -gt 0 ]; then
			warn "Still missing (AUR-only on Arch): ${aur_missing[*]}"
			warn "Install them with your AUR helper if a package you enabled needs them, e.g. 'yay -S fastjar uglify-js'."
		fi
		return 0
	fi

	die "No supported package manager found (apt-get / pacman). Install the OpenWrt build deps manually."
}

# Tools the configuration stage needs.  Kept deliberately small: configuring a
# tree (feeds + defconfig) must not demand the full cross-build toolchain, or
# nobody could lint a config change without provisioning a build host.
CONFIG_TOOLS=(git make gcc g++ python3 patch gawk find tar zstd)

# Tools the download/compile stage additionally needs.
BUILD_TOOLS=(unzip rsync flex bison gperf dtc fastjar)

check_environment() {
	local tools=("${CONFIG_TOOLS[@]}") missing=() cmd

	if ! is_true "$CONFIG_ONLY" && ! is_true "$PREPARE_ONLY"; then
		tools+=("${BUILD_TOOLS[@]}")
	fi

	for cmd in "${tools[@]}"; do
		command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
	done

	command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 || missing+=("wget|curl")

	if [ "${#missing[@]}" -gt 0 ]; then
		if is_true "$CONFIG_ONLY" || is_true "$PREPARE_ONLY"; then
			die "Missing tools for the configuration stage: ${missing[*]}. Re-run with --install-deps."
		fi
		die "Missing build tools: ${missing[*]}. Re-run with --install-deps."
	fi

	if ! command -v rsync >/dev/null 2>&1; then
		warn "rsync not found; falling back to cp for package staging"
	fi

	if is_true "$CONFIG_ONLY" || is_true "$PREPARE_ONLY"; then
		log "Build host: $(uname -srm), ${THREADS} jobs (configuration stage — full build tools not checked)"
	else
		log "Build host: $(uname -srm), ${THREADS} jobs"
	fi
}

show_features() {
	log "Upstream      : ${REPO_URL} (${REPO_BRANCH}, track=${OPENWRT_TRACK})"
	log "Target        : ${TARGET_BOARD}/${TARGET_SUBTARGET} profile=${TARGET_PROFILE}"
	log "Board stack   : fancontrol=${ENABLE_FANCONTROL} netmode=${ENABLE_NETMODE} wwand=${ENABLE_WWAND} mt5700m=${ENABLE_MT5700M}"
	log "UI            : argon=${ENABLE_THEME_ARGON}"
	# Say plainly whether the default network is open — "encryption=none" is
	# easy to miss in a build log and this is a security-relevant default.
	if [ "${H5000M_WIFI_ENCRYPTION}" = 'none' ]; then
		log "First boot    : wifi=${H5000M_WIFI_SSID}/${H5000M_WIFI_COUNTRY} OPEN NETWORK (no password) offload=sw:${H5000M_FLOW_OFFLOAD}/hw:${H5000M_FLOW_OFFLOAD_HW}"
	else
		log "First boot    : wifi=${H5000M_WIFI_SSID}/${H5000M_WIFI_COUNTRY} ${H5000M_WIFI_ENCRYPTION} offload=sw:${H5000M_FLOW_OFFLOAD}/hw:${H5000M_FLOW_OFFLOAD_HW}"
	fi
	log "apk source    : ${H5000M_APK_REPO_URL:-(none)}"
	log "Optional      : upnp=${ENABLE_UPNP} adblock=${ENABLE_ADBLOCK} dockerman=${ENABLE_DOCKERMAN}"
	log "Repo extras   : build=${ENABLE_REPO_PACKAGES} (services are =m unless their switch is on)"
	log "Proxy/DNS     : nikki-rs=${ENABLE_NIKKI} openclash=${ENABLE_OPENCLASH} mosdns=${ENABLE_MOSDNS} homeproxy=${ENABLE_HOMEPROXY} adguardhome=${ENABLE_ADGUARDHOME}"
	log "eBPF kernel   : ${ENABLE_EBPF_PROXY_KERNEL} (CGROUPS + CGROUP_BPF for Nikki-RS)"
}

resolve_modem_stack() {
	# wwand and luci-app-mt5700m both dial the same MT5700M cdc_ncm interface
	# and both want to own network.MT5700M.  The previous harness enforced the
	# same rule for QModem vs luci-app-modem; keep the loud, automatic
	# resolution so a mis-set environment never produces a box with two
	# dialers racing for one modem.
	if is_true "$ENABLE_WWAND" && is_true "$ENABLE_MT5700M"; then
		warn "ENABLE_WWAND and ENABLE_MT5700M are mutually exclusive (one cdc_ncm data path, one network.MT5700M)."
		warn "Keeping wwand (the WWAN dialer) and DISABLING luci-app-mt5700m."
		ENABLE_MT5700M=false
	fi

	if ! is_true "$ENABLE_WWAND" && ! is_true "$ENABLE_MT5700M"; then
		warn "Neither ENABLE_WWAND nor ENABLE_MT5700M is set: the image will have no cellular dialer,"
		warn "and luci-app-h5000m-netmode will have no modem interface to arbitrate."
	fi
}

# ---------------------------------------------------------------- source -----
# A build tree written by another user makes every later step fail with
# something that looks unrelated.  Concretely: `cp: cannot create regular file
# 'tmp/.config': Permission denied` is swallowed by the toplevel sync check, the
# host build tools cannot write staging_dir, and the first message that names a
# package is "ERROR: package/utils/lua [host] failed to build." — measured in
# the 14a07b7 rebuild, where an inspection shell had left root-owned files in
# tmp/.  Say it once, with the path, before anything else runs.
assert_tree_writable() {
	local path
	[ -d "$SRC" ] || return 0
	for path in "$SRC" "$SRC/tmp" "$SRC/staging_dir" "$SRC/build_dir" "$SRC/package"; do
		[ -e "$path" ] || continue
		[ -w "$path" ] && continue
		die "$path is not writable by $(id -un) — another user wrote the build tree (a root shell inside a container is the usual cause); chown it back before building"
	done
}

prepare_source() {
	local rev staging

	if [ ! -d "${SRC}/.git" ]; then
		log "Cloning ${REPO_URL} (${REPO_BRANCH})"

		# Clone beside the target and merge, rather than cloning into it.  CI
		# restores its caches before this runs, and two of them live inside the
		# source tree — openwrt/dl and openwrt/.ccache — so $SRC already exists
		# and is not empty.  `git clone` refuses that destination outright:
		#
		#   fatal: destination path '.../openwrt' already exists and is not an
		#   empty directory.
		#
		# which is why the very first CI build worked and every later one failed:
		# only the first had no cache to restore.  Merging keeps the caches.
		staging="${SRC}.clone.$$"
		rm -rf "$staging"
		git_clone_retry "$REPO_URL" "$REPO_BRANCH" "$staging" ||
			die "Unable to clone ${REPO_URL}"

		mkdir -p "$SRC"
		(cd "$staging" && tar -cf - .) | (cd "$SRC" && tar -xf -) ||
			die "Could not move the fresh checkout into ${SRC}"
		rm -rf "$staging"
	fi

	# An exact revision wins over the track: the caller already resolved it (and
	# keyed its caches on it), so re-resolving here could pick a different commit
	# and make BUILD-INFO, the cache keys and the tree disagree.
	if [ -n "${OPENWRT_REVISION}" ]; then
		REVISION_SOURCE=caller
		rev="${OPENWRT_REVISION}"
		log "Fetching revision ${rev} exactly as resolved by the caller"
		run_with_timeout "$GIT_TIMEOUT" git -C "$SRC" fetch --depth 1 origin "$rev" ||
			die "Cannot fetch revision ${rev}"
		git -C "$SRC" checkout -f FETCH_HEAD
	elif [ "${OPENWRT_TRACK}" = "pinned" ]; then
		REVISION_SOURCE=pinned
		rev="${OPENWRT_PINNED_REVISION}"
		log "Fetching pinned revision ${rev}"
		run_with_timeout "$GIT_TIMEOUT" git -C "$SRC" fetch --depth 1 origin "$rev" ||
			die "Cannot fetch pinned revision ${rev}"
		git -C "$SRC" checkout -f FETCH_HEAD
	else
		REVISION_SOURCE=latest
		log "Updating ${REPO_BRANCH} to the current upstream head"
		run_with_timeout "$GIT_TIMEOUT" git -C "$SRC" fetch --depth 1 origin "$REPO_BRANCH" ||
			die "Cannot fetch ${REPO_BRANCH}"
		git -C "$SRC" checkout -f FETCH_HEAD
	fi

	# A previous run may have applied tree patches; restore tracked files so
	# patch application stays deterministic.  Deliberately NOT `git clean`:
	# feeds/, package/, dl/, build_dir/, staging_dir/ and bin/ must survive to
	# keep incremental builds and ccache useful.
	git -C "$SRC" reset --hard HEAD >/dev/null 2>&1 || true

	local head
	head="$(git -C "$SRC" rev-parse HEAD)"
	log "Source at $(git -C "$SRC" log --oneline -1)"
	printf '%s\n' "$head" >"${ROOT_DIR}/.upstream-revision"

	local desc
	desc="$(git -C "$SRC" describe --tags --always 2>/dev/null || echo "$head")"
	printf '%s\n' "$desc" >"${ROOT_DIR}/.upstream-describe"
}

write_feeds_conf() {
	# The base feeds are always present.  The qmodem feed is *conditional*:
	# luci-app-mt5700m hard-depends on ubus-at-daemon and sms-tool_q, and those
	# two packages exist only there.  QModem is a whole competing modem stack
	# (its own drivers and its own LuCI panel), so it must not be dragged into a
	# wwand build — and on the wwand path nothing needs it.
	{
		cat "${ROOT_DIR}/feeds.conf.default"
		if is_true "$ENABLE_MT5700M"; then
			printf '\n# Added because ENABLE_MT5700M=true. luci-app-mt5700m hard-depends on\n'
			printf '# ubus-at-daemon and sms-tool_q, which are only packaged here.\n'
			printf 'src-git qmodem %s;%s\n' "$QMODEM_REPO_URL" "$QMODEM_REPO_BRANCH"
		fi
	} >"$SRC/feeds.conf.default"
}

# `feeds install` symlinks packages into package/feeds/<feed>/ but never removes
# links for a feed that is no longer configured, so a tree that once built the
# mt5700m stack would keep offering all of QModem on a later wwand build.  Drop
# those links so the configured feed set is the only thing in the tree.  Only
# symlinks live under package/feeds, so this cannot delete a checkout.
prune_stale_feeds() {
	local dir name entry fname configured

	[ -d "${SRC}/package/feeds" ] || return 0

	shopt -s nullglob
	for dir in "${SRC}/package/feeds"/*/; do
		name="$(basename "$dir")"
		configured=false
		while read -r entry fname _; do
			case "$entry" in
				src-git | src-link | src-svn | src-hg)
					[ "$fname" = "$name" ] && configured=true
					;;
			esac
		done <"$SRC/feeds.conf.default"

		if [ "$configured" = false ]; then
			log "Removing package links for the now-unconfigured feed ${name}"
			rm -rf "$dir"
		fi
	done
	shopt -u nullglob
}

# A feed named in feeds.conf.default but absent from feeds/ means the feed set
# changed since the last update (e.g. qmodem was just switched on).  Skipping the
# update then would make `feeds install` fail with a confusing error.
feed_tree_is_complete() {
	local entry name
	while read -r entry name _; do
		case "$entry" in
			src-git | src-link | src-svn | src-hg)
				[ -d "${SRC}/feeds/${name}" ] || return 1
				;;
		esac
	done <"$SRC/feeds.conf.default"
	return 0
}

prepare_feeds() {
	cd "$SRC"

	# `feeds install -a` calls `make prepare-tmpinfo` internally, and that make
	# target needs the host prerequisite gate — a stage that compiles nothing.
	# Satisfy it here when the caller only asked for configuration, so a
	# lightweight host does not have to install a full compiler just to learn
	# which packages exist.  A real build still goes through the real gate.
	prepare_config_stage

	write_feeds_conf
	prune_stale_feeds

	if is_true "$SKIP_FEEDS_UPDATE" && feed_tree_is_complete; then
		log "Skipping feeds update (--skip-feeds-update)"
	else
		if is_true "$SKIP_FEEDS_UPDATE"; then
			warn "--skip-feeds-update was requested, but a configured feed has no local checkout; updating anyway"
		else
			log "Updating feeds"
		fi
		run_with_timeout "$FEEDS_TIMEOUT" ./scripts/feeds update -a ||
			die "feeds update failed — refusing to build a firmware with missing packages"
	fi

	log "Installing feeds"
	run_with_timeout "$FEEDS_TIMEOUT" ./scripts/feeds install -a ||
		die "feeds install failed"

	verify_package_index
	verify_wwand_feed

	# Cheap, and the only way an artifact can say which package set it shipped:
	# feeds.conf.default pins branches, not commits.  See record_feed_revisions.
	record_feed_revisions
}

# Fail loudly when `feeds install` ran without a package database.
#
# `./scripts/feeds install -a` shells out to `make prepare-tmpinfo`, and when
# that fails it does NOT stop.  Measured on a host missing one prerequisite
# (python3-distutils, 2026-11-23): the log carried
#
#   gmake: *** [.../include/toplevel.mk:106: prepare-tmpinfo] Error 2
#   Cannot open './tmp/.packageinfo': No such file or directory
#
# then sixteen thousand
#
#   Installing package 'acl' from packages
#   WARNING: No feed for package 'libc' found
#
# lines — one per dependency it could not resolve — and finished with exit 0.
# The tree looked installed while every package had lost its dependency
# information, so defconfig afterwards silently produced a different image.  The
# index is the thing install depends on, so assert it exists and looks like a
# whole tree rather than a fragment.
verify_package_index() {
	local info="${SRC}/tmp/.packageinfo" count

	if [ ! -s "$info" ]; then
		die "${info} was not generated: 'make prereq' failed in ${SRC} (look for 'Prerequisite check failed' above), or a configured feed is broken. Fix the host dependency, then re-run — installing feeds without a package database drops every dependency without an error."
	fi

	count="$(grep -c '^Package: ' "$info" 2>/dev/null || true)"
	case "$count" in '' | *[!0-9]*) count=0 ;; esac
	[ "$count" -gt 100 ] ||
		die "${info} lists only ${count} packages; the feed index is a fragment, which happens when 'make prepare-tmpinfo' failed but 'feeds install' carried on. Check 'make prereq' in ${SRC}."

	log "Package index: ${count} packages"
	return 0
}

# The ddimension feed is not one directory per package: `wwand/Makefile` alone
# defines wwand plus its qmi/mbim/ncm/mhi/esim/datapath subpackages.  So check
# the package *definitions* where they actually live, and only look for a
# directory for the two LuCI packages that really are separate.
verify_wwand_feed() {
	local feed="${SRC}/feeds/wwand" mk pkg

	if [ ! -d "$feed" ]; then
		warn "wwand feed is not present — ENABLE_WWAND will fail its package check"
		return 0
	fi

	mk="${feed}/wwand/Makefile"
	if [ ! -f "$mk" ]; then
		warn "wwand feed has no wwand/Makefile"
		return 0
	fi

	for pkg in wwand wwand-qmi wwand-ncm wwand-mbim wwand-mhi; do
		grep -q "^define Package/${pkg}\$" "$mk" ||
			warn "wwand feed no longer defines the ${pkg} package"
	done

	for pkg in luci-app-wwand luci-proto-wwand; do
		[ -d "${feed}/${pkg}" ] || warn "wwand feed is missing ${pkg}"
	done

	return 0
}

# Record the HEAD of every feed next to the upstream revision.
#
# feeds.conf.default points at BRANCHES (`packages`, `luci`, `routing`,
# `telephony`, `video` → master; `wwand` → main), so the OpenWrt revision does
# not imply the package set: two builds of the same revision, a day apart, can
# ship different versions of the same package.  BUILD-INFO.txt used to record
# only openwrt_revision, which cannot be turned back into a build — it can only
# be approximated.  These SHAs make the artifact reproducible (`feeds.<name>.
# commit` in the checkouts) and make a "why is this package a different version
# than yesterday" question answerable from the artifact itself.
record_feed_revisions() {
	local out="${ROOT_DIR}/.feeds-revisions" dir name sha

	: >"$out"
	[ -d "${SRC}/feeds" ] || return 0

	# Two of the directories in feeds/ are NOT feeds, and `git -C` happily
	# answers for both of them:
	#
	#   feeds/base      symlink to ../package, created by include/toplevel.mk:108
	#   feeds/<n>.tmp   scratch dir the feed scan writes (scripts/feeds:102)
	#
	# Neither holds a repository of its own, so `git -C` walks UP to the
	# enclosing OpenWrt checkout and returns the tree we already record — and
	# because the loop matches `feeds/*/`, both got written out.  The artifact
	# then claimed
	#
	#   feed_base=fb742de8…      (that is openwrt_revision, not a feed)
	#   feed_luci.tmp=fb742de8…  (an empty scratch dir)
	#
	# which is exactly the kind of line that makes a BUILD-INFO.txt look
	# informative while answering nothing.  A directory with no `.git` of its
	# own is not a feed: skip it.  (`src-link` feeds have no git either, and
	# skipping them is right — they have no HEAD to record.)
	for dir in "${SRC}"/feeds/*/; do
		name="$(basename "$dir")"
		[ -e "${dir}.git" ] || continue
		sha="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
		[ -n "$sha" ] || continue
		printf '%s=%s\n' "$name" "$sha" >>"$out"
	done

	[ -s "$out" ] && log "Feed revisions: $(tr '\n' ' ' <"$out")"
	return 0
}

# Give every source file an mtime derived from its own content.
#
# OpenWrt decides whether a package needs rebuilding from a hash of each source
# file's PATH AND MTIME — include/depends.mk:14 is
#
#   find_md5 = find ... -printf "%p%T@\n" | sort | $(MKHASH) md5
#
# and that hash ends up in the stamp FILENAME:
#
#   build_dir/target-*/acl-2.3.2/.prepared_207a5f72c3f1e3ec911e99787f4e10bd_6664...
#
# A fresh `git clone` stamps every file with the checkout time, so an identical
# tree hashes differently on every clone, no cached stamp name ever matches, and
# `make` rebuilds all 475 packages.  Measured directly: touching a package
# directory moved its hash from 713e06ce... to 8f65ac22..., and no stamp with the
# new name existed.  This is why caching the build tree has never helped —
# including the toolchain cache, which was 996 MB of dead weight.
#
# Deriving the mtime from the content fixes both directions: identical content
# gives an identical mtime so the cached stamp is found, and changed content
# gives a different mtime so the package rebuilds.  Verified on a throwaway
# package: stable across re-clones, different when a byte changes, and the
# original hash returns when the byte is changed back.
#
# The timestamp is mapped into 2000-2019 so it stays behind the stamps the build
# writes, rather than landing in the future where it would look newer than
# everything.
#
# The hash is converted with pure POSIX arithmetic and the subprocess is BASH,
# not sh, and both of those are load-bearing.
#
# `$((16#$h))` is a bash-ism that dash rejects — `arithmetic expression:
# expecting EOF: " 946684800 + 16#cc85f855 % 630720000 "` — and it fails once
# per file, so the whole normalisation silently did nothing.  Debian/Ubuntu's
# /bin/sh is dash, so this never reproduced on a machine whose sh is bash, but
# every CI run printed it and every source file kept its checkout mtime.  Since
# OpenWrt's package stamp is a hash of path AND mtime, that alone was enough to
# make the restored build cache useless even when its bytes were intact.
#
# THE WHOLE POINT of this function is that the mtime is a pure function of the
# content, so it must not depend on a shell whose arithmetic syntax varies.
normalize_source_mtimes() {
	[ -d "$SRC" ] || return 0

	local scope=(
		-not -path '*/.git/*'
		-not -path "${SRC}/build_dir/*"
		-not -path "${SRC}/staging_dir/*"
		-not -path "${SRC}/bin/*"
		-not -path "${SRC}/tmp/*"
		-not -path "${SRC}/dl/*"
	)

	local list count

	# One tree walk, not two: the list is written once and both the count and
	# the hashing pass read it back.  The old form walked the whole tree for
	# `wc -l` and then again for the hashing pass.
	list="$(mktemp "${TMPDIR:-/tmp}/h5000m-mtimes.XXXXXX" 2>/dev/null)" || return 0
	find "$SRC" -type f "${scope[@]}" -print0 2>/dev/null >"$list"
	count="$(tr -cd '\000' <"$list" | wc -c)"
	if [ "$count" -eq 0 ]; then
		rm -f "$list"
		return 0
	fi

	log "Normalizing mtimes of ${count} source files (content-derived, for cache reuse)"
	# sha1sum once per 64 files, not once per file.  A full tree is ~10^5
	# files, so the old per-file call was ~10^5 process spawns — minutes of
	# pure fork overhead on a CI runner, every single build.  `sha1sum f1 ..
	# f64` prints one line per file, and the line count tells us whether the
	# output is parseable; a filename with a newline or a backslash makes
	# sha1sum escape or wrap it, and that batch falls back to one file per
	# call rather than touching the wrong path.
	xargs -0 -r -P "$(nproc 2>/dev/null || echo 4)" -n 64 bash -c '
		apply_mtime() {
			local h="$1" f="$2" n=0 i=0 c d

			# 8 hex digits as an unsigned value: 16# is bash-only, so fold
			# the nibbles explicitly.
			while [ "$i" -lt 8 ]; do
				c=${h:$i:1}
				case "$c" in
					[0-9]) d=$c ;;
					a|A) d=10 ;; b|B) d=11 ;; c|C) d=12 ;; d|D) d=13 ;;
					e|E) d=14 ;; f|F) d=15 ;;
					*) return 0 ;;
				esac
				n=$(( n * 16 + d ))
				i=$(( i + 1 ))
			done
			# 2000-01-01 + (hash mod 20 years), always in the past.
			touch -d "@$(( 946684800 + n % 630720000 ))" "$f" 2>/dev/null || true
		}

		out=$(sha1sum -- "$@" 2>/dev/null) || exit 0
		lines=$(printf "%s\n" "$out" | wc -l)
		if [ "$lines" -eq "$#" ]; then
			# sha1sum keeps the argument order, so line i belongs to argument
			# i — the path is taken from "$@", not from the output line.
			# Parsing the path back out of the line is what made this silently
			# do nothing on MSYS: there sha1sum marks binary input as
			# `hash *file` instead of `hash  file`, so a "strip the first two
			# spaces" split produced a path that does not exist and every
			# touch failed while the loop reported success.
			args=("$@")
			i=0
			while IFS= read -r line; do
				h=${line%% *}
				h=${h#\\}
				apply_mtime "$h" "${args[$i]}"
				i=$(( i + 1 ))
			done <<<"$out"
			exit 0
		fi

		for f do
			h=$(sha1sum -- "$f" 2>/dev/null | cut -c1-8)
			[ -n "$h" ] && apply_mtime "$h" "$f"
		done
	' _ <"$list" || warn "Some source mtimes could not be normalized"

	rm -f "$list"
	return 0
}

# Install a fixed apk signing key, if one was handed to us.
#
# OpenWrt signs the package index with $(TOPDIR)/private-key.pem and installs the
# matching public key at /etc/apk/keys/public-key.pem in the image.  Left alone,
# every build generates a FRESH pair, and that breaks the published repository:
# the index on GitHub Pages is overwritten by each build and signed with that
# build's key, so a device flashed from an earlier build sees
#
#   WARNING: updating <url>: UNTRUSTED signature
#
# with the packages then unavailable.  Reproduced against the live Pages index
# with the firmware's own apk.
#
# Given one key for every build, the public key ships in every image and matches
# the index, so any device trusts any build's repository.
install_signing_key() {
	local src="${H5000M_SIGNING_KEY_FILE:-}"

	[ -n "$src" ] || return 0
	[ -f "$src" ] || {
		warn "H5000M_SIGNING_KEY_FILE=${src} does not exist; signing with a per-build key"
		return 0
	}

	cp -f "$src" "${SRC}/private-key.pem"
	chmod 0600 "${SRC}/private-key.pem"
	# `pkey`, not `ec`: the stored secret's type is never assumed — pkey handles
	# EC, RSA and Ed25519 alike — so replacing the key material with a different
	# type cannot silently degrade into "Could not derive the public key", where
	# the index is signed but no device ever gets the matching public key.
	if openssl pkey -in "${SRC}/private-key.pem" -pubout -out "${SRC}/public-key.pem" 2>/dev/null; then
		log "Installed the fixed apk signing key (public key derived and shipped in the image)"
	else
		warn "Could not derive the public key; the image would not trust the index"
	fi
	return 0
}

# Restore the cached build tree, if the CI fetched one from GitHub Packages.
#
# This is the part that actually saves hours: build_dir/target-* holds one build
# directory per package along with the .built stamps, so packages whose sources
# did not change are simply not rebuilt.  It only works because
# normalize_source_mtimes runs too — see the note there.
seed_cached_build_state() {
	local archive="${BUILD_CACHE_ARCHIVE:-}"

	[ -n "$archive" ] || return 0

	# If the exact path is missing, look around before giving up.  A cache that
	# is downloaded and then silently unused is the worst outcome: it costs the
	# transfer and saves nothing.  This is how the oras title bug above went
	# unnoticed for a whole run.
	if [ ! -f "$archive" ]; then
		local found
		found="$(find "$(dirname "$archive")" "$(dirname "$(dirname "$archive")")" \
			-name "$(basename "$archive")" -type f 2>/dev/null | head -1)"
		if [ -n "$found" ]; then
			warn "Build cache was not at ${archive}; using ${found}"
			archive="$found"
		else
			log "No cached build state at ${archive}"
			return 0
		fi
	fi

	log "Seeding build state from cache ($(du -h "$archive" | cut -f1))"

	# Test the compressed stream before spending minutes unpacking it into the
	# tree.  A truncated archive fails with "premature end" part-way through,
	# which leaves a half-populated build_dir behind and makes the real cause
	# hard to see.  CI has already scanned a 9–15 GB archive twice (sha256 and
	# zstd -t); BUILD_CACHE_VERIFIED=true lets it skip this third full read.  A
	# local caller, or a CI restore that was absent/rejected, still checks here.
	if [ "${BUILD_CACHE_VERIFIED:-false}" = "true" ]; then
		log "Build cache integrity was already verified by the caller; skipping duplicate zstd scan"
	elif command -v zstd >/dev/null 2>&1; then
		if ! zstd -t "$archive" >/dev/null 2>&1; then
			warn "Cached build state at ${archive} is truncated or corrupt (zstd -t failed); ignoring it"
			return 0
		fi
	fi

	mkdir -p "${SRC}"
	if tar -I zstd -xf "$archive" -C "${SRC}"; then
		log "Build cache applied; unchanged packages should be skipped"
		# Hand the archive's disk back before the build needs it.
		#
		# The archive grew to 24.8 GB (measured: 24,824,387,899 bytes on the
		# 2026-11-17 v1.3.0 build).  Unpacking it left BOTH the archive and the
		# expanded tree on the runner, and the two cache saves after the build
		# then died with
		#
		#   /usr/bin/tar: cache.tzst: Wrote only 4096 of 10240 bytes
		#   /usr/bin/tar: Child returned status 70
		#   ##[warning]Failed to save: "/usr/bin/tar" failed ... exit code 2
		#
		# which reads like a cache-action bug and is really a full disk.  The
		# archive is disposable once unpacked: CI recreates it in the Save step,
		# and the workflow's own sha256/zstd checks have already run against it.
		#
		# Opt-in, because a LOCAL caller may be reusing a hand-made archive and
		# deleting someone's file is not this script's business.
		if is_true "${BUILD_CACHE_ARCHIVE_DISPOSABLE:-false}"; then
			local freed
			freed="$(du -h "$archive" 2>/dev/null | cut -f1)"
			rm -f "$archive"
			log "Removed the restored build cache archive (${freed}) to leave room for the save steps"
			log "Disk available now: $(df -BG --output=avail / 2>/dev/null | tail -1 | tr -d ' ' || echo '?')"
		fi
	else
		warn "Could not unpack the cached build state; everything will rebuild"
	fi
	return 0
}

# Restore a previously cached toolchain, if one was handed to us.
#
# The CI caches the toolchain because building it is the longest single phase.
# It arrives as an archive rather than as openwrt/staging_dir directly: caching
# that directory makes the cache restore create openwrt/ before anything else
# runs, and prepare_source's `git clone` then fails with "destination path
# already exists and is not an empty directory".  Extracting after the clone
# avoids that, and the archive is keyed on the upstream revision so a stale
# toolchain is never used.
seed_cached_toolchain() {
	local archive="${TOOLCHAIN_CACHE_ARCHIVE:-}"

	[ -n "$archive" ] || return 0
	[ -f "$archive" ] || {
		log "No cached toolchain at ${archive}"
		return 0
	}

	log "Seeding toolchain from cache ($(du -h "$archive" | cut -f1))"
	# Unpacked at the source root: the archive holds build_dir/toolchain-* as
	# well as staging_dir/*, and both are needed.  The stamps that make `make`
	# skip the toolchain live in build_dir, not in staging_dir.
	mkdir -p "${SRC}"
	if tar -I zstd -xf "$archive" -C "${SRC}" 2>/dev/null ||
		tar -xf "$archive" -C "${SRC}"; then
		log "Toolchain cache applied; the toolchain build should be skipped"
	else
		warn "Could not unpack the cached toolchain; building it from scratch"
	fi
	return 0
}

# --------------------------------------------------------------- patches -----
apply_patches() {
	local patch_file name paths applied=0

	shopt -s nullglob
	for patch_file in "${ROOT_DIR}"/patches/*.patch; do
		name="$(basename "$patch_file")"

		# A patch that only INSERTS lines is not idempotent under `git apply`:
		# the surrounding context still matches afterwards, so a second run
		# inserts a second copy of the block.  0001-h5000m-userspace-fan-control
		# has exactly that shape — applying it twice yields two
		# /delete-node/ blocks in the DTS, which dtc then rejects.
		#
		# The `--reverse --check` test below cannot catch this, so the real
		# protection is prepare_source's `git reset --hard`.  Rather than trust
		# that implicitly, assert it: refuse to apply a patch on top of a tree
		# where the files it touches are already modified.  feeds.conf.default
		# is deliberately excluded by scoping the test to the patch's own
		# paths, because prepare_feeds legitimately rewrites it before this
		# point.
		paths="$(git -C "$SRC" apply --numstat "$patch_file" 2>/dev/null | cut -f3-)"
		if [ -n "$paths" ] &&
			[ -n "$(git -C "$SRC" status --porcelain --untracked-files=no -- $paths)" ]; then
			die "${name} targets files that are already modified in ${SRC} — the tree was not reset; applying it would duplicate inserted blocks"
		fi

		if git -C "$SRC" apply --check "$patch_file" >/dev/null 2>&1; then
			git -C "$SRC" apply "$patch_file" || die "Failed to apply ${name}"
			log "Applied patch ${name}"
			applied=$((applied + 1))
		elif git -C "$SRC" apply --reverse --check "$patch_file" >/dev/null 2>&1; then
			log "Patch ${name} already applied"
		else
			die "Patch ${name} does not apply to $(git -C "$SRC" log --oneline -1) — upstream changed the files it touches; refresh that patch in patches/"
		fi
	done
	shopt -u nullglob

	if [ "$applied" -gt 0 ]; then
		log "Applied ${applied} tree patch(es)"
	fi
	return 0
}

# --------------------------------------------------------- version pins ------
# Pin sing-box to the version the LuCI front-ends can actually drive.
#
# sing-box 1.13.0 removed the legacy inbound fields.  HomeProxy still emits
# them on master and dev, and PassWall2 fails the same way, so the daemon dies
# with:
#
#   FATAL decode config ... inbounds[1]: legacy inbound fields are deprecated
#   in sing-box 1.11.0 and removed in 1.13.0
#
# 1.12.25 is the last release accepting them, and apk resolves dependencies to
# the HIGHEST version across every configured repository — so the pin also has
# to decide what gets installed (the package ships in the image; see the note
# in append_board_stack_config).
#
# This used to be patches/0003, a context patch.  A context patch bakes the
# CURRENT upstream version into its +/- lines, so the next routine upstream
# bump (1.14.0 -> 1.15.0) makes it fail to apply and the scheduled build dies
# at apply_patches — over a change whose entire point is to IGNORE what
# upstream decided.  Rewriting the lines directly cannot go stale that way: it
# pins whatever version is there, verifies the result, and dies loudly (not
# silently) if upstream ever stops packaging sing-box the normal way.
pin_sing_box() {
	local mk="${SRC}/feeds/packages/net/sing-box/Makefile"
	# 值来自 configs/pins.env —— 同一个数也被 scripts/verify-apk-repo.sh 和
	# build.yml 的发布池校验读到。
	local want_v="${SINGBOX_PIN_VERSION}"
	local want_h="${SINGBOX_PIN_HASH}"

	if [ ! -f "$mk" ]; then
		die "cannot pin sing-box: ${mk} does not exist — the packages feed layout changed; update pin_sing_box in scripts/local-build.sh"
	fi

	# Idempotent: a tree from a previous run (or an already-pinned checkout)
	# carries the pin, and `feeds update` on the next run restores upstream's
	# version, which this then pins again.
	if grep -q "^PKG_VERSION:=${want_v}$" "$mk" &&
		grep -q "^PKG_HASH:=${want_h}$" "$mk"; then
		log "sing-box already pinned to ${want_v}"
		return 0
	fi

	# Refuse to guess: if upstream stopped writing plain PKG_VERSION / PKG_HASH
	# lines (switched to a git proto, renamed the variables), a blind sed would
	# silently pin nothing and the front-ends would break on a device instead of
	# the build failing here.
	if ! grep -q '^PKG_VERSION:=' "$mk" || ! grep -q '^PKG_HASH:=' "$mk"; then
		die "cannot pin sing-box: ${mk} no longer has plain PKG_VERSION/PKG_HASH lines; re-check how upstream packages it and update pin_sing_box"
	fi

	sed -i \
		-e "s|^PKG_VERSION:=.*|PKG_VERSION:=${want_v}|" \
		-e "s|^PKG_HASH:=.*|PKG_HASH:=${want_h}|" \
		"$mk"
	# PKG_RELEASE, when present, is pinned as well: the repository gates
	# (verify-apk-repo.sh and the build.yml publish gate) assert the exact
	# `sing-box-<version>-r<release>` name, and upstream bumps PKG_RELEASE for
	# packaging changes that have nothing to do with our pin.
	grep -q '^PKG_RELEASE:=' "$mk" && sed -i "s|^PKG_RELEASE:=.*|PKG_RELEASE:=${SINGBOX_PIN_RELEASE}|" "$mk"

	if ! grep -q "^PKG_VERSION:=${want_v}$" "$mk" ||
		! grep -q "^PKG_HASH:=${want_h}$" "$mk"; then
		die "pinning sing-box in ${mk} did not take; refusing to build an unpinned sing-box"
	fi

	log "sing-box pinned to ${want_v} (the front-ends still emit removed legacy inbound fields)"
	return 0
}

# Pin the clash-rs core to a version that actually understands the config the
# front-end generates.
#
# Why this is needed: OpenWrt-nikki-rs is cloned from `main`, but its
# `clash-rs/Makefile` pins the prebuilt core to `v0.20.0-alpha` — upstream does
# not bump that pin when it adds a config field.  Measured: the feed's
# `mixin.uc` started emitting `ebpf.lan.proxy-src-macs` in commit 424abb38
# (2026-09-26), while the pinned core only learned that field in
# `v0.20.10-alpha`.  The two are version-independent, so a fresh clone of the
# feed generates a key the pinned binary has never heard of.
#
#     $ clash-rs -t -f config.yaml --strict-config
#     test failed: invalid config: unknown field(s) in config:
#         ebpf.?.lan.proxy-src-macs
#
# Note what does NOT happen: `nikki-rs.init` starts the core WITHOUT
# `--strict-config` (measured on the feed's main branch — the procd command is
# `exec $PROG -d $RUN_DIR`), and clash-rs silently ignores unknown fields by
# default.  So this does not crash.  It is worse in a quieter way: the user
# ticks "Proxy Client MACs" on the eBPF page, UCI stores it, a config with the
# key is generated, the core drops the key on the floor, and the MAC whitelist
# silently proxies every client instead of only the listed ones.  A security
# control that reports success while doing nothing is the failure mode this
# whole project treats as its worst.
#
# Fixing it by pinning the core rather than by patching the feed's `mixin.uc`
# is deliberate: the field list grows upstream, and a local patch would have to
# be re-synced on every such commit.  Pinning the core keeps the two halves in
# step by construction.
#
# 2026-10-22 upstream raised the stakes: commit 67ffca956 ("fix: always package
# the latest clash-rs release") moved the package from `nikki-rs/files/clash-rs/`
# to the repository root and made the feed's CI resolve the newest release at
# build time (`scripts/packaging/update-clash-rs.sh` recomputes every hash).  So
# the hash written in the feed's Makefile can change under us without a feed
# commit, and following it would make the same feed revision build a different
# core on different days.  An explicit pin is therefore the only way to keep a
# build reproducible; upgrading is a decision made here, not by the feed's
# release cadence.  The pin was moved forward to v0.20.23-alpha on 2026-10-24
# (v0.20.10-alpha -> 13 releases behind): field surface is unchanged between
# them (verified against `clash-lib/src/config/def.rs`), and the published
# minimal-* assets still carry the `ebpf` feature — v0.20.23's matrix sets
# `extra-features: "jemallocator,ebpf"` for every Linux target and builds the
# bytecode in a dedicated job, so this is not a feature downgrade.
#
# The rewrite is a plain text substitution with a post-check, following
# pin_sing_box.  It dies loudly rather than silently pinning nothing if upstream
# restructures the Makefile.
pin_clash_rs() {
	local mk="${SRC}/package/OpenWrt-nikki-rs/clash-rs/Makefile"
	local want_v="0.20.23_alpha"
	local want_url="https://github.com/CHKayanami/clash-rs/releases/download/v0.20.23-alpha/"

	# Only when the package is actually part of this build.  Every ENABLE_NIKKI
	# path that pulls the front-end also pulls the core, and
	# ENABLE_REPO_PACKAGES builds it into the repository, so those are exactly
	# the two conditions under which the Makefile exists.
	if ! is_true "$ENABLE_NIKKI" && ! is_true "$ENABLE_REPO_PACKAGES"; then
		return 0
	fi

	if [ ! -f "$mk" ]; then
		# Not fatal on its own: the clone is gated on ENABLE_REPO_PACKAGES /
		# ENABLE_NIKKI above, and a `warn` from clone_external already explains
		# a failed clone.  But if the core is required for the image, a missing
		# Makefile is a hard error.
		if is_true "$ENABLE_NIKKI"; then
			die "cannot pin clash-rs: ${mk} does not exist — Nikki-RS was enabled but the core did not clone; see the clone warnings above"
		fi
		warn "clash-rs Makefile not present; skipping the core pin"
		return 0
	fi

	# The upstream Makefile writes the hash as $(CLASH_HASH) and sets
	# PKG_HASH:=$(CLASH_HASH), with one `CLASH_HASH:=` line per architecture
	# inside ifneq blocks.  A blind `sed` on PKG_HASH would rewrite the
	# indirection and pin nothing, so the per-arch lines are what get replaced.
	if ! grep -q '^  CLASH_HASH:=' "$mk"; then
		die "cannot pin clash-rs: ${mk} no longer has per-arch CLASH_HASH lines; re-check how upstream downloads the core and update pin_clash_rs"
	fi

	# The tarball name carries no version (`clash-rs-minimal-<target>.tar.gz`),
	# so a stale copy of the OLD release sits in dl/ under the SAME filename.
	# OpenWrt's check_download_integrity adds a FORCE rule when the cached hash
	# differs from HASH, so the download stage replaces it — but only because
	# PKG_HASH changes here.  That is also why the hash has to be right: a
	# wrong-but-stable hash would keep the old binary and every check would pass.
	local aarch64_h="f5a6143dc46e29a4668d111f229a7eaf55c4348979817e05b7d2e1cb541eb199"
	local x86_64_h="50ba876081c35a2f3d4936ad370e64631c5a20a4e0c8af991bc310caaf8960b9"
	local armv7_h="938d196fb00edbfd9e5c9145334caf20f189b916bd873f07c7bd26da9a5f3213"
	local riscv64_h="0b3bf62f216b6503b7d5c6a322c1a072c8ee598c11f8218d7d09bc87bc91a6d3"
	local i686_h="c7e30586bb14e1816caa0011d4e2c74111c74dc9ea4a8b37cf7da458e9420153"

	# Replace the version, the release URL and every architecture hash.  Done
	# with awk rather than sed because the hash lines are indented and identical
	# in form, so a line-oriented rewrite keyed on the neighbouring CLASH_TARGET
	# is the only way to tell them apart.
	awk -v v="$want_v" -v url="$want_url" \
		-v ha="$aarch64_h" -v hx="$x86_64_h" -v hv="$armv7_h" \
		-v hr="$riscv64_h" -v hi="$i686_h" '
		/^PKG_VERSION:=/ { print "PKG_VERSION:=" v; next }
		/^PKG_SOURCE_URL:=/ { print "PKG_SOURCE_URL:=" url; next }
		/^  CLASH_TARGET:=/ { target=$0; sub(/^  CLASH_TARGET:=/, "", target); print; next }
		/^  CLASH_HASH:=/ {
			h = ""
			if (target == "aarch64-unknown-linux-musl") h = ha
			else if (target == "x86_64-unknown-linux-musl") h = hx
			else if (target == "armv7-unknown-linux-musleabihf") h = hv
			else if (target == "riscv64gc-unknown-linux-musl") h = hr
			else if (target == "i686-unknown-linux-musl") h = hi
			if (h == "") {
				print "  CLASH_HASH:=" substr($0, index($0, ":=") + 2)
			} else {
				print "  CLASH_HASH:=" h
			}
			next
		}
		{ print }
	' "$mk" >"${mk}.pinned" && mv "${mk}.pinned" "$mk"

	if ! grep -q "^PKG_VERSION:=${want_v}$" "$mk" ||
		! grep -q "^PKG_SOURCE_URL:=${want_url}$" "$mk"; then
		die "pinning clash-rs in ${mk} did not take; refusing to build an unpinned core"
	fi

	# Verify what was actually rewritten.  The check is deliberately "every
	# known arch that appears in the file now carries the new hash", NOT "all
	# five arches must appear": upstream may drop or add an architecture at any
	# time, and failing the build over an arch this target does not use would
	# be a false alarm.  What must never pass silently is a known arch left
	# holding the OLD hash, because that is a stale core with a green build.
	local arch got want pinned=0 unpinned=""
	for arch in \
		"aarch64-unknown-linux-musl:${aarch64_h}" \
		"x86_64-unknown-linux-musl:${x86_64_h}" \
		"armv7-unknown-linux-musleabihf:${armv7_h}" \
		"riscv64gc-unknown-linux-musl:${riscv64_h}" \
		"i686-unknown-linux-musl:${i686_h}"; do
		want="${arch##*:}"
		got="$(awk -v t="${arch%%:*}" '
			/^  CLASH_TARGET:=/ { cur = $0; sub(/^  CLASH_TARGET:=/, "", cur) }
			/^  CLASH_HASH:=/ && cur == t { sub(/^  CLASH_HASH:=/, ""); print; exit }
		' "$mk")"
		# Absent from the file: upstream does not build it, nothing to check.
		[ -n "$got" ] || continue
		if [ "$got" = "$want" ]; then
			pinned=$((pinned + 1))
		else
			unpinned="${unpinned} ${arch%%:*}"
		fi
	done

	[ -z "$unpinned" ] ||
		die "clash-rs hash was not pinned for:${unpinned} — those blocks kept the old hash, which would silently ship the old core"
	# At least one has to have matched, or the awk rewrite was a no-op and the
	# version/URL assertions above passed for some other reason.
	[ "$pinned" -gt 0 ] ||
		die "clash-rs pin matched no architecture block in ${mk}; the Makefile layout changed and pin_clash_rs needs updating"

	log "clash-rs pinned to ${want_v} (the feed's Makefile still says v0.20.0-alpha and its CI now chases the newest release at build time; this pin, not the feed, decides which core the image gets)"
	return 0
}

# Insert `new` after the first line containing `anchor`, exactly once.  A file
# that already carries `new` is left alone, so a re-run over an already-patched
# tree is not an error.  Dies if the anchor is gone: a rewrite that quietly
# stops matching is the failure this project treats as its worst, because the
# build stays green and ships a default that no longer protects anything.
insert_after_anchor() {
	local file="$1" anchor="$2" new="$3"

	if grep -qF -- "$new" "$file"; then
		return 0
	fi
	grep -qF -- "$anchor" "$file" ||
		die "cannot patch $(basename "$file"): anchor not found: ${anchor}"

	awk -v a="$anchor" -v n="$new" '
		{ print }
		!done && index($0, a) > 0 { print n; done = 1 }
	' "$file" >"${file}.ebpf-patched" ||
		die "cannot patch $(basename "$file"): awk failed"

	mv -f "${file}.ebpf-patched" "$file"

	grep -qF -- "$new" "$file" ||
		die "patching $(basename "$file") did not take effect (wanted: ${new})"
	return 0
}

# The same for the `o.default = [ ... ];` array in the LuCI view, inserting
# BEFORE the anchor.  That file has four `o.default =` assignments and the
# single-line ones close on their own line, so the text has to be scoped to the
# multi-line array: a file-wide insert on `'224.0.0.0/4',` would also hit the
# section-creation list, which already has the entry this is meant to add.
insert_in_default_block() {
	local file="$1" anchor="$2" new="$3" block

	block="$(awk '/o\.default = \[/,/\];/' "$file")"
	printf '%s\n' "$block" | grep -qF -- "$new" && return 0
	printf '%s\n' "$block" | grep -qF -- "$anchor" ||
		die "cannot patch $(basename "$file"): the bypass_dst_ips default block no longer contains ${anchor}"

	awk -v a="$anchor" -v n="$new" '
		/o\.default = \[/,/\];/ {
			if (!done && index($0, a) > 0) { print n; done = 1 }
		}
		{ print }
	' "$file" >"${file}.ebpf-patched" ||
		die "cannot patch $(basename "$file"): awk failed"

	mv -f "${file}.ebpf-patched" "$file"

	block="$(awk '/o\.default = \[/,/\];/' "$file")"
	printf '%s\n' "$block" | grep -qF -- "$new" ||
		die "patching $(basename "$file") did not take effect (wanted: ${new})"
	return 0
}

# The eBPF bypass list has to name the router's own networks, and on the IPv6
# side upstream's default does not.
#
# The list decides one thing: which destinations the kernel hook must NOT take
# over, because they belong to the router itself.  Traffic addressed to the
# router has to be delivered locally — that is the difference between a LAN
# client's DNS query being answered by dnsmasq and being swallowed by the
# datapath.  Upstream ships 192.168.0.0/16 for IPv4 and, for IPv6, only
# ::1/128 (loopback), fe80::/10 (link-local) and ff00::/8 (multicast).
#
# This firmware always has an IPv6 LAN — base-files' config_generate sets
# `ula_prefix 'auto'` and 12_network-generate-ula derives fdXX:XXXX:XXXX::/48
# from it, so odhcpd advertises a ULA as the resolver address — and `fc00::/7`
# is the whole ULA range, which is never a public destination.  With no entry
# covering it, eBPF mode captures every IPv6 packet addressed to the router
# while the IPv4 equivalent is bypassed: IPv6 name resolution fails, IPv4 does
# not.  Reported on a real device as "开启 eBPF 后 IPv6 解析不对".
#
# Three copies of that default exist and all three are patched, so a fresh
# install, a migrated section and the LuCI page agree:
#   nikki-rs/files/nikki-rs.conf             the config a fresh install gets
#   nikki-rs/files/uci-defaults/migrate.sh   the eBPF section created on upgrade
#   luci-app-nikki-rs/.../ebpf.js            the page's own default for the field
#
# The page's copy had also drifted on IPv4: it was missing 192.168.0.0/16, which
# the other two carry.  A user who clears the field and saves would get a list
# without the IPv4 LAN in it, and docs/engineering.md's "连管理页面都进不去" is
# then one save away.
#
# What this does NOT do is pin the LAN's real prefix: that differs per device and
# is derived at boot by local-packages/luci-app-h5000m-accel (see its
# apply_ebpf_bypass_ips).  These are the static defaults that hold before the
# applier has ever run.
patch_nikki_ebpf_bypass_defaults() {
	local dir="${SRC}/package/OpenWrt-nikki-rs"
	local conf="${dir}/nikki-rs/files/nikki-rs.conf"
	local mig="${dir}/nikki-rs/files/uci-defaults/migrate.sh"
	local js="${dir}/luci-app-nikki-rs/htdocs/luci-static/resources/view/nikki-rs/ebpf.js"
	local f

	# Same condition as clone_for_repo_or_image: the tree only exists when the
	# package is cloned into the image or into the repository.
	if ! is_true "$ENABLE_REPO_PACKAGES" && ! is_true "$ENABLE_NIKKI"; then
		return 0
	fi

	for f in "$conf" "$mig" "$js"; do
		[ -f "$f" ] && continue
		if is_true "$ENABLE_NIKKI"; then
			die "cannot patch the eBPF IPv6 bypass defaults: ${f} does not exist — Nikki-RS was enabled but the package did not clone; see the clone warnings above"
		fi
		warn "Nikki-RS file ${f} is missing; skipping the eBPF bypass default patch"
		return 0
	done

	insert_after_anchor "$conf" \
		"list bypass_dst_ips 'fe80::/10'" \
		"	list bypass_dst_ips 'fc00::/7'"
	insert_after_anchor "$mig" \
		"uci add_list nikki-rs.ebpf.bypass_dst_ips='fe80::/10'" \
		"	uci add_list nikki-rs.ebpf.bypass_dst_ips='fc00::/7'"

	insert_in_default_block "$js" "'224.0.0.0/4'," "            '192.168.0.0/16',"
	insert_in_default_block "$js" "'ff00::/8'" "            'fc00::/7',"

	log "eBPF bypass defaults: fc00::/7 added to the shipped config and the migration, 192.168.0.0/16 restored to the page default"
	return 0
}

# --------------------------------------------------------------- staging -----
stage_directory() {
	local from="$1" to="$2"

	mkdir -p "$to"
	if command -v rsync >/dev/null 2>&1; then
		rsync -a --delete-after --exclude '.git' "${from}/" "${to}/"
	else
		rm -rf "$to"
		mkdir -p "$to"
		cp -a "${from}/." "$to/"
		rm -rf "${to}/.git"
	fi
}

install_local_packages() {
	local pkg

	shopt -s nullglob
	for pkg in "${ROOT_DIR}"/local-packages/*/; do
		local name
		name="$(basename "$pkg")"
		log "Staging local package ${name}"
		stage_directory "$pkg" "${SRC}/package/${name}"
	done
	shopt -u nullglob

	write_h5000m_runtime_config
}

# Two files the firmware needs at runtime, generated from build inputs rather
# than committed as constants:
#
#   /etc/h5000m-defaults.conf       the first-boot SSID/key/country and the
#                                   hardware-offload switches
#   /etc/apk/repositories.d/50-h5000m.list
#                                   this project's own apk repository, so the
#                                   service packages (=m) and every kmod can be
#                                   installed on the running router
#
# They are written into the staged package's files/ tree, which is what the
# OpenWrt build copies into the image.  Doing it here keeps the package itself
# free of machine-specific values and keeps a stale file from a previous build
# out of the image — the tree is re-staged from local-packages/ on every run.
write_h5000m_runtime_config() {
	local pkg_dir="${SRC}/package/h5000m-integration"
	local repo_dir="${pkg_dir}/files/etc/apk/repositories.d"
	local conf="${pkg_dir}/files/etc/h5000m-defaults.conf"

	[ -d "$pkg_dir" ] || return 0

	mkdir -p "$repo_dir"

	# The values below land inside single quotes in a shell file that
	# h5000m-firstboot sources on the device.  A value containing a single
	# quote or a newline would produce a syntactically broken file — and dash
	# exits when a sourced file has a syntax error, which would kill the
	# first-boot script and leave the radios unconfigured on every boot, with
	# nothing in the logs but a one-line parse error.  Refuse to build instead.
	local var val
	for var in H5000M_WIFI_SSID H5000M_WIFI_KEY H5000M_WIFI_COUNTRY \
		H5000M_WIFI_ENCRYPTION H5000M_WIFI_CHANNEL_2G H5000M_WIFI_CHANNEL_5G \
		H5000M_WIFI_HTMODE_2G H5000M_WIFI_HTMODE_5G \
		H5000M_FLOW_OFFLOAD H5000M_FLOW_OFFLOAD_HW; do
		val="${!var}"
		case "$val" in
			*"'"*) die "${var} contains a single quote — /etc/h5000m-defaults.conf would not be valid shell. Change the value and rebuild." ;;
		esac
		if [[ "$val" == *$'\n'* ]]; then
			die "${var} contains a newline — /etc/h5000m-defaults.conf would not be valid shell. Change the value and rebuild."
		fi
	done

	cat >"$conf" <<EOF
# Generated by scripts/local-build.sh — do not edit; edit the build instead.
H5000M_WIFI_SSID='${H5000M_WIFI_SSID}'
H5000M_WIFI_KEY='${H5000M_WIFI_KEY}'
H5000M_WIFI_COUNTRY='${H5000M_WIFI_COUNTRY}'
H5000M_WIFI_ENCRYPTION='${H5000M_WIFI_ENCRYPTION}'
H5000M_WIFI_CHANNEL_2G='${H5000M_WIFI_CHANNEL_2G}'
H5000M_WIFI_CHANNEL_5G='${H5000M_WIFI_CHANNEL_5G}'
H5000M_WIFI_HTMODE_2G='${H5000M_WIFI_HTMODE_2G}'
H5000M_WIFI_HTMODE_5G='${H5000M_WIFI_HTMODE_5G}'
H5000M_FLOW_OFFLOAD='${H5000M_FLOW_OFFLOAD}'
H5000M_FLOW_OFFLOAD_HW='${H5000M_FLOW_OFFLOAD_HW}'
EOF

	# Root-only: this file carries the WiFi key in clear text, and the package
	# install copies modes verbatim.
	chmod 0600 "$conf"

	# The stock distfeeds.list points every entry at downloads.openwrt.org, and
	# those kmods carry a DIFFERENT vermagic from this image, so `apk add` of
	# anything with a kmod dependency fails there.  customfeeds.list is the
	# file OpenWrt reserves for additions and explicitly survives sysupgrade.
	if [ -n "${H5000M_APK_REPO_URL:-}" ]; then
		{
			printf '# This project'"'"'s own apk repository: every package from the same\n'
			printf '# build as this firmware, so the kmods match this kernel ABI.\n'
			printf '# The repository is the apk-repo/ artifact; serve that directory\n'
			printf '# over HTTP(S) and point H5000M_APK_REPO_URL at it.\n'
			printf '%s/packages.adb\n' "${H5000M_APK_REPO_URL%/}"
		} >"${repo_dir}/50-h5000m.list"
		log "Firmware apk source: ${H5000M_APK_REPO_URL%/}/packages.adb"
	else
		# No URL configured.  Remove any file a previous run left behind rather
		# than ship entries pointing at a host that does not exist.
		rm -f "${repo_dir}/50-h5000m.list"
		log "Firmware apk source: none configured (set H5000M_APK_REPO_URL to add one)"
	fi

	return 0
}

# clone_external <name> <url> <branch> — pull a third-party package tree into
# package/ the same way the previous harness did.  These projects are not in
# the official feeds and are the user's own risk; they are all opt-in.
clone_external() {
	# Split across two statements on purpose: `local a="$1" b="${a}"` expands
	# every argument before assigning any of them, so `b` would see an unbound
	# `a` under `set -u`.
	local name="$1" url="$2" branch="${3:-main}"
	local dest="${SRC}/package/${name}"

	# Every tree in package/ that came from a third party rather than an official
	# feed is recorded here, because that is exactly the set whose
	# PKG_MIRROR_HASH cannot be trusted: those hashes are generated by the other
	# project's own build, which uses a different tar and xz and therefore
	# produces a different tarball.  fix_mirror_hashes reads this list.
	#
	# Recording it at the single clone funnel instead of keeping a hand-written
	# list means a tree added later is covered automatically.  The hand-written
	# version had already drifted: it named only package/luci-app-ssr-plus, and
	# it ran before that directory was cloned at all.
	CLONED_PACKAGE_DIRS+=("$dest")

	if [ -d "${dest}/.git" ]; then
		log "Updating external package ${name}"
		if run_with_timeout "$GIT_TIMEOUT" git -C "$dest" fetch --depth 1 origin "$branch" &&
			git -C "$dest" checkout -f FETCH_HEAD; then
			return 0
		fi
		# A usable checkout already exists; a transient fetch failure should not
		# kill the build.
		warn "Could not update ${name}; keeping the existing checkout"
		return 0
	fi

	log "Cloning external package ${name} (${branch})"
	if ! git_clone_retry "$url" "$branch" "$dest"; then
		warn "Could not clone ${name} from ${url}"
		return 1
	fi
	return 0
}

# The three H5000M board plugins are maintained outside any feed, so they are
# cloned into package/ like the previous harness cloned luci-app-Airpifanctrl
# and luci-app-turboacc-mtk.  They are required packages: if the clone fails the
# build stops rather than shipping an image with no fan control or no egress
# arbitration.
install_board_plugins() {
	local failed=0

	if is_true "$ENABLE_FANCONTROL"; then
		clone_external luci-app-h5000m-fancontrol \
			https://github.com/FAN789/luci-app-h5000m-fancontrol.git main ||
			failed=1
	fi

	if is_true "$ENABLE_NETMODE"; then
		clone_external luci-app-h5000m-netmode \
			https://github.com/FAN789/luci-app-h5000m-netmode.git main ||
			failed=1
	fi

	if is_true "$ENABLE_EASYMESH"; then
		# Only this one directory is wanted out of coolsnowwolf/luci.
		clone_only_paths luci-easymesh \
			https://github.com/coolsnowwolf/luci.git master \
			applications/luci-app-easymesh ||
			failed=1
	fi

	if is_true "$ENABLE_MT5700M"; then
		clone_external luci-app-mt5700m \
			https://github.com/FAN789/luci-app-mt5700m.git main ||
			failed=1
	fi

	if [ "$failed" -ne 0 ]; then
		die "Could not fetch the H5000M board plugins — refusing to build a firmware without them"
	fi

	return 0
}

# Argon lives in two repositories outside every feed, so it is cloned into
# package/ exactly like the board plugins rather than pulled from a feed.
# Both Makefiles include $(TOPDIR)/feeds/luci/luci.mk, so this has to run after
# the feeds are installed.
#
# The clone failure is fatal rather than a warning: the seed lists
# luci-theme-argon and luci-app-argon-config as required packages, so a silent
# fetch failure would resurface much later as an opaque defconfig complaint
# about an unknown package instead of as a network error here.
install_theme() {
	if ! is_true "$ENABLE_THEME_ARGON"; then
		log "Argon theme disabled (ENABLE_THEME_ARGON=false) — keeping the stock theme"
		return 0
	fi

	clone_external luci-theme-argon "$ARGON_THEME_REPO_URL" "$ARGON_THEME_REPO_BRANCH" ||
		die "Could not fetch luci-theme-argon from ${ARGON_THEME_REPO_URL}"
	clone_external luci-app-argon-config "$ARGON_CONFIG_REPO_URL" "$ARGON_CONFIG_REPO_BRANCH" ||
		die "Could not fetch luci-app-argon-config from ${ARGON_CONFIG_REPO_URL}"

	return 0
}

# Clone one optional third-party package on behalf of an ENABLE_* switch.
#
# The switch name is part of the failure message on purpose.  Under `set -e` a
# failing `is_true X && clone_external ...` aborts the whole run, and the only
# thing the user sees is the raw git error ("Repository not found") — which does
# not name the switch to turn off, nor the URL that is wrong.  That is exactly
# how a dead ADGUARDHOME url used to kill `--config-only` with
# ENABLE_ADGUARDHOME=true.
#
# `${switch}` is quoted into the message verbatim, so callers must pass a switch
# that actually exists.  Passing the package name (ENABLE_PASSWALL,
# ENABLE_openwrt-passwall-packages) invented settings no one can turn off, which
# is exactly the guidance this message exists to give; callers without a
# dedicated switch pass the gate that pulled the clone in, or "" for a generic
# message.
install_optional_external() {
	local switch="$1" name="$2" url="$3" branch="$4"
	local hint="${switch:+ (required by ${switch})}"

	clone_external "$name" "$url" "$branch" ||
		die "${name} could not be fetched from ${url}${hint}. Fix the URL or pick another source, or turn off the option that requires it."
	return 0
}

# Clone a third-party package when it is needed in the tree for EITHER reason:
# it is installed into the image (its ENABLE_* switch is on), or it is built into
# the apk repository (ENABLE_REPO_PACKAGES).
#
# The second reason is easy to miss and was a real bug here.  append_optional_config
# emits these packages as `=m` so they land in bin/packages/, but a `=m` symbol
# only exists if the package definition exists.  Gating the clone on the ENABLE_*
# switch alone meant that on a clean checkout — CI, or anyone cloning this repo —
# nothing was cloned, defconfig silently dropped all seven symbols with exit 0, and
# the packages never reached the repository at all.  It stayed hidden locally only
# because earlier runs had left the clones in package/.
clone_for_repo_or_image() {
	local switch_value="$1"
	shift

	if is_true "$ENABLE_REPO_PACKAGES" || is_true "$switch_value"; then
		install_optional_external "ENABLE_$1" "${@:2}"
	fi
	return 0
}

install_external_packages() {
	# Nikki-RS, not Nikki.  This is CHKayanami/OpenWrt-nikki-rs: the same LuCI
	# transparent-proxy front-end reworked around the Rust clash-rs core, with
	# an eBPF fast path.  The repository is a monorepo — clash-rs/, nikki-rs/
	# and luci-app-nikki-rs/ — and OpenWrt's package scanner picks up all three
	# Makefiles from the one checkout, so the whole stack lands in package/.
	clone_for_repo_or_image "$ENABLE_NIKKI" NIKKI OpenWrt-nikki-rs https://github.com/CHKayanami/OpenWrt-nikki-rs.git main
	clone_for_repo_or_image "$ENABLE_OPENCLASH" OPENCLASH OpenClash https://github.com/vernesong/OpenClash.git master
	clone_for_repo_or_image "$ENABLE_MOSDNS" MOSDNS luci-app-mosdns https://github.com/sbwml/luci-app-mosdns.git v5
	clone_for_repo_or_image "$ENABLE_HOMEPROXY" HOMEPROXY homeproxy https://github.com/immortalwrt/homeproxy.git master

	# AdGuardHome deliberately has NO clone here.  Its packages — adguardhome,
	# luci-app-adguardhome and luci-i18n-adguardhome-zh-cn — are all in the
	# official feeds now, so the third-party source the previous harness needed
	# (a prebuilt ipk from sirpdboy/luci-app-adguardhome releases) is obsolete.
	# ENABLE_ADGUARDHOME only selects the config symbols; see append_optional_config.
	return 0
}

# Clone a third-party tree and then drop named subdirectories from it.
#
# openwrt-passwall-packages carries its own xray-core, sing-box and microsocks,
# and the official feeds carry packages with those exact PKG_NAMEs.  Cloning it
# wholesale would introduce duplicate package definitions — this project's tree
# currently has ZERO name collisions across 12757 packages, which is worth
# keeping.  Dropping the duplicates leaves exactly the helpers the official feeds
# lack, and the frontends resolve xray-core/sing-box from the feeds instead.
clone_and_prune() {
	local name="$1" url="$2" branch="$3"
	shift 3
	local dest="${SRC}/package/${name}"
	local drop

	clone_external "$name" "$url" "$branch" ||
		die "${name} could not be fetched from ${url} (required to build the proxy repository). Fix the URL or pick another source, or turn off ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES."

	for drop in "$@"; do
		if [ -e "${dest}/${drop}" ]; then
			rm -rf "${dest}/${drop:?}"
			log "  pruned ${name}/${drop} (official feeds already provide it)"
		fi
	done
	return 0
}

# Clone a monorepo and keep only the named paths, which are relative to the
# repository root.
#
# luci-app-ssr-plus lives in fw876/helloworld and luci-app-easymesh only in
# coolsnowwolf/luci; neither is published as a standalone repository, and both
# carry far more than we want.
#
# Paths, not bare directory names: coolsnowwolf/luci keeps its apps under
# applications/, so matching on the top-level name alone deleted applications/
# entirely and left a tree with no package in it at all — which is what the
# first version did, silently, because pruning files is not something it does.
clone_only_paths() {
	local name="$1" url="$2" branch="$3"
	shift 3
	local dest="${SRC}/package/${name}"
	local entry sub keep found

	clone_external "$name" "$url" "$branch" ||
		die "${name} could not be fetched from ${url} (required by this build's options). Fix the URL or pick another source, or turn off the option that requires it — ENABLE_EASYMESH, or the proxy-repository switches ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES."

	shopt -s nullglob

	# Level one: which top-level directories survive at all.
	for entry in "${dest}"/*; do
		[ -d "$entry" ] || continue
		found=0
		for keep in "$@"; do
			[ "${keep%%/*}" = "$(basename "$entry")" ] && found=1
		done
		[ "$found" -eq 1 ] || rm -rf "$entry"
	done

	# Level two: inside each survivor, drop the siblings that were not asked for.
	for keep in "$@"; do
		case "$keep" in
			*/*) ;;
			*) continue ;;
		esac
		local parent="${dest}/${keep%%/*}" want="${keep#*/}"
		[ -d "$parent" ] || continue
		for sub in "${parent}"/*; do
			[ -d "$sub" ] || continue
			[ "$(basename "$sub")" = "$want" ] || rm -rf "$sub"
		done
	done

	shopt -u nullglob

	log "  kept in ${name}: $*"
	return 0
}

# Neutralise PKG_MIRROR_HASH across every third-party tree we clone.
#
# Those packages declare PKG_SOURCE_PROTO:=git with a pinned PKG_SOURCE_VERSION,
# so the tarball is generated locally by OpenWrt's rawgit method from that
# commit.  Its hash depends on the git, tar and xz versions, so the hash the
# other project recorded never matches here:
#
#   Hash mismatch for file shadowsocks-libev-3.3.5.tar.xz:
#     expected b3898ad0..., got 9d2293f1...
#
# and the build dies in the download stage — reported only as
#
#   ERROR: package/luci-app-ssr-plus/shadowsocks-libev failed to build.
#
# which reads like a compiler error and is not one.  That single line cost two
# full CI cycles: the parallel build swallows the sub-make output, so nothing in
# the log named the hash.
#
# The source is already pinned to an exact commit, which is what actually
# guarantees integrity; the mirror hash only validates a locally generated
# archive and cannot be reproduced outside the machine that generated it.
# `skip` is the value OpenWrt's download logic explicitly tests for
# (include/download.mk, wrap_mirror).
#
# Two things about this function are corrections of the version that failed:
#
#   * It iterates CLONED_PACKAGE_DIRS, the list clone_external() builds, rather
#     than a hard-coded single directory.  Every third-party tree has this
#     problem, not just helloworld's.
#   * It runs AFTER install_proxy_repos().  It used to run before, so
#     package/luci-app-ssr-plus did not exist yet, the `[ -d ]` guard returned
#     silently, and not one hash was ever rewritten in CI.
fix_mirror_hashes() {
	local dir f rel fixed=0

	for dir in "${CLONED_PACKAGE_DIRS[@]}"; do
		[ -d "$dir" ] || continue
		while IFS= read -r f; do
			[ -f "$f" ] || continue
			grep -q '^PKG_SOURCE_PROTO:=git' "$f" 2>/dev/null || continue
			grep -q '^PKG_MIRROR_HASH:=' "$f" 2>/dev/null || continue
			# Delete the line outright; do NOT set it to `skip`.
			#
			# `skip` looks like the obvious answer and is wrong.  include/
			# download.mk treats any non-empty MIRROR_HASH as "fetch it via
			# scripts/download.pl", and download.pl only trusts a hash whose
			# length is 32 or 64 — `skip` is neither, so hash_cmd() is empty
			# and its "does the file already satisfy us?" branch is skipped
			# entirely.  It then goes to the OpenWrt source mirrors, which do
			# not carry a tarball generated from a third-party git commit:
			#
			#   curl ... https://mirrors.tuna.../shadowsocks-libev-3.3.5.tar.xz
			#   curl: (22) The requested URL returned error: 404
			#   Download failed.
			#
			# and what lands in dl/ is the 404 body.  The shell then sees a
			# file where it expected none, download.pl exits 0, the rawgit
			# fallback never runs, and the build dies much later in
			# Build/Prepare with
			#
			#   xzcat: dl/shadowsocks-libev-3.3.5.tar.xz: File format not recognized
			#
			# Removing the line instead leaves MIRROR_HASH as the default `x`,
			# and wrap_mirror's guard — `$(if $(MIRROR),$(filter-out x,
			# $(MIRROR_HASH)))` — is then false, so it takes the git branch
			# directly: a clone of the pinned PKG_SOURCE_VERSION, packed
			# locally.  No mirror, no download.pl, no 404 body.  `make
			# download` still reports "hash is missing" through check_hash,
			# which is a warning and not a failure.
			sed -i '/^PKG_MIRROR_HASH:=/d' "$f"
			rel="${f#"$dir"/}"
			log "  $(basename "$dir")/${rel%/*}: PKG_MIRROR_HASH removed (source stays pinned by PKG_SOURCE_VERSION)"
			fixed=$((fixed + 1))
		done < <(find "$dir" -mindepth 1 -maxdepth 4 \
			-not -path '*/.git/*' -name Makefile 2>/dev/null | sort)
	done

	[ "$fixed" -gt 0 ] && log "Stripped ${fixed} unreproducible mirror hash(es); those packages now clone from their pinned commit"
	return 0
}

# Make sure the cached archives whose hash we just neutralised are at least
# readable, and drop the ones that are not.
#
# `skip` means "this hash cannot be reproduced on this machine", NOT "do not look
# at the file at all".  Treating it as the latter hid a corrupt download-cache
# entry for three builds: a truncated shadowsocks-libev-3.3.5.tar.xz sailed
# through the checks, and the build failed at extraction with
#
#   xzcat: dl/shadowsocks-libev-3.3.5.tar.xz: File format not recognized
#   tar: This does not look like a tar archive
#
# reported only as "ERROR: package/luci-app-ssr-plus/shadowsocks-libev failed to
# build."  The archive came from the restored dl cache; with no hash check there
# was nothing to notice it was broken.
#
# Deleting it is enough: `make download` runs after this and regenerates the
# tarball from the pinned commit through OpenWrt's rawgit method.  A file that
# does not even list is never worth keeping, so this cannot lose anything.
verify_cached_sources() {
	local dir f name src dropped=0

	shopt -s nullglob
	for dir in "${CLONED_PACKAGE_DIRS[@]}"; do
		[ -d "$dir" ] || continue
		while IFS= read -r f; do
			[ -f "$f" ] || continue
			# Only git packages with no usable hash: OpenWrt cannot verify
			# those, so nothing else will notice a bad file.  Everything else
			# keeps its checksum and is OpenWrt's business.
			#
			# Written as `if`, not `x && continue`: every branch here is taken
			# by most files, and a bare failing test as the last command of a
			# loop body aborts the whole build under `set -e`.  That trap has
			# bitten this script once already.
			if ! grep -q '^PKG_SOURCE_PROTO:=git' "$f" 2>/dev/null; then
				continue
			fi
			if grep -q '^PKG_MIRROR_HASH:=' "$f" 2>/dev/null; then
				continue
			fi
			if grep -qE '^PKG_HASH:=' "$f" 2>/dev/null; then
				continue
			fi

			name="$(sed -n 's/^PKG_NAME:=//p' "$f" | head -1)"
			[ -n "$name" ] || name="$(basename "$dir")"

			# PKG_SOURCE is always built from PKG_NAME, so the archive name
			# starts with it — measured across all eight packages, including
			# the ones written as $(PKG_SOURCE_SUBDIR).tar.xz.
			for src in "$SRC"/dl/"$name"-*; do
				[ -f "$src" ] || continue
				if tar -tf "$src" >/dev/null 2>&1; then
					continue
				fi
				warn "cached source $(basename "$src") is unreadable; deleting it so the download stage regenerates it"
				rm -f "$src"
				dropped=$((dropped + 1))
			done
		done < <(find "$dir" -mindepth 1 -maxdepth 4 \
			-not -path '*/.git/*' -name Makefile 2>/dev/null | sort)
	done
	shopt -u nullglob

	[ "$dropped" -gt 0 ] && log "Dropped ${dropped} unreadable cached source archive(s)"
	return 0
}

# Make luci-app-ssr-plus depend on a core, so installing it produces a working
# router rather than a broken one.
#
# Reported from a real device, right after `apk add luci-app-ssr-plus`:
#
#   Main node:Xray 和 Mihomo 内核均不存在，无法启动。
#   dns2tcp tunnel error.restart!
#
# and then every later `apk add` failed with `wget: exited with error 4`, because
# the app had started without a core and its DNS handling left the box unable to
# resolve anything.
#
# The cause is this project's own configuration.  SSR-Plus pulls its cores
# through the INCLUDE_* options, and those are `select`s:
#
#   config PACKAGE_..._INCLUDE_Xray
#           select PACKAGE_xray-core
#
# Turning them off (which is right — see the note in append_optional_config) also
# removes the cores from LUCI_DEPENDS, because every core there is written as
# `+PACKAGE_..._INCLUDE_Xray:xray-core`.  So the app installs and has nothing to
# run.  Emitting the cores as `=m` in this project's repository is not enough on
# its own: nothing says the app needs them.
#
# The fix is a real dependency.  `+=` after the main assignment and before
# luci.mk is included is enough for luci.mk to see it, and a plain `+dep` from an
# `=m` package keeps the target at `=m` — so the cores stay in the repository and
# out of the image, while `apk add luci-app-ssr-plus` now pulls them.
#
# SSR-Plus is not the only front-end with this shape.  PassWall and PassWall2
# reach their cores through the same kind of switch:
#
#   config PACKAGE_luci-app-passwall_INCLUDE_Xray
#           bool "..."
#           select PACKAGE_xray-core
#
# and measured on a tree configured exactly as this project configures it,
# `apk query --recursive luci-app-passwall` (and ...-passwall2) resolves with NO
# core at all, even though the switches are on in .config: a `select` inside a
# package that is itself only `=m` does not become an install dependency.  A user
# who runs `apk add luci-app-passwall` therefore gets a panel that cannot start a
# node, which is the same failure one package over.  Both are given the cores
# their own default switches ask for.
#
# This is asserted from the built repository by the
# "Verify the built repository can satisfy every frontend on its own" CI step, so
# a front-end that loses its core fails the build instead of reaching a device.
ensure_frontend_cores() {
	local spec mk cores

	# A third list of "front-end -> core", and the only one that has to exist:
	# the other two (configs/apk-repo-manifest.sh, and the CI step that reads it)
	# check the *built repository*, which is too late — by then the app is
	# already packaged without a core.  This one rewrites the upstream Makefile
	# before packaging, so it is keyed by the clone directory and carries the
	# `+` prefix LUCI_DEPENDS needs.  Keep the sets in sync by hand; the
	# coincidence is unavoidable, the silence would not be: the publish gate
	# fails the build if a front-end resolves without its core.
	# "<directory>/<package>|+deps to add"
	for spec in \
		"luci-app-ssr-plus/luci-app-ssr-plus|+xray-core +mihomo +coreutils-timeout" \
		"openwrt-passwall/luci-app-passwall|+xray-core +sing-box" \
		"openwrt-passwall2/luci-app-passwall2|+xray-core +sing-box"; do
		mk="${SRC}/package/${spec%%|*}/Makefile"
		cores="${spec##*|}"

		[ -f "$mk" ] || continue

		# Idempotent on OUR line: the tree is re-cloned only when it is missing,
		# so this can run against a Makefile that already carries the injection.
		# The test is the cores string itself, not any `LUCI_DEPENDS+=` line —
		# an upstream Makefile that already appends to LUCI_DEPENDS for its own
		# reasons would match a generic test and be skipped silently, leaving
		# the app with no core and the build none the wiser until the publish
		# gate caught it.
		if grep -qF "$cores" "$mk" 2>/dev/null; then
			continue
		fi

		if ! awk -v extra="$cores" '
			/^include .*luci\.mk/ && !done {
				print "LUCI_DEPENDS+=" extra
				print "# Added by AutoBuild-H5000M-Openwrt: the cores this app needs are"
				print "# reached through `select` switches, and a select inside a package"
				print "# that is only =m does not become an install dependency, so the app"
				print "# would install with no core and refuse to start."
				done = 1
			}
			{ print }
			END { exit(done ? 0 : 1) }
		' "$mk" >"${mk}.tmp"; then
			rm -f "${mk}.tmp"
			warn "could not find the luci.mk include in ${spec%%|*}; it would install without a core"
			continue
		fi
		mv "${mk}.tmp" "$mk"
		log "  ${spec%%|*} now depends on: ${cores}"
	done

	# Drop dependencies on packages that no feed in this tree defines.
	#
	# luci-app-ssr-plus declares `+PACKAGE_..._INCLUDE_Kcptun:kcptun-client`,
	# and no feed here has ever packaged kcptun-client, so every build prints
	#
	#   WARNING: Makefile 'package/luci-app-ssr-plus/luci-app-ssr-plus/Makefile'
	#            has a dependency on 'kcptun-client', which does not exist
	#
	# five times and the warning can never be satisfied.  We already force that
	# INCLUDE_* switch off, so the clause is unreachable — but leaving it means a
	# real dangling dependency would hide in the same noise.  Removing the
	# `+PACKAGE_x:name` clause is safe: it only ever resolves to `name` when the
	# switch is on, and we keep the switch off.
	prune_dangling_depends
	return 0
}

# Remove `+PACKAGE_<switch>:<pkg>` clauses whose <pkg> this tree cannot supply.
#
# The check is against what the tree actually defines rather than a hard-coded
# list of bad names, so the rewrite stays correct if upstream renames or adds
# one.  Deleting the whole line is enough and needs no continuation fixup: the
# preceding line already ends in `\`, so make continues straight into the line
# that follows the deleted one.
prune_dangling_depends() {
	local mk="${SRC}/package/luci-app-ssr-plus/luci-app-ssr-plus/Makefile"
	local pkg pruned=0

	[ -f "$mk" ] || return 0

	# One package today, a list on purpose: the next dangling dependency gets
	# appended here rather than a new block of near-identical code.  shellcheck
	# only sees the current single element and calls it a mistake.
	# shellcheck disable=SC2043
	for pkg in kcptun-client; do
		grep -q ":${pkg}\b" "$mk" 2>/dev/null || continue
		# A real package definition anywhere in the tree means the dependency
		# is satisfiable and must be left alone.
		if grep -rq "define Package/${pkg}\$" "${SRC}/package" "${SRC}/feeds" \
			--include=Makefile 2>/dev/null; then
			continue
		fi
		sed -i "\|:${pkg}|d" "$mk"
		# Invalidate OpenWrt's metadata cache for this package.
		#
		# `prepare-tmpinfo` scans package/*/Makefile INCREMENTALLY: include/
		# scan.mk keeps per-file results under tmp/info/ and only rescans a
		# Makefile it considers stale.  Editing the file is not always enough —
		# the first defconfig of a run can reuse a tmp/.config-package.in built
		# BEFORE this edit, so it still reports
		#
		#   WARNING: Makefile '.../luci-app-ssr-plus/Makefile' has a dependency
		#            on 'kcptun-client', which does not exist
		#
		# Measured on this tree: tmp/.config-package.in was written at 19:03 and
		# still contained the pruned clause when the audit ran at 19:05, which
		# made the audit fail on a dependency that had already been removed.
		# Dropping the stale scan result is what makes the prune authoritative.
		# The chunk is named after the directory RELATIVE to package/ with
		# every slash turned into an underscore — include/scan.mk builds the
		# merged index with
		#
		#   cat $(FILELIST) | awk '{gsub(/\//,"_",$0);print "…/.packageinfo-" $0}'
		#
		# so `package/feeds/packages/net/kcptun-client` is
		# `.packageinfo-feeds_packages_net_kcptun-client`.  Using
		# $(basename $(dirname)) here — as this line used to — computed
		# `.packageinfo-kcptun-client`, a file that never exists, so the
		# invalidation was a no-op and the stale clause survived in the
		# index exactly as the comment above complains.
		local rel chunk
		rel="${mk#"${SRC}/package/"}"
		rel="${rel%/Makefile}"
		chunk="${SRC}/tmp/info/.packageinfo-${rel//\//_}"
		rm -f "$chunk" "${SRC}/tmp/.packageinfo" "${SRC}/tmp/.config-package.in" 2>/dev/null || true
		log "  pruned the dangling dependency on ${pkg} (no feed in this tree provides it)"
		pruned=$((pruned + 1))
	done

	[ "$pruned" -eq 0 ] || log "Pruned ${pruned} unsatisfiable dependency clause(s)"
	return 0
}

# Patch the nftables userspace with fullcone support.
#
# The `fullcone` expression the kernel module registers is invisible to nftables
# unless the userspace parser knows it, so a rule using it cannot even be
# written, let alone take effect.  Upstream nftables has no such support.
#
# The patch is the single commit from fullcone-nat-nftables/
# nftables-1.0.2-with-fullcone, carried forward onto whatever version mainline
# ships.  It was last regenerated against **nftables 1.1.7** (the version
# mainline has bumped to since the 1.1.6 this was originally rebased onto).
#
# Regenerating it is not optional maintenance.  Between 1.1.6 and 1.1.7 upstream
# added `<*>` start-condition prefixes to the NAT keywords in src/scanner.l, so
# the old hunk stopped matching and the `fullcone` keyword would never have been
# recognised — while the *other* twelve hunks still applied fine, which is what
# makes this the kind of breakage that only shows up in a 2–3 hour build log.
#
# The libnftnl half has a nastier failure mode and is worth spelling out, because
# it is the reason scripts/verify-upstream-integration.sh exists:
# libnftnl 1.3.2 added `nftnl_expr_set_imm` to include/libnftnl/expr.h, which is
# the same hunk that carries `NFTNL_EXPR_FULLCONE_*`.  patch(1) then saw its own
# `+` lines already in the target, declared the hunk "Reversed (or previously
# applied)" and **skipped it whole** — taking the FULLCONE constants with it.  The
# patch "applied", the build got much further, and died in nftables with
# `'NFTNL_EXPR_FULLCONE_FLAGS' undeclared`.  A skipped hunk is never silent here:
# scripts/verify-upstream-integration.sh dry-runs every patch against the exact
# version mainline builds, with -F0, and treats "Reversed" as drift.
#
# It goes into the package's own patches/ directory, not patches/ at the top
# level: nftables' source is downloaded into build_dir at build time, so it is
# not part of the checked-out tree that apply_patches() operates on.
install_nftables_patches() {
	local fwdir="${SRC}/package/network/config/firewall4/patches"
	local libdir="${SRC}/package/libs/libnftnl/patches"
	local dir="${SRC}/package/network/utils/nftables/patches"
	local f mk want ver

	# Say out loud whether this tree is still the version the patches were
	# regenerated against.  A mismatch does NOT mean the patch is broken — a
	# patch-level bump often leaves the context alone — so this must not stop the
	# build.  It is the first line of a failure report, not a gate: the gate is
	# scripts/verify-upstream-integration.sh, which actually dry-runs them.
	for mk in "${SRC}/package/network/utils/nftables/Makefile:1.1.7" \
		"${SRC}/package/libs/libnftnl/Makefile:1.3.2"; do
		want="${mk##*:}"
		mk="${mk%:*}"
		[ -f "$mk" ] || continue
		ver="$(sed -n 's/^PKG_VERSION:=//p' "$mk" | head -n1)"
		if [ "$ver" = "$want" ]; then
			log "  $(basename "$(dirname "$mk")") ${ver} — the version the fullcone patches were regenerated against"
		else
			warn "fullcone patches were regenerated against $(basename "$(dirname "$mk")") ${want}, but this tree ships ${ver}; if the build dies in a patch step, run scripts/verify-upstream-integration.sh first"
		fi
	done

	# `mkdir -p`, NOT a guard on upstream's own patches/ directory.
	#
	# This was `[ -d "$dir" ] || { warn "No nftables patches directory"; return 0; }`,
	# and that guard silently disabled all three userspace layers the moment
	# upstream deleted the directory.  Upstream did exactly that, between the two
	# revisions the 1.1.8 and 1.1.9 builds resolved (both tracked `latest`):
	#
	#   a5c93cd  1.1.8 build  package/network/utils/nftables -> Makefile, patches
	#   22aa500  1.1.9 build  package/network/utils/nftables -> Makefile
	#
	# The 1.1.9 build then failed its own fullcone verification on precisely the
	# layer that had not been installed:
	#
	#   FAIL  firewall4 accepts fullcone in its parse_defaults whitelist
	#   FAIL  zone-masq.uc emits fullcone instead of masquerade
	#   FAIL  ruleset.uc adds the prerouting fullcone rules
	#
	# Whether upstream keeps a patches/ directory says nothing about whether OUR
	# patches should be installed.  The real precondition is the package itself.
	[ -f "${dir%/patches}/Makefile" ] ||
		die "no nftables package at ${dir%/patches}; the fullcone patches cannot be installed"
	mkdir -p "$dir" "$libdir" "$fwdir"

	# One layer's patches, copied into the directory the build reads them from.
	# A zero count is fatal on purpose: every layer below is ours, so an empty
	# glob means this repository lost a patch file, and the firmware that would
	# result is one where `nft` knows `fullcone` and firewall4 never emits it.
	install_fullcone_layer() {
		local src="$1" dst="$2" name="$3" n=0 f
		shopt -s nullglob
		for f in "${ROOT_DIR}/${src}"/*.patch; do
			cp -f "$f" "${dst}/$(basename "$f")"
			log "  installed ${name} patch $(basename "$f")"
			n=$((n + 1))
		done
		shopt -u nullglob
		[ "$n" -gt 0 ] ||
			die "no ${name} patch in ${ROOT_DIR}/${src}; refusing to build a firmware without fullcone"
	}

	# firewall4 is the layer that actually emits the rules.  Without it nft knows
	# the `fullcone` keyword and nothing ever writes one.
	install_fullcone_layer firewall4-patches "$fwdir" firewall4

	# libnftnl is the layer beneath.  nftables' own fullcone code refers to
	# NFTNL_EXPR_FULLCONE_* constants, and without them the nftables build stops
	# with "'NFTNL_EXPR_FULLCONE_FLAGS' undeclared" — which is exactly how the
	# missing layer announced itself.  OpenWrt picks up any patches/ directory
	# next to a package Makefile, which is why creating it is enough.
	install_fullcone_layer libnftnl-patches "$libdir" libnftnl

	install_fullcone_layer nftables-patches "$dir" nftables

	return 0
}

# Proxy frontends, plus the cores the official feeds do not carry.  Everything is
# emitted as `=m`: built into the apk repository, not installed into the image, so
# a user picks with `apk add` and the frontend pulls its backend and helpers in.
#
# It is not enough to ship the daemon: each entry here also carries its LuCI app
# and, where upstream has one, the `luci-i18n-<app>-zh-cn` translation, because
# `apk add passwall` without `luci-app-passwall` installs something with no UI.
#
# Repository paths verified against upstream.  Several of the ones in circulation
# are dead: xiaorouji/openwrt-passwall and -passwall2 now 404 and live under the
# Openwrt-Passwall org, v2rayA/openwrt is v2rayA/v2raya-openwrt, and
# QiuSimons/openwrt-xray does not exist at all.
#
# v2rayA needs no clone: v2raya and luci-app-v2raya are in the official feeds.
install_proxy_repos() {
	is_true "$ENABLE_REPO_PACKAGES" || is_true "$ENABLE_PROXY_REPOS" || return 0

	# No dedicated per-app switch exists here: these trees are pulled in by the
	# two repository gates, so that is what the failure message names.
	install_optional_external "ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES" \
		openwrt-passwall https://github.com/Openwrt-Passwall/openwrt-passwall.git main
	install_optional_external "ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES" \
		openwrt-passwall2 https://github.com/Openwrt-Passwall/openwrt-passwall2.git main

	# Cores and helpers PassWall/PassWall2/SSR-Plus/HiJpass need that the
	# official feeds do not have.  The three official-feeds duplicates are pruned.
	clone_and_prune openwrt-passwall-packages \
		https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git main \
		xray-core sing-box microsocks

	install_optional_external "ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES" \
		OpenWrt-momo https://github.com/nikkinikki-org/OpenWrt-momo.git main
	install_optional_external "ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES" \
		openwrt-fchomo https://github.com/fcshark-org/openwrt-fchomo.git master
	# NeKoBox bundles its own sing-box and mihomo.  sing-box duplicates the
	# official feed; mihomo would duplicate fcshark's.  Keep one of each defined
	# in the tree — fcshark's mihomo, the official sing-box — and let NeKoBox
	# depend on them.
	# SSR-Plus.  It is Lua-based, so mainline LuCI needs luci-compat for the page
	# to appear at all; that is emitted below alongside the app.
	#
	# fw876/helloworld is the canonical source (lean uses it too — there is no
	# luci-app-ssr-plus in coolsnowwolf/lede or coolsnowwolf/luci).  The
	# repository is a monorepo of two dozen cores, several of which the official
	# feeds already provide, so the duplicates are pruned by name.
	# SSR-Plus defaults INCLUDE_Http_Proxy to y on aarch64, and that option
	# does `select PACKAGE_3proxy`.  Mainline has no 3proxy at all, so without
	# it the build stops on a missing dependency.  immortalwrt/packages carries
	# it; only that one directory is taken.
	clone_only_paths luci-ssr-plus-3proxy \
		https://github.com/immortalwrt/packages.git master \
		net/3proxy

	# Prune against openwrt-passwall-packages as well as against the official
	# feeds.  Checking only the feeds left nine names defined twice in the tree —
	# chinadns-ng, dns2socks, ipt2socks, naiveproxy, shadow-tls,
	# shadowsocksr-libev, simple-obfs, tcping, v2ray-plugin and xray-plugin all
	# already come from the PassWall checkout — and a tree with two definitions
	# of the same package does not build.
	clone_and_prune luci-app-ssr-plus \
		https://github.com/fw876/helloworld.git dev \
		dnsproxy microsocks v2ray-core xray-core mihomo mosdns v2raya \
		shadowsocks-rust hysteria sing-box \
		chinadns-ng dns2socks ipt2socks naiveproxy shadow-tls \
		shadowsocksr-libev simple-obfs tcping v2ray-plugin xray-plugin

	clone_and_prune openwrt-nekobox \
		https://github.com/Thaolga/openwrt-nekobox.git main \
		sing-box mihomo
	fix_nekobox_release
	fix_tuic_client_patch
	fix_tuic_client_bindgen

	install_optional_external "ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES" \
		luci-app-xray https://github.com/yichya/luci-app-xray.git master
	# Daed is deliberately NOT cloned.  Its daemon declares
	# `PKG_BUILD_DEPENDS:=golang/host bpf-headers` and bpf-headers fails to
	# build against this kernel configuration, which does not enable
	# CONFIG_KERNEL_XDP_SOCKETS / DEBUG_INFO_BTF / BPF_EVENTS.  The failure
	# is not survivable and Daed would not run even if it built, so offering
	# it here would only break every build.  See docs/proxy-kmod-audit.md for
	# the kernel options it needs; enabling them is a separate decision because
	# they change the kernel ABI.
	install_optional_external "ENABLE_PROXY_REPOS / ENABLE_REPO_PACKAGES" \
		luci-app-hijpass https://github.com/WROIATE/luci-app-hijpass.git main

	return 0
}

# Upstream packaging bug in Thaolga/openwrt-nekobox, worked around rather than
# waited on.
#
# Its Makefile sets `PKG_RELEASE:=rc14`, but luci.mk composes the package version
# as `$(PKG_VERSION)-r$(PKG_RELEASE)` (feeds/luci/luci.mk:185), which yields
# `2.0.9-rrc14`.  apk rejects that -- `-r` must be followed by a number -- and
# the build stops with the unhelpful
#
#   ERROR: failed to create package: package version is invalid
#
# The first look at this looked like a CSS-minification complaint, because
# luci-theme-spectra logs its own message immediately before it; the real error
# only shows up under `make ... V=s`.  A numeric PKG_RELEASE makes the version
# `2.0.9-r1`, which is valid.  The `rc14` marker is cosmetic and is dropped
# rather than encoded as `2.0.9_rc14`, whose underscore form apk's version parser
# would also have to accept.
fix_nekobox_release() {
	local mk="${SRC}/package/openwrt-nekobox/luci-app-nekobox/Makefile"

	[ -f "$mk" ] || return 0
	grep -q '^PKG_RELEASE:=rc14$' "$mk" || return 0

	sed -i 's/^PKG_RELEASE:=rc14$/PKG_RELEASE:=1/' "$mk"
	log "  fixed luci-app-nekobox PKG_RELEASE (upstream rc14 becomes apk-invalid -rrc14)"
	return 0
}

# helloworld's tuic-client still carries a patch for the 1.7.x source layout, but
# the package was moved to 2.1.0 on 2026-12-02, and that release is a cargo
# workspace: the file the patch edits is now `crates/tuic-client/src/main.rs`,
# not `tuic-client/src/main.rs`.  `patch` therefore finds no target and the
# whole build stops with
#
#   can't find file to patch at input line 3
#   Patch failed!  Please fix .../tuic-client/patches/001-Fix-rust-stable-build.patch!
#   ERROR: package/luci-app-ssr-plus/tuic-client failed to build.
#
# The patch is also obsolete on its own terms: it only removed `#![feature(ip)]`
# so the crate would compile on stable Rust, and 2.1.0 has neither that attribute
# anywhere in the tree nor a nightly toolchain requirement (its
# rust-toolchain.toml pins `channel = "stable"`).  So the correct repair is to
# drop the patch, not to re-cut it for the new path — re-cutting it would apply a
# deletion for a line that no longer exists.
#
# Guarded on the version AND on the old path still being absent, so this stops
# firing by itself the moment upstream drops the patch or fixes the layout, and
# never masks a future 2.1.x that reintroduces `tuic-client/src/`.
fix_tuic_client_patch() {
	local dir="${SRC}/package/luci-app-ssr-plus/tuic-client"
	local mk="$dir/Makefile"
	local p="$dir/patches/001-Fix-rust-stable-build.patch"

	[ -f "$mk" ] && [ -f "$p" ] || return 0
	grep -q '^PKG_VERSION:=2\.' "$mk" || return 0

	# Only when the patch really cannot apply: if upstream re-cut it for the
	# workspace layout, leave it alone.
	if grep -q 'a/crates/tuic-client/src/main.rs' "$p"; then
		return 0
	fi

	rm -f "$p"
	log "  dropped luci-app-ssr-plus/tuic-client 001-Fix-rust-stable-build.patch (2.x moved the source to crates/, patch is obsolete)"
	return 0
}

# Second half of the same upstream bump: 2.1.0 cannot find its C headers when
# cross-compiling.
#
# Dropping the obsolete patch (above) lets the package get as far as actually
# compiling, where it then fails differently — run 47374632431:
#
#   boring-sys failed: could not generate bindings: clang diagnosed error:
#     /usr/include/stdint.h:26:10: fatal error:
#     'bits/libc-header-start.h' file not found
#
# 2.1.0 pulls `quiche` through `wind-tuic` on every target except loongarch64,
# and quiche pulls `boring-sys`, whose build script runs bindgen.  bindgen is
# not the C compiler: it shells out to clang/libclang and, given nothing else to
# go on, uses the HOST include path.  For a cross build that means the host's
# /usr/include/stdint.h, whose `#include <bits/libc-header-start.h>` refers to
# the host's arch-specific directory — which does not exist for the target
# arch, hence "file not found".
#
# This is not a worked-around-wrongly situation where another feature choice
# would help: `cargo tree` says `boring-sys` is in the graph BOTH for the default
# (aws-lc-rs) feature set and for `--no-default-features --features ring`, since
# `quiche` comes in unconditionally from the target-gated wind-tuic dependency.
# So the headers have to be pointed at the target sysroot.
#
# The sysroot is derived from the toolchain, not hardcoded: `TARGET_CC` is
# OpenWrt's cross gcc, and `gcc -print-sysroot` / `-print-file-name=include` are
# the compiler's own answers for where its headers live.  Both are written into
# the package Makefile as a `Build/Compile` override that supplies
# BINDGEN_EXTRA_CLANG_ARGS (the variable bindgen actually reads) and then runs
# the recipe's own cargo line unchanged.
#
# Guarded on: version 2.x, a `Build/Compile` block still matching the shape
# expected, and the Makefile not already carrying the assignment.
fix_tuic_client_bindgen() {
	local mk="${SRC}/package/luci-app-ssr-plus/tuic-client/Makefile"

	[ -f "$mk" ] || return 0
	grep -q '^PKG_VERSION:=2\.' "$mk" || return 0
	grep -q '^define Build/Compile$' "$mk" || return 0

	# Already patched (a later run, or upstream adopted it).
	if grep -q 'BINDGEN_EXTRA_CLANG_ARGS' "$mk"; then
		return 0
	fi

	# The sysroot has to be resolved AT BUILD TIME, not here.  This function runs
	# right after the feed is cloned, which is before the toolchain is unpacked,
	# so `$(TARGET_CROSS)gcc` does not exist yet and asking it now would always
	# bail out.  `TARGET_CC_NOCACHE` is exported by rules.mk and is the cross gcc
	# itself, so make can ask it where its own headers are with `$(shell …)` —
	# the compiler's answer, not a hardcoded path, and evaluated when
	# Build/Compile runs rather than when it is parsed.
	#
	# The assignment must go INSIDE the recipe's existing subshell, immediately
	# before `$(CARGO_PKG_CONFIG_VARS)`, so it becomes part of the same
	# `VAR=value VAR2=value cargo …` assignment chain that recipe already uses.
	# Putting it directly after `define Build/Compile` instead would produce
	# `VAR=value ( … )`, which is a shell SYNTAX ERROR — an assignment cannot
	# prefix a subshell.
	if ! python3 - "$mk" <<'PY'
import re, sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()

probe = (
    '\t\tBINDGEN_EXTRA_CLANG_ARGS="--sysroot=$(shell $(TARGET_CC_NOCACHE) '
    '-print-sysroot) -I$(shell $(TARGET_CC_NOCACHE) -print-file-name=include)" '
    '\\\n'
)

# Only inside the Build/Compile block, and only before the cargo invocation.
m = re.search(r"^define Build/Compile\n(.*?)^endef\n", text, flags=re.M | re.S)
if not m:
    sys.exit(3)
block = m.group(1)
if '$(CARGO_PKG_CONFIG_VARS)' not in block:
    sys.exit(4)
new_block, n = re.subn(
    r"^(\t*)\$\(CARGO_PKG_CONFIG_VARS\)",
    lambda mm: probe + mm.group(1) + '$(CARGO_PKG_CONFIG_VARS)',
    block, count=1, flags=re.M)
if n != 1:
    sys.exit(5)
open(path, "w", encoding="utf-8").write(
    text[:m.start(1)] + new_block + text[m.end(1):])
PY
	then
		log "  tuic-client: could not edit its Build/Compile block, leaving it alone"
		return 0
	fi

	log "  tuic-client: pointed bindgen at the target sysroot (resolved at build time from \$(TARGET_CC_NOCACHE))"
	return 0
}

# --------------------------------------------------------------- config ------
config_set_symbol() {
	local symbol="$1" value="$2"

	if grep -q "^${symbol}=" "$SRC/.config" 2>/dev/null; then
		sed -i "s|^${symbol}=.*|${symbol}=${value}|" "$SRC/.config"
	else
		printf '%s=%s\n' "$symbol" "$value" >>"$SRC/.config"
	fi
}

# Both directions are needed after all, but they are not symmetric edits.
#
# Every caller that turns a package ON is `config_enable`; the only place a
# package is deliberately turned OFF writes its line directly (the
# `CONFIG_PACKAGE_ip-tiny=n` next to the ip-full note), so that wrapper stays
# unwrapped.  A *bool Kconfig symbol* is a different story — see
# config_disable_symbol below.
config_enable() { config_set_symbol "CONFIG_PACKAGE_$1" "y"; }

# Turn a Kconfig symbol off the way kconfig itself would.
#
# kconfig renders an unset bool as `# CONFIG_FOO is not set`.  Writing
# `CONFIG_FOO=n` instead makes the two disagree about the file's content, and
# that disagreement is not cosmetic: include/toplevel.mk:262-281 re-runs
# `conf --defconfig` on every `make` and compares the result against .config;
# on a difference it refuses to create the tmp/.config-check stamp, so every
# single invocation pays that kconfig pass and prints
#
#   WARNING: your configuration is out of sync. Please run make menuconfig, ...
#
# Measured 2026-11-23 on a full tree with the old `=n` spelling:
# `./scripts/kconfig.pl '>' .config tmp/.config` printed exactly one line —
# `# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set` — so this symbol alone kept
# the whole build permanently out of sync and made its own warning noise.
#
# The canonical form hands off to the kernel just as well: kernel-defaults.mk:119
# is `awk '/^(#[[:space:]]+)?CONFIG_KERNEL/{...}'`, which copies
# `# CONFIG_KERNEL_*` lines into the kernel .config.target too.
config_disable_symbol() {
	local symbol="$1"

	if grep -q "^${symbol}=" "$SRC/.config" 2>/dev/null; then
		sed -i "/^${symbol}=/d" "$SRC/.config"
	fi
	if ! grep -q "^# ${symbol} is not set$" "$SRC/.config" 2>/dev/null; then
		printf '# %s is not set\n' "$symbol" >>"$SRC/.config"
	fi
}

# OpenWrt decides whether .config is "in sync" by running `conf --defconfig` on
# a copy and diffing the result against .config (include/toplevel.mk:272-283).
# A single line the second pass produces and .config does not carry costs a
# `conf` run plus a red "your configuration is out of sync" line on **every**
# make invocation until the next `make defconfig`; crucially it also means
# tmp/.config-check is never created, so the cheap stamp-based skip never
# applies again for the rest of the build.
#
# Measured on 6.18.64, our own writes produced exactly that in two ways, neither
# of which changes a value:
#
#   * the same symbol ends up on both spellings — kconfig's
#     `# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set` and a plain
#     `CONFIG_KERNEL_DEBUG_INFO_REDUCED=n` that a later defconfig pass appended
#     after reading our canonical line.  kconfig.pl compares by value, so `n`
#     and `#undef` count as different even though they mean the same thing;
#   * a symbol whose value is probed from the host — `CONFIG_MOLD` is
#     `def_bool $(shell, ./config/check-hostcxx.sh 10 2 12)` — disagrees because
#     .config was produced on a machine (or in a container image) whose
#     staging_dir/host/bin/g++ answered differently.
#
# The repair is deliberately narrow so it cannot paper over a real disagreement:
# a duplicate `SYM=n` is dropped only when the canonical spelling is present, a
# diff line is appended only when it concerns a symbol this script never wrote,
# and a host-probed symbol adopts the freshly computed value.  Anything else —
# defconfig wanting a different *value* than the emitted lists ask for — is
# reported and fatal.
canonicalise_config() {
	local tmp delta line sym conflicts=0

	# One spelling per symbol: `SYM=n` next to `# SYM is not set` is the same
	# value twice, and only the canonical line matches kconfig's own output.
	awk 'NR == FNR {
		     if ($0 ~ /^# CONFIG_[A-Za-z0-9_]+ is not set$/) off[$2] = 1
		     next
	     }
	     /^CONFIG_[A-Za-z0-9_]+=n$/ { split($0, kv, "="); if (kv[1] in off) next }
	     { print }' "$SRC/.config" "$SRC/.config" >"$SRC/.config.canonical" ||
		die "could not canonicalise .config"
	mv "$SRC/.config.canonical" "$SRC/.config"

	# Fold in what kconfig adds on its own: symbols this config never mentions.
	tmp="$(mktemp -d)"
	cp "$SRC/.config" "$tmp/.config"
	# shellcheck disable=SC2016 # the redirection is kconfig.pl's own selector
	if ! (cd "$SRC" && ./scripts/config/conf --defconfig="$tmp/.config" -w "$tmp/.config" Config.in >/dev/null 2>&1); then
		rm -rf "$tmp"
		die "conf --defconfig failed while checking .config for consistency"
	fi
	delta="$(cd "$SRC" && ./scripts/kconfig.pl '>' .config "$tmp/.config")"
	rm -rf "$tmp"

	while IFS= read -r line; do
		[ -n "$line" ] || continue
		case "$line" in
			"# CONFIG_"*" is not set")
				sym="${line#\# }"
				sym="${sym% is not set}"
				;;
			CONFIG_*=*) sym="${line%%=*}" ;;
			*) sym="" ;;
		esac

		# A symbol whose value comes from probing the host cannot be "wrong"
		# in .config: it describes the machine that ran defconfig, and a
		# .config restored from the CI tree cache may describe a different
		# one.  The value kconfig just computed matches the machine about to
		# build, so adopt it.  `CONFIG_MOLD` is the only such symbol in
		# config/Config-build.in (`def_bool $(shell, ./config/check-hostcxx.sh
		# 10 2 12)`, which compiles a C++20 snippet with
		# $STAGING_DIR_HOST/bin/g++); everything else must agree.
		if [ -n "$sym" ] && [ "$sym" = CONFIG_MOLD ]; then
			sed -i -e "/^${sym}=/d" -e "/^# ${sym} is not set$/d" "$SRC/.config"
			printf '%s\n' "$line" >>"$SRC/.config"
			warn "adopted the host-probed ${sym} value from defconfig: ${line}"
			continue
		fi

		case "$line" in
			"# CONFIG_"*" is not set")
				if ! grep -q "^${sym}=" "$SRC/.config"; then
					printf '%s\n' "$line" >>"$SRC/.config"
					continue
				fi
				;;
		esac
		warn ".config and defconfig disagree about: ${line}"
		conflicts=$((conflicts + 1))
	done <<<"$delta"

	[ "$conflicts" -eq 0 ] ||
		die "${conflicts} .config value(s) disagree with defconfig — set them in configs/ (or in the emit lists) rather than editing .config by hand"

	# Finally the exact diff OpenWrt runs before every make, so a regression
	# here fails the build instead of printing a warning for the next two hours.
	tmp="$(mktemp -d)"
	cp "$SRC/.config" "$tmp/.config"
	if ! (cd "$SRC" && ./scripts/config/conf --defconfig="$tmp/.config" -w "$tmp/.config" Config.in >/dev/null 2>&1); then
		rm -rf "$tmp"
		die "conf --defconfig failed while re-checking .config"
	fi
	delta="$(cd "$SRC" && ./scripts/kconfig.pl '>' .config "$tmp/.config")"
	rm -rf "$tmp"
	[ -z "$delta" ] ||
		die ".config is still out of sync after canonicalisation: $(printf '%s' "$delta" | tr '\n' ' ')"

	log ".config canonicalised — the make-time sync check now passes"
}

append_board_stack_config() {
	local out="$1"

	cat >>"$out" <<'EOF'

# --------------------------------------------------- H5000M board stack ------
EOF

	if is_true "$ENABLE_FANCONTROL"; then
		cat >>"$out" <<'EOF'
CONFIG_PACKAGE_luci-app-h5000m-fancontrol=y
CONFIG_PACKAGE_kmod-hwmon-pwmfan=y
CONFIG_PACKAGE_luci-i18n-h5000m-fancontrol-zh-cn=y
EOF
	fi

	if is_true "$ENABLE_NETMODE"; then
		cat >>"$out" <<'EOF'
CONFIG_PACKAGE_luci-app-h5000m-netmode=y
CONFIG_PACKAGE_luci-i18n-h5000m-netmode-zh-cn=y
EOF
	fi

	if is_true "$ENABLE_WWAND"; then
		cat >>"$out" <<'EOF'
CONFIG_PACKAGE_wwand=y
CONFIG_PACKAGE_wwand-qmi=y
CONFIG_PACKAGE_wwand-ncm=y
CONFIG_PACKAGE_wwand-mbim=y
CONFIG_PACKAGE_luci-app-wwand=y
CONFIG_PACKAGE_luci-proto-wwand=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ncm=y
CONFIG_PACKAGE_kmod-usb-net-cdc-mbim=y
CONFIG_PACKAGE_kmod-usb-net-qmi-wwan=y
CONFIG_PACKAGE_kmod-rmnet=y
EOF
	fi

	if is_true "$ENABLE_MT5700M"; then
		cat >>"$out" <<'EOF'
CONFIG_PACKAGE_luci-app-mt5700m=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ncm=y
EOF
	fi

	cat >>"$out" <<'EOF'
CONFIG_PACKAGE_h5000m-integration=y
CONFIG_PACKAGE_luci-app-h5000m-accel=y
CONFIG_PACKAGE_kmod-tcp-bbr=y

# firewall4 is written down explicitly rather than left to the default.
#
# It is the fourth and last layer of fullcone: the kernel module registers the
# expression, libnftnl gives it a constant, nftables gives it a keyword, and
# firewall4 is what actually emits `fullcone` in place of `masquerade`.  It is
# also what `luci-app-firewall` renders and what `luci-app-h5000m-accel` writes
# its fullcone option into.  `make defconfig` drops a symbol it cannot satisfy
# without failing, so naming it here means the acceleration page cannot end up
# writing into a firewall that is not there.
#
# nftables-json, not nftables: `nftables` is only a PROVIDES alias, and
# CONFIG_PACKAGE_nftables is not a symbol defconfig can set — asking for it
# would be dropped silently and then reported as missing by verify_config.
# firewall4 already depends on nftables-json, which is the variant LuCI's
# firewall page needs in order to read the ruleset back.
CONFIG_PACKAGE_firewall4=y
CONFIG_PACKAGE_nftables-json=y

# nftables fullcone expression — all four layers are in this tree now.
#
# =y, not =m: the user asked for fullcone to be actually in effect, and a module
# that is only available from the repository is not in effect on a freshly
# flashed device.  The userspace half is carried as patches against mainline's
# own libnftnl, nftables and firewall4 (libnftnl-patches/, nftables-patches/,
# firewall4-patches/), so nothing here depends on a fork being installed.
#
# The upstream module source is from 2022, written against the pre-rework
# nftables expression API, and needed two signature fixes for 6.18 — dump
# gained `bool reset`, validate lost its `data` argument.
CONFIG_PACKAGE_kmod-nft-fullcone=y

# Transparent-proxy nftables modules.  PassWall2 warns without them:
#   Warning: nftables transparent proxy is missing basic dependency
#   kmod-nft-socket!
# and the redirect/tproxy rules it installs do nothing.  kmod-nft-nat and
# kmod-nft-core are already pulled in by firewall4.
CONFIG_PACKAGE_kmod-nft-socket=y
CONFIG_PACKAGE_kmod-nft-tproxy=y
EOF

	# ------------------------------------------------ adblock DNS backends ---
	# Classic `adblock` and the newer `adblock-fast` both drive a DNS server's
	# blocklist, and both offer a dnsmasq backend that needs more than the base
	# image carries:
	#
	#   dnsmasq-full   the base image ships the plain `dnsmasq` variant, which
	#                  has neither ipset nor nftset support compiled in.  The
	#                  full variant has both and PROVIDES dnsmasq, so it takes
	#                  its place.  nftset additionally needs nftables, which the
	#                  image already has.
	#
	#   ipset          dnsmasq.ipset needs the ipset userspace tool AND the
	#                  ipset netfilter modules.  Without them the LuCI page
	#                  reports "Please note that dnsmasq.ipset is not supported
	#                  on this system." and the option is not offered at all.
	#                  `ipset` pulls kmod-ipt-ipset, libmnl and libipset; the
	#                  kmod is named explicitly because a kernel module may only
	#                  come from this exact kernel build.
	#
	# This is a few tens of KB and it is what makes adblock-fast's recommended
	# dnsmasq.ipset mode work instead of merely warning about it.
	cat >>"$out" <<'EOF'
CONFIG_PACKAGE_dnsmasq-full=y
CONFIG_PACKAGE_ipset=y
CONFIG_PACKAGE_kmod-ipt-ipset=y
EOF

	# eBPF proxy kernel support (Nikki-RS / clash-rs).
	#
	# The TC half of the eBPF datapath attaches cls_bpf/act_bpf programs to a
	# clsact qdisc.  Those come from the kmod-sched-core / kmod-sched-bpf
	# packages emitted further down, so there is no CONFIG_KERNEL_* to add for
	# them: kmod-sched-core's KCONFIG already sets CONFIG_NET_SCH_INGRESS and
	# CONFIG_NET_CLS_ACT, and kmod-sched-bpf sets CONFIG_NET_CLS_BPF /
	# CONFIG_NET_ACT_BPF.
	#
	# The host half — proxy-local and the process lists — is a cgroup BPF hook,
	# and that is the part mainline leaves off: the generic kernel config ships
	# `# CONFIG_CGROUPS is not set`, and CONFIG_CGROUP_BPF sits behind it.  Both
	# are declared OpenWrt symbols (config/Config-kernel.in), so they survive
	# `make defconfig` and the kernel build copies them across.
	#
	# Enabling cgroups adds the default-on controllers (pids, cpuset, cpuacct,
	# memory, ...) to the kernel.  That is a few tens of KB and a kernel ABI
	# change — harmless here, because every kmod in this image is built from the
	# same tree in the same run, which is the only way a kernel module may ever
	# be paired with a kernel.
	if is_true "$ENABLE_EBPF_PROXY_KERNEL"; then
		cat >>"$out" <<'EOF'

# eBPF proxy kernel support (Nikki-RS): cgroup BPF needs cgroups underneath it.
# The TC half rides on kmod-sched-core + kmod-sched-bpf.
CONFIG_KERNEL_CGROUPS=y
CONFIG_KERNEL_CGROUP_BPF=y

# BTF (BPF Type Format) type information.
#
# CONFIG_DEBUG_INFO_BTF has two prerequisites and both have to be satisfied or
# Kconfig silently drops it: `depends on KERNEL_DEBUG_INFO && !KERNEL_DEBUG_INFO_REDUCED`.
# The tree already sets DEBUG_INFO=y, but DEBUG_INFO_REDUCED DEFAULTS TO y, so
# BTF was being dropped without a word and the kernel shipped no BTF.
#
# Turning DEBUG_INFO_REDUCED off is not merely a switch: it makes gcc emit full
# DWARF instead of the reduced structure information, which is what pahole needs
# in order to generate BTF.  That costs real build time and a bigger vmlinux —
# the same trade this project already accepts for the libbpf package.
#
# `select DWARVES` builds the pahole host tool automatically once BTF is on.
#
# Written in kconfig's own spelling — `# … is not set`, not `…=n`.  The `=n`
# form is what made every `make` print "your configuration is out of sync"
# (include/toplevel.mk:262-281 compares `conf --defconfig` output against
# .config), and kernel-defaults.mk:119 copies `# CONFIG_KERNEL_*` lines as well.
# config_disable_symbol() writes it this way after the final defconfig.
# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set
CONFIG_KERNEL_DEBUG_INFO_BTF=y
EOF
	fi
}

append_optional_config() {
	local out="$1"

	cat >>"$out" <<'EOF'

# ------------------------------------------------------ optional services ---
EOF

	if is_true "$ENABLE_UPNP"; then
		cat >>"$out" <<'EOF'
CONFIG_PACKAGE_luci-app-upnp=y
CONFIG_PACKAGE_luci-i18n-upnp-zh-cn=y
CONFIG_PACKAGE_miniupnpd-nftables=y
EOF
	fi

	# Argon theme and its settings page, both cloned into package/ above.
	# Installing the theme is what activates it: it ships
	# root/etc/uci-defaults/30_luci-theme-argon, which points
	# luci.main.mediaurlbase at /luci-static/argon on first boot.
	if is_true "$ENABLE_THEME_ARGON"; then
		cat >>"$out" <<'EOF'
CONFIG_PACKAGE_luci-theme-argon=y
CONFIG_PACKAGE_luci-app-argon-config=y
EOF
	fi

	# Adblock is NOT here.  It used to be, as an unconditional =y behind this
	# switch — which meant turning the switch off removed it from the build
	# entirely instead of leaving it in the repository.  It is emitted through
	# emit_service below, which gives =m when the switch is off and =y when it is
	# on, so the package is always built and the owner chooses.

	# ------------------------------------------------ services: image or repo ---
	# These are the "extras" — a Docker stack, a proxy stack, AdGuardHome.  They
	# are NOT baked into the image by default: they are large, most owners want
	# only one of them, and every one of them can be installed afterwards from
	# the apk repository this same build publishes.
	#
	# `=m` is the mechanism.  OpenWrt builds a `=m` package and drops its .apk in
	# bin/packages/ without installing it into the rootfs — verified on this tree:
	# CONFIG_PACKAGE_jq=m survived defconfig, `make .../jq/compile` produced
	# bin/packages/aarch64_cortex-a53/packages/jq-1.8.2-r1.apk, and no module was
	# installed into the image.  Runtime dependencies are emitted as `=m` too, so
	# the repository stays self-contained and `apk add` resolves.
	#
	# Turning the matching ENABLE_* switch on upgrades the group to `=y`, i.e.
	# installed into the firmware, for anyone who does want it baked in.
	service_pkg_mode="m"
	is_true "$ENABLE_REPO_PACKAGES" || service_pkg_mode="n"

	# emit_service <switch-value> <package>...
	emit_service() {
		local on="$1"
		shift
		local mode="$service_pkg_mode"
		local pkg
		is_true "$on" && mode="y"
		for pkg in "$@"; do
			printf 'CONFIG_PACKAGE_%s=%s\n' "$pkg" "$mode" >>"$out"
			EMITTED_PACKAGES+=("${pkg}=${mode}")
		done
	}

	emit_service "$ENABLE_DOCKERMAN" \
		docker dockerd containerd runc docker-compose \
		luci-app-dockerman luci-i18n-dockerman-zh-cn \
		kmod-fs-cifs kmod-nf-nathelper-extra

	emit_service "$ENABLE_NIKKI" nikki-rs clash-rs luci-app-nikki-rs
	emit_service "$ENABLE_OPENCLASH" luci-app-openclash
	emit_service "$ENABLE_MOSDNS" mosdns luci-app-mosdns
	# ucode-mod-math is a HARD requirement that upstream does not declare.
	# luci-app-homeproxy's LUCI_DEPENDS lists ucode-mod-digest but not math, even
	# though root/etc/homeproxy/scripts/generate_client.uc line 11 does
	# `import { isnan } from 'math'`.  Without it the daemon dies on startup:
	#
	#   Syntax error: Unable to resolve path for module 'math'
	#   Error: failed to generate client configuration.
	#
	# Reported from a real device.  ucode-mod-math has no dependencies of its own,
	# so there is nothing to hold it back.
	#
	# ip-full and kmod-tun are what the LuCI page itself asks for before TUN mode
	# can be switched on ("you need to install ip-full and kmod-tun").  ip-full
	# replaces ip-tiny, which the base image selects; ip-tiny is turned off below
	# so the two do not collide.
	# ip-full conflicts with the ip-tiny the base image pulls in.
	printf 'CONFIG_PACKAGE_ip-tiny=n\n' >>"$out"

	# Mesh: the front-end plus the DAWN / batman-adv stack it drives.  DAWN is a
	# decentralised WiFi controller and batman-adv carries the mesh links; both
	# are in the official feeds.  luci-compat is what lets the Lua-era pages
	# (this one and SSR-Plus) render at all under mainline's JS LuCI.
	emit_service "$ENABLE_EASYMESH" \
		luci-app-easymesh dawn batctl-default kmod-batman-adv kmod-cfg80211 \
		luci-compat

	# Repository only, hence the empty switch — see the note on the block above.
	#
	# The shadowsocks-libev tools are back in this list, under their real
	# subpackage names.  The package was first removed two commits ago as an
	# undiagnosable CI blocker — "ERROR: package/luci-app-ssr-plus/
	# shadowsocks-libev failed to build", with no reason in the log.  That
	# failure was never a compile error: it was a PKG_MIRROR_HASH mismatch in
	# the *download* stage, and the compile failed a few seconds later only
	# because there was no source tree.  The real cause is fixed in
	# fix_mirror_hashes, the download and compile stages both pass now, and a
	# workaround kept for a problem that no longer exists is just a missing
	# package.
	#
	# What is emitted are the real subpackages.  The bare `shadowsocks-libev`
	# (and the bare `shadowsocksr-libev`, `simple-obfs`) was never a package —
	# those are helloworld *directory* names — so the CONFIG lines for them were
	# dropped by defconfig on every build without a word, and the old claim
	# "the repository carries the config helpers and the tools" was never
	# actually true.  HiJpass pulls ss-local and ss-server anyway; naming every
	# variant here makes them installable standalone, and the existence check in
	# verify_config keeps the list honest against upstream.
	#
	# SSR-Plus uses `select`, not `depends`, for the cores its INCLUDE_* options
	# cover.  A select forces its target to =y even when the selecting package is
	# only =m, so leaving those options at their aarch64 defaults would install
	# mihomo, 3proxy, chinadns-ng and v2ray-geoip into the image — and
	# dnsmasq-full, which replaces the dnsmasq the base image ships — while the
	# app itself stayed in the repository.  Dependencies in the image and the
	# package that needs them in the repository is the worst of both.
	#
	# They are therefore turned off and the cores are emitted here as =m
	# alongside every other proxy core, so `apk add` finds them all.
	# `gn` is deliberately NOT emitted.  It is a HOST-ONLY build tool
	# (PKG_HOST_ONLY:=1, BUILDONLY:=1 in the helloworld tree): OpenWrt builds it
	# automatically when a package declares `PKG_BUILD_DEPENDS:=gn/host`, and
	# BUILDONLY means kconfig never offers a target symbol for it at all.  Asking
	# for CONFIG_PACKAGE_gn could therefore never take effect — it was silently
	# dropped on every build, which the emitted-package survival check in
	# verify_config now reports by name instead of leaving to a repository that
	# is quietly one package short.
	emit_service "" \
		luci-app-ssr-plus luci-i18n-ssr-plus-zh-cn \
		chinadns-ng dns2socks dns2tcp ipt2socks redsocks2 \
		tcping shadow-tls tuic-client v2ray-plugin xray-plugin \
		lua-neturl naiveproxy \
		shadowsocks-libev-config shadowsocks-libev-ss-local \
		shadowsocks-libev-ss-redir shadowsocks-libev-ss-server \
		shadowsocks-libev-ss-tunnel shadowsocks-libev-ss-rules \
		3proxy v2ray-geoip v2ray-geosite \
		shadowsocksr-libev-ssr-local shadowsocksr-libev-ssr-redir

	# The INCLUDE_* switches themselves.  Off, so the selects above cannot fire.
	printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Http_Proxy=n\n' >>"$out"
	printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_ChinaDNS_NG=n\n' >>"$out"
	printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Mihomo=n\n' >>"$out"
	printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_ShadowsocksR_Libev_Client=n\n' >>"$out"
	printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_Kcptun=n\n' >>"$out"
	printf 'CONFIG_PACKAGE_luci-app-ssr-plus_INCLUDE_GeoData=n\n' >>"$out"

	emit_service "$ENABLE_ADBLOCK" \
		adblock luci-app-adblock luci-i18n-adblock-zh-cn

	# adblock-fast — the modern, ucode-based implementation.  It is built into
	# the repository whether or not ENABLE_ADBLOCK is on: the switch installs the
	# classic adblock into the image, and this one stays installable so the owner
	# can choose.  `luci-app-adblock-fast` pulls adblock-fast and rpcd-mod-ucode.
	#
	# The four tools are adblock-fast's *recommended* packages, not hard
	# dependencies: it probes /usr/sbin/gawk and /usr/libexec/{grep-gnu,
	# sed-gnu,sort-coreutils} and warns when they are absent, even though busybox
	# provides awk/grep/sed/sort.  Putting them in the repository is what makes
	# the `apk add` its warning suggests actually succeed.  gawk and
	# coreutils-sort already arrive as hard dependencies of the classic adblock
	# package; all four are named here so the repository stays complete even if
	# that package is ever dropped.
	emit_service "" \
		adblock-fast luci-app-adblock-fast luci-i18n-adblock-fast-zh-cn \
		gawk grep sed coreutils-sort

	# HomeProxy: the LuCI app stays in the repository, but its *dependencies* are
	# installed into the image.
	#
	# That split is deliberate and comes from a real device.  With the app and
	# every dependency left as `=m`, installing it looked like this:
	#
	#   apk add luci-app-homeproxy
	#   ERROR: wget: exited with error 4
	#   ERROR: kmod-tun-6.18.44-r1: unexpected end of file
	#   ...
	#   To enable Tun support, you need to install ip-full and kmod-tun.
	#
	# Two things went wrong there.  kmod-tun is a KERNEL module, so it has to
	# come from a repository built against this exact kernel; the only other
	# source configured in the image is downloads.openwrt.org/snapshots, whose
	# kmods carry a different vermagic AND whose files disappear as soon as the
	# snapshot moves on — so that download can only fail.  And ip-full is what
	# HomeProxy's own page checks for before it will offer TUN mode at all.
	#
	# Both are small (kmod-tun is ~20 KB, ip-full ~200 KB), and sing-box is the
	# core the app needs: it is also the one package this project PINS
	# (pinned by pin_sing_box, 1.12.25) because 1.14 dropped the legacy inbound fields
	# HomeProxy still writes.  A pin only holds if we control which version gets
	# installed, and apk resolves dependencies to the HIGHEST version across all
	# configured repositories — so leaving sing-box in the repository alone means
	# apk would happily fetch 1.14 from the snapshot mirror and break HomeProxy.
	# Installing it here fixes the version and removes a ~15 MB download from the
	# user's install.
	emit_service "$ENABLE_HOMEPROXY" \
		luci-app-homeproxy luci-i18n-homeproxy-zh-cn
	emit_service true \
		sing-box ucode-mod-math ip-full kmod-tun

	# AdGuardHome and its LuCI app are in the official feeds, so this needs no
	# clone at all.
	emit_service "$ENABLE_ADGUARDHOME" \
		adguardhome luci-app-adguardhome luci-i18n-adguardhome-zh-cn

	# ------------------------------------------- proxy ecosystem kmod support ---
	# PassWall, PassWall2, SSR-Plus, HomeProxy, OpenClash, Nikki-RS, Momo,
	# FullCombo Shark!, luci-xray, NeKoBox, Daed, HiJpass and v2rayA all redirect
	# traffic through the same handful of kernel facilities: nftables
	# tproxy/socket, the legacy iptables equivalents, tun/inet-diag for the
	# userspace tunnels, the NAT helper and traffic-control modules for the
	# rest, and — for Nikki-RS and Daed — the TC eBPF classifier/action.
	#
	# These go INTO THE IMAGE (`=y`), not merely into the repository.
	#
	# They used to be `=m`, on the reasoning that a user who `apk add`s a frontend
	# gets them from our repository.  A real device showed why that is not good
	# enough: a kmod can only come from a repository built against this exact
	# kernel, and the other source configured in the image is
	# downloads.openwrt.org/snapshots — whose kmods carry a different vermagic
	# and whose files vanish as soon as the snapshot moves.  So the install fails:
	#
	#   ERROR: kmod-tun-6.18.44-r1: unexpected end of file
	#
	# Every module here is a few tens of KB, so carrying them always costs
	# well under a megabyte and removes the whole class of failure.  `=y` can
	# only ever promote a symbol, never demote one, so it is also free of the
	# hazard this list used to warn about (writing `=m` for something the base
	# system already builds as `=y` would remove it from the image).
	#
	# `kmod-xdp-sockets-diag` is deliberately NOT here even though the wider
	# module list suggests it: it depends on KERNEL_XDP_SOCKETS, which this
	# kernel does not set, so the symbol is dropped by defconfig regardless.
	# Only Daed wants it, and only in its README rather than its Makefile, so
	# `apk add daed` would not pull it either way.  Turning the kernel option on
	# changes the kernel ABI and forces a full rebuild; see
	# ENABLE_EBPF_PROXY_KERNEL for that decision.  Nikki-RS does not want
	# AF_XDP, so its eBPF support does not require it either.
	#
	# kmod-veth is the eBPF datapath's load-bearing module.  Nikki-RS's eBPF
	# manager builds dae0 <-> dae0peer as a link pair: it prefers the L2 netkit
	# driver and falls back to veth, and this kernel leaves CONFIG_NETKIT off, so
	# veth is the only path.  Without the module `RTM_NEWLINK` fails with
	# EOPNOTSUPP and clash-rs stops at startup with
	#
	#   failed to initialize eBPF inbound: IO error: Not supported (os error 95)
	#
	# so it must be IN the image, not merely built into the repository.
	emit_service true \
		kmod-netlink-diag \
		kmod-nf-nathelper \
		kmod-macvlan \
		kmod-sched-core \
		kmod-ifb \
		kmod-tcp-bbr \
		kmod-tun \
		kmod-inet-diag \
		kmod-dummy \
		kmod-veth

	# Found by auditing the proxy packages' Makefiles rather than by guessing:
	#   kmod-nft-queue            HomeProxy (VIKINGYFY variant) uses nft queue
	#                             rather than tproxy; pulls kmod-nfnetlink-queue
	#   kmod-sched-bpf            Daed traffic shaping AND Nikki-RS's eBPF fast
	#                             path (cls_bpf + act_bpf are the TC hooks the
	#                             eBPF manager attaches); kmod-sched-core brings
	#                             the clsact qdisc (NET_SCH_INGRESS) and
	#                             NET_CLS_ACT those two depend on
	#   kmod-ipt-tproxy           OpenClash's firewall3 path and the fw3 branch
	#   kmod-ipt-conntrack-extra  of ttimasdf's luci-app-xray
	#   kmod-ipt-filter
	#
	# `kmod-lib-crc32c` is NOT in the list, and two independent audits disagreed
	# about it, so here is the settled answer.  Its Kconfig is
	# `depends on LINUX_6_12`, and this target sets CONFIG_LINUX_6_18, so the
	# symbol cannot be selected at all — defconfig drops it no matter what is
	# asked for.  It is also unnecessary: the kernel is built with
	# CONFIG_NET_CRC32C=y and CONFIG_CRYPTO_CRC32C=y, i.e. CRC32C is already
	# there, and the module package only exists for 6.12 where it evidently is
	# not.  `kmod-nft-core`'s `select PACKAGE_kmod-lib-crc32c if LINUX_6_12`
	# therefore does not fire for this build, which is correct rather than a gap.
	#
	# Into the image, for the same reason as the block above.
	emit_service true \
		kmod-nft-queue \
		kmod-nfnetlink-queue \
		kmod-sched-bpf \
		kmod-ipt-tproxy \
		kmod-ipt-conntrack-extra \
		kmod-ipt-filter

	# ------------------------------------------- third-party proxy frontends ---
	# Built into the repository, never installed.  Package names are taken from
	# the build system's own tmp/.packageinfo rather than guessed from the
	# Makefiles: these are LuCI apps whose package name comes from the directory,
	# so grepping for `define Package/` finds nothing.
	#
	# The daemon, its LuCI app AND its Chinese translation are all listed.  A user
	# who runs `apk add luci-app-passwall` and gets a UI with no Chinese is the
	# failure this prevents -- upstream ships the translation as its own package
	# and nothing pulls it in automatically.
	#
	# luci-theme-spectra is deliberately NOT in this list.  Its Makefile declares
	# LUCI_DEPENDS:=+curl +php8 +php8-cgi +php8-mod-curl +php8-mod-zip
	# +php8-mod-mbstring +ffmpeg on a pure CSS/JS theme, and ffmpeg alone measured
	# ~72 minutes of a 211-minute CI build — 34% of the whole run — for a package
	# this project never promises (it is not in the README and nothing selects
	# it).  Leaving it out removes that leg entirely.  luci-app-nekobox is
	# unaffected: its own UI fetches the theme at runtime if a user asks for it.
	emit_service "" \
		luci-app-passwall luci-i18n-passwall-zh-cn \
		luci-app-passwall2 luci-i18n-passwall2-zh-cn \
		luci-app-momo luci-i18n-momo-zh-cn momo \
		luci-app-fchomo luci-i18n-fchomo-zh-cn mihomo \
		luci-app-nekobox \
		luci-app-xray luci-app-xray-geodata luci-app-xray-status \
		luci-app-hijpass luci-i18n-hijpass-zh-cn \
		v2raya luci-app-v2raya

	# php8 must be requested EXPLICITLY, or luci-app-nekobox silently disappears.
	#
	# This is a Kconfig recursive-dependency trap, and it fails in the worst way:
	# no error, no warning naming the package, just a missing symbol.
	#
	# nekobox's Makefile carries `+php8 +php8-cgi +php8-mod-curl
	# +php8-mod-intl`.  The last one pulls the php8 feed's `PHP8_INTL` symbol,
	# which is `depends on PACKAGE_php8` — while nekobox itself `select`s php8.
	# Kconfig reports the loop,
	#
	#   symbol PACKAGE_php8 is selected by PACKAGE_luci-app-nekobox
	#   symbol PACKAGE_luci-app-nekobox depends on PHP8_INTL
	#   symbol PHP8_INTL depends on PACKAGE_php8
	#
	# and resolves it by dropping PACKAGE_php8.  That takes nekobox with it,
	# because by then its own `depends on PACKAGE_php8` cannot be satisfied.
	# Measured on this tree: with only the upstream DEPENDS, `make defconfig`
	# leaves `# CONFIG_PACKAGE_php8 is not set` and NO luci-app-nekobox symbol
	# at all, so the package is never built and the publish gate fails with
	#
	#   FAIL  luci-app-nekobox is not in the built repository
	#
	# The loop is only *reported* once php8 is on; nothing is dropped.  So the
	# fix is to request php8 (and the modules nekobox loads at runtime) from
	# here rather than relying on the package's own select.  Note this trap was
	# latent for a long time: a stale tmp/.config-package.in masked it until
	# prune_dangling_depends began invalidating that cache.
	emit_service "" \
		php8 php8-cgi php8-mod-curl php8-mod-intl

	# Cores and helpers PassWall/PassWall2/HiJpass need that the official feeds do
	# not carry, from the pruned openwrt-passwall-packages checkout.
	emit_service "" \
		chinadns-ng dns2socks geoview hysteria ipt2socks naiveproxy \
		shadow-tls tcping v2ray-plugin xray-plugin \
		shadowsocks-rust-sslocal shadowsocks-rust-ssserver \
		shadowsocksr-libev-ssr-local shadowsocksr-libev-ssr-redir \
		shadowsocksr-libev-ssr-server \
		simple-obfs-client simple-obfs-server

	# Translations for the frontends that were already listed.  Some arrive on
	# their own because luci.mk selects the configured language, but naming them
	# is what turns "the Chinese UI is present" into a checked property.
	emit_service "" \
		luci-i18n-nikki-rs-zh-cn luci-i18n-mosdns-zh-cn luci-i18n-homeproxy-zh-cn

	return 0
}

build_required_packages() {
	REQUIRED_PACKAGES=()
	REPO_PACKAGES=(
		luci
		luci-base
		luci-ssl
		luci-mod-admin-full
		luci-app-firewall
		luci-app-package-manager
		luci-i18n-base-zh-cn
	)
	is_true "$ENABLE_FANCONTROL" && REQUIRED_PACKAGES+=(luci-app-h5000m-fancontrol kmod-hwmon-pwmfan)
	is_true "$ENABLE_NETMODE" && REQUIRED_PACKAGES+=(luci-app-h5000m-netmode)
	is_true "$ENABLE_WWAND" && REQUIRED_PACKAGES+=(wwand wwand-qmi wwand-ncm wwand-mbim luci-app-wwand luci-proto-wwand)
	is_true "$ENABLE_MT5700M" && REQUIRED_PACKAGES+=(luci-app-mt5700m ubus-at-daemon sms-tool_q)
	is_true "$ENABLE_THEME_ARGON" && REQUIRED_PACKAGES+=(luci-theme-argon luci-app-argon-config)
	REQUIRED_PACKAGES+=(h5000m-integration luci-app-h5000m-accel kmod-tcp-bbr
		kmod-nft-socket kmod-nft-tproxy
		# kmod-veth carries the Nikki-RS eBPF datapath's dae0/dae0peer link
		# pair; without it clash-rs fails at startup with EOPNOTSUPP.  Verified
		# like any other in-image kmod so a defconfig that drops it is fatal.
		kmod-veth
		# firewall4 and nftables-json are required, not implied: they are
		# the userspace half of fullcone, and the acceleration page writes
		# its `fullcone` option into firewall4's config.  A defconfig that
		# dropped them would leave a page whose switch changes nothing.
		#
		# The symbol is nftables-json, not nftables — `nftables` is only a
		# PROVIDES alias, so CONFIG_PACKAGE_nftables never exists in .config
		# and listing it here would fail every build.
		firewall4 nftables-json kmod-nft-fullcone)
	# Adblock DNS backends.  dnsmasq-full (ipset + nftset compiled in) plus the
	# ipset tool and its netfilter modules are what make `dnsmasq.ipset` an
	# offered mode in the adblock / adblock-fast LuCI pages instead of a
	# "not supported on this system" note.  They are checked here so a defconfig
	# that silently drops one of them fails the build rather than shipping a
	# feature that is switched off.
	REQUIRED_PACKAGES+=(dnsmasq-full ipset kmod-ipt-ipset)
	is_true "$ENABLE_REPO_PACKAGES" && REPO_PACKAGES+=(luci-app-ssr-plus chinadns-ng
		adblock-fast luci-app-adblock-fast gawk grep sed coreutils-sort)

	# Optional switches are verified too, and for a specific reason: `make
	# defconfig` exits 0 even when a requested package does not exist, it just
	# drops the symbol.  Measured: feeding it the 30 package names the reference
	# harness used but mainline lacks left 20 of them silently absent and
	# produced no diagnostic naming any of them.  Without these entries a typo
	# in a package name, or an upstream package being removed, would ship a
	# firmware that quietly lacks the feature the switch promised.
	is_true "$ENABLE_DOCKERMAN" && REQUIRED_PACKAGES+=(docker dockerd containerd runc luci-app-dockerman)
	is_true "$ENABLE_NIKKI" && REQUIRED_PACKAGES+=(nikki-rs clash-rs luci-app-nikki-rs)
	is_true "$ENABLE_OPENCLASH" && REQUIRED_PACKAGES+=(luci-app-openclash)
	is_true "$ENABLE_MOSDNS" && REQUIRED_PACKAGES+=(mosdns luci-app-mosdns)
	# The ucode module and the two TUN packages are listed here too: a
	# configuration that drops them builds a HomeProxy that cannot start, and
	# `make defconfig` drops requests silently rather than failing.
	is_true "$ENABLE_HOMEPROXY" && REQUIRED_PACKAGES+=(luci-app-homeproxy ucode-mod-math ip-full kmod-tun)
	# Mesh and SSR-Plus.  Both are Lua-era LuCI apps, so luci-compat is not
	# optional: without it the pages do not render under mainline's JS LuCI.
	is_true "$ENABLE_EASYMESH" && REQUIRED_PACKAGES+=(luci-app-easymesh dawn batctl-default kmod-batman-adv luci-compat)
	is_true "$ENABLE_ADGUARDHOME" && REQUIRED_PACKAGES+=(adguardhome luci-app-adguardhome)
	is_true "$ENABLE_UPNP" && REQUIRED_PACKAGES+=(luci-app-upnp miniupnpd-nftables)
	is_true "$ENABLE_ADBLOCK" && REQUIRED_PACKAGES+=(adblock luci-app-adblock)

	# Required, not cosmetic.  Every line above is `is_true X && ...`, so when
	# the LAST switch is off the final statement returns 1 and — because this
	# function is called as a plain statement under `set -e` — the whole build
	# dies with no message at all.  Before the optional packages were added here
	# the last line was an unconditional `REQUIRED_PACKAGES+=(...)`, which hid
	# the trap.  It surfaced as the `minimal` coverage profile failing right
	# after the second defconfig with a log that simply stopped.
	return 0
}

# Packages that should be there but whose absence is only worth a warning: the
# translation sub-packages generated by luci.mk from a plugin's po/ tree.  Their
# exact name depends on LuCI's language-suffix mapping, so a rename upstream
# must not fail an otherwise good firmware.
build_expected_packages() {
	EXPECTED_PACKAGES=()
	is_true "$ENABLE_FANCONTROL" && EXPECTED_PACKAGES+=(luci-i18n-h5000m-fancontrol-zh-cn)
	is_true "$ENABLE_NETMODE" && EXPECTED_PACKAGES+=(luci-i18n-h5000m-netmode-zh-cn)
	is_true "$ENABLE_UPNP" && EXPECTED_PACKAGES+=(luci-i18n-upnp-zh-cn)
	is_true "$ENABLE_ADBLOCK" && EXPECTED_PACKAGES+=(luci-i18n-adblock-zh-cn)
	return 0
}

configure_build() {
	cd "$SRC"

	prepare_config_stage

	log "Writing .config"
	cp -f "${ROOT_DIR}/configs/h5000m.config" .config
	printf '\n' >>.config
	append_board_stack_config .config
	append_optional_config .config

	log "Running defconfig"
	# Keep defconfig's stderr: this is where OpenWrt reports
	# "WARNING: Makefile ... has a dependency on X, which does not exist" for
	# every package in the tree, and the audit below needs to see them.
	run_with_timeout "$CONFIG_TIMEOUT" make defconfig 2>&1 | tee -a "$LOG_FILE" ||
		die "make defconfig failed"

	# defconfig silently drops symbols whose dependencies were not satisfied.
	# Re-assert the ones this image is defined by, then fold the result again.
	#
	# The language gate has to be re-asserted with the packages: every
	# luci-i18n-<app>-zh-cn package defaults to LUCI_LANG_zh_Hans, so if a
	# defconfig pass drops the language the translations silently disappear even
	# though each app is still enabled.
	config_set_symbol "CONFIG_LUCI_LANG_zh_Hans" "y"

	# Re-asserted for the same reason as the language: defconfig regenerates the
	# feed symbols, and losing this one puts a URL that does not exist back into
	# the image's apk sources, where it makes every `apk update` on the device
	# fail.  See the note in configs/h5000m.config.
	config_set_symbol "CONFIG_FEED_wwand" "m"

	build_required_packages
	local pkg
	for pkg in "${REQUIRED_PACKAGES[@]}"; do
		config_enable "$pkg"
	done
	run_with_timeout "$CONFIG_TIMEOUT" make defconfig 2>&1 | tee -a "$LOG_FILE" ||
		die "second make defconfig failed"

	# Kernel symbols are read out of .config by the kernel build (see
	# include/kernel-defaults.mk: an `awk` copies every CONFIG_KERNEL_* line
	# across with the prefix stripped), so writing them after the final
	# defconfig is enough — and it is necessary, because defconfig is free to
	# drop a symbol whose parent it did not see in the same pass.  The eBPF
	# kernel options are the Nikki-RS fast path's hard requirement; a firmware
	# that ships the app without them would have an eBPF switch that fails at
	# runtime with no hint as to why.
	if is_true "$ENABLE_EBPF_PROXY_KERNEL"; then
		config_set_symbol "CONFIG_KERNEL_CGROUPS" "y"
		config_set_symbol "CONFIG_KERNEL_CGROUP_BPF" "y"
		# DEBUG_INFO_REDUCED defaults to y, and KERNEL_DEBUG_INFO_BTF is
		# `depends on KERNEL_DEBUG_INFO && !KERNEL_DEBUG_INFO_REDUCED` — so
		# without turning it off first, defconfig drops BTF silently and the
		# kernel ships without type information.  Order matters, and both are
		# re-asserted here for the same reason as the cgroup pair above.
		config_set_symbol "CONFIG_KERNEL_DEBUG_INFO" "y"
		config_disable_symbol "CONFIG_KERNEL_DEBUG_INFO_REDUCED"
		config_set_symbol "CONFIG_KERNEL_DEBUG_INFO_BTF" "y"
	fi

	# ccache last, and after defconfig rather than in the seed, because its
	# Kconfig is `bool "Use ccache" if DEVEL` and defconfig drops it whenever
	# DEVEL is unset.  Turning DEVEL on instead would pull in debug information
	# and cost more build time than the cache saves.  rules.mk only tests
	# `ifneq ($(CONFIG_CCACHE),)`, so a value written after defconfig is enough.
	# That is what makes the CI ccache cache actually fill: without it every run
	# restored an empty directory and rebuilt everything.
	config_set_symbol "CONFIG_CCACHE" "y"

	# SSR-Plus is a repository package, like every other proxy front-end, but
	# defconfig promotes it to =y on its own.  A =y app pulls nothing, so the
	# image would grow by an app whose cores are only in the repository — the
	# front-end installed with no backend, which is the one combination that
	# helps nobody.  Forced back to =m after the final defconfig, the same way
	# the feed and ccache symbols above are.
	#
	# ONLY when the repository is actually being built.  With
	# ENABLE_REPO_PACKAGES=false every front-end is emitted as =n, and forcing
	# this one back to =m makes kconfig resolve its runtime DEPENDS
	# (`+xray-core +mihomo +coreutils-timeout`, injected by
	# ensure_frontend_cores) to =m as well — 17 symbols that the emit lists had
	# just written as =n.  canonicalise_config then reports every one of them:
	#
	#   .config and defconfig disagree about: CONFIG_PACKAGE_xray-core=m
	#   … 17 .config value(s) disagree with defconfig
	#
	# Measured on run 46200856747, whose only non-default input was
	# build_repo=false.  The guard is what makes that combination buildable.
	if is_true "$ENABLE_REPO_PACKAGES"; then
		config_set_symbol "CONFIG_PACKAGE_luci-app-ssr-plus" "m"
	fi

	# Last write wins nowhere: everything below only removes a duplicate
	# spelling or adds symbols this config never mentioned, so the values set
	# above survive byte for byte.
	canonicalise_config
}

# OpenWrt gates .config on $(STAGING_DIR_HOST)/.prereq-build, whose recipe runs
# the *full* host prerequisite check — including tools such as unzip and rsync
# that only a compile needs.  Configuring a tree compiles nothing, so for
# --prepare-only / --config-only we satisfy that stamp directly and let a config
# change be linted on a lightweight host.  A real build always goes through the
# real gate, so a genuinely under-provisioned build host still fails early.
prepare_config_stage() {
	local stamp

	if ! is_true "$CONFIG_ONLY" && ! is_true "$PREPARE_ONLY"; then
		return 0
	fi

	stamp="${SRC}/staging_dir/host/.prereq-build"
	mkdir -p "$(dirname "$stamp")"
	touch "$stamp"

	log "Configuration stage: host prerequisite gate satisfied directly (nothing is compiled)"

	# Drop the package scan cache.
	#
	# include/scan.mk decides staleness from MTIMES and from a stamp that covers
	# only the FILELIST of package directories, while normalize_source_mtimes()
	# deliberately rewrites every source mtime to a content-derived value.  A
	# re-cloned or re-installed package can therefore sit behind a cached
	# tmp/.packageinfo that predates it, and the merge that builds it is
	#
	#   -cat $(FILELIST) | ... | xargs cat > $@ 2>/dev/null
	#
	# — a MISSING or empty chunk silently subtracts a whole directory without a
	# single log line.  defconfig then rewrites .config without those packages
	# and still exits 0, which is exactly how the `minimal` and `all-optional`
	# profiles lost luci-theme-argon, mosdns, easymesh and chinadns-ng while the
	# two profiles before them passed.  The configuration stage compiles
	# nothing, so paying for one honest rescan here is the cheap side of the
	# trade: correctness over a cache that cannot be trusted across a re-clone.
	local cache
	for cache in "${SRC}"/tmp/info/.packageinfo-* "${SRC}"/tmp/info/.files-packageinfo-* \
		"${SRC}/tmp/.packageinfo" "${SRC}/tmp/.config-package.in"; do
		[ -e "$cache" ] || continue
		rm -f "$cache"
	done
	log "Dropped the package scan cache — tmp/.packageinfo is rebuilt from the current package/ tree"
}

config_symbol_is_set() {
	grep -q "^CONFIG_PACKAGE_$1=y$" "$SRC/.config"
}

# Repository packages are legitimately =m, so the =y test above would report them
# as dropped.  =m proves the symbol survived defconfig just as well; what it does
# not prove is that the package is installed, which is exactly the distinction
# between the two lists.
config_symbol_present() {
	grep -qE "^CONFIG_PACKAGE_$1=[ym]$" "$SRC/.config"
}

# A package emitted as `=m` (repository only) must not come out of defconfig as
# `=y`.  The image would then carry a front-end whose core lives only in the
# repository — the panel installs and cannot start a node, the exact failure
# this project has already shipped once — and for adblock / homeproxy it would
# silently break the documented default that they are NOT built in.  defconfig
# promotes symbols on its own when something selects them (it did exactly that
# to luci-app-ssr-plus), so this is checked rather than assumed.
assert_repo_only() {
	grep -q "^CONFIG_PACKAGE_$1=y$" "$SRC/.config" &&
		die "$1 was promoted to =y by defconfig — the image must not carry repository-only packages. Find the new select that pulls it in and turn it off."
	return 0
}

# Say WHICH layer lost a package.  The bare "did not survive defconfig" line
# only describes the last of three, and the middle one is silent: a package can
# be missing from the merged scan output (tmp/.packageinfo), missing from the
# Kconfig that output produces (tmp/.config-package.in), or present in the
# Kconfig and still switched off by defconfig.  include/scan.mk merges chunks
# with `xargs cat > $@ 2>/dev/null`, so a missing chunk subtracts a whole
# directory without logging anything — without this the next reader is left to
# guess, which is how a config regression gets re-diagnosed from scratch.
diagnose_missing_package() {
	local pkg="$1" dirs found="" dir

	# A package's Makefile lives in a directory named after it: either a real
	# clone under package/<pkg> or a feed symlink under package/feeds/*/<pkg>.
	dirs="$(cd "$SRC" 2>/dev/null && find package -maxdepth 3 -type d -name "$pkg" 2>/dev/null | head -n 3)"

	if grep -q "^config PACKAGE_${pkg}\$" "${SRC}/tmp/.config-package.in" 2>/dev/null; then
		warn "  ${pkg}: it IS in the Kconfig (tmp/.config-package.in) and defconfig still turned it off — look for a select/dependency conflict"
		return 0
	fi

	while IFS= read -r dir; do
		[ -n "$dir" ] || continue
		if grep -q "^Source-Makefile: ${dir}/Makefile\$" "${SRC}/tmp/.packageinfo" 2>/dev/null; then
			found="$dir"
			break
		fi
	done <<<"$dirs"

	if [ -n "$found" ]; then
		warn "  ${pkg}: in tmp/.packageinfo as ${found} but missing from tmp/.config-package.in — package-metadata dropped it"
	elif [ -n "$dirs" ]; then
		warn "  ${pkg}: on disk at $(printf '%s' "$dirs" | head -n 1) but ABSENT from tmp/.packageinfo — the package scan missed it (see logs/package/<dir>/dump.txt)"
	else
		warn "  ${pkg}: not on disk anywhere under package/ — nothing cloned or installed it"
	fi
	return 0
}

verify_config() {
	local pkg fe entry checked missing=()

	build_required_packages
	for pkg in "${REQUIRED_PACKAGES[@]}"; do
		config_symbol_is_set "$pkg" || missing+=("$pkg")
	done
	for pkg in "${REPO_PACKAGES[@]:-}"; do
		config_symbol_present "$pkg" || missing+=("$pkg")
	done

	if [ "${#missing[@]}" -gt 0 ]; then
		printf '\n' >&2
		for pkg in "${missing[@]}"; do
			warn "required package did not survive defconfig: ${pkg}"
			diagnose_missing_package "$pkg"
		done
		die "Configuration is missing required packages — refusing to build a firmware without ${missing[*]}"
	fi

	# Board target must be the H5000M, not a generic filogic profile.
	grep -q "^CONFIG_TARGET_${TARGET_BOARD}_${TARGET_SUBTARGET}_DEVICE_${TARGET_PROFILE}=y$" "$SRC/.config" ||
		die "target profile ${TARGET_PROFILE} is not selected in .config"

	# The eBPF proxy's kernel half.  Checked here rather than only written in
	# append_board_stack_config because this is the one part of the eBPF
	# datapath that mainline leaves off, and a silently dropped symbol would
	# turn the Nikki-RS eBPF page into a switch that cannot work.
	if is_true "$ENABLE_EBPF_PROXY_KERNEL"; then
		grep -q '^CONFIG_KERNEL_CGROUPS=y$' "$SRC/.config" ||
			die "CONFIG_KERNEL_CGROUPS was dropped — the eBPF proxy's cgroup half cannot work"
		grep -q '^CONFIG_KERNEL_CGROUP_BPF=y$' "$SRC/.config" ||
			die "CONFIG_KERNEL_CGROUP_BPF was dropped — the eBPF proxy's cgroup half cannot work"
		# BTF rides on these two: KERNEL_DEBUG_INFO_BTF is
		# `depends on KERNEL_DEBUG_INFO && !KERNEL_DEBUG_INFO_REDUCED`, and
		# DEBUG_INFO_REDUCED defaults to y — a defconfig that re-enabled it
		# would drop BTF without any other symptom, so all three are asserted.
		grep -q '^CONFIG_KERNEL_DEBUG_INFO=y$' "$SRC/.config" ||
			die "CONFIG_KERNEL_DEBUG_INFO was dropped — CONFIG_DEBUG_INFO_BTF cannot be generated without full debug info"
		# The off symbol is asserted in kconfig's own spelling.  A `=n` line
		# would still be "off" for rules.mk, but it is not what kconfig
		# writes, so include/toplevel.mk would report the tree out of sync on
		# every make invocation — see config_disable_symbol().
		grep -q '^# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set$' "$SRC/.config" ||
			die "CONFIG_KERNEL_DEBUG_INFO_REDUCED is not explicitly off — it defaults to y and silently disables CONFIG_DEBUG_INFO_BTF"
		grep -q '^CONFIG_KERNEL_DEBUG_INFO_BTF=y$' "$SRC/.config" ||
			die "CONFIG_KERNEL_DEBUG_INFO_BTF was dropped — the kernel would ship no BTF type information"
		for pkg in kmod-sched-core kmod-sched-bpf; do
			config_symbol_is_set "$pkg" ||
				die "${pkg} is not in the image — the eBPF proxy's TC half cannot work"
		done
	fi

	# Front-ends and services that belong to the repository must still be there
	# after the final defconfig — see assert_repo_only.  The unconditional
	# front-ends first, then each optional service whose switch is off.
	for fe in luci-app-passwall luci-app-passwall2 luci-app-ssr-plus \
		luci-app-momo luci-app-fchomo luci-app-nekobox luci-app-xray \
		luci-app-hijpass luci-app-v2raya luci-app-adblock-fast; do
		assert_repo_only "$fe"
	done
	is_true "$ENABLE_HOMEPROXY" || assert_repo_only luci-app-homeproxy
	is_true "$ENABLE_ADBLOCK" || {
		assert_repo_only adblock
		assert_repo_only luci-app-adblock
	}
	is_true "$ENABLE_OPENCLASH" || assert_repo_only luci-app-openclash
	is_true "$ENABLE_ADGUARDHOME" || {
		assert_repo_only adguardhome
		assert_repo_only luci-app-adguardhome
	}
	is_true "$ENABLE_DOCKERMAN" || {
		assert_repo_only docker
		assert_repo_only luci-app-dockerman
	}
	is_true "$ENABLE_NIKKI" || {
		assert_repo_only nikki-rs
		assert_repo_only clash-rs
	}

	# Every name emit_service wrote as `=m` or `=y` has to be a real package.
	# defconfig drops an unknown CONFIG_PACKAGE_x line with exit 0 and no
	# diagnostic, so an upstream rename would otherwise shrink the repository
	# while every check above stayed green.  tmp/.packageinfo is the build
	# system's own package list — the same source the emit lists were taken
	# from.  `=n` entries are skipped: they are "keep this out" declarations, and
	# when the repository is off the trees defining them are not installed.
	if [ -s "${SRC}/tmp/.packageinfo" ]; then
		checked=0
		for entry in ${EMITTED_PACKAGES[@]+"${EMITTED_PACKAGES[@]}"}; do
			pkg="${entry%%=*}"
			if [ "${entry##*=}" = "n" ]; then
				continue
			fi
			checked=$((checked + 1))
			grep -qFx "Package: ${pkg}" "${SRC}/tmp/.packageinfo" ||
				die "emit_service wrote CONFIG_PACKAGE_${pkg}, but no package by that name exists — upstream renamed or removed it; update the emit lists in scripts/local-build.sh"
		done
		log "Verified ${checked} emitted package names exist upstream"
	else
		warn "no ${SRC}/tmp/.packageinfo — skipping the emitted-package existence check"
	fi

	# …and every one of them has to SURVIVE defconfig.
	#
	# Existing in .packageinfo only proves the package is DEFINED; it does not
	# prove kconfig kept the symbol.  This is a real and very expensive failure
	# mode: a Kconfig recursive dependency dropped PACKAGE_php8, which made
	# luci-app-nekobox's `depends on PACKAGE_php8` unsatisfiable, so nekobox was
	# dropped as well — silently, with no message naming it.  The only symptom
	# appeared three hours later in the publish gate:
	#
	#   FAIL  luci-app-nekobox is not in the built repository
	#
	# Checking here turns a three-hour discovery into a few-minute one, and
	# names the package instead of leaving it to a downstream symptom.
	for entry in ${EMITTED_PACKAGES[@]+"${EMITTED_PACKAGES[@]}"}; do
		pkg="${entry%%=*}"
		if [ "${entry##*=}" = "n" ]; then
			continue
		fi
		config_symbol_present "$pkg" ||
			die "emitted package ${pkg} did not survive defconfig, so it would be missing from the published repository. Look for a Kconfig 'recursive dependency' involving it (kconfig resolves such a loop by dropping a symbol) or a dependency nothing satisfies."
	done
	log "Verified all emitted packages survived defconfig"

	log "Verified ${#REQUIRED_PACKAGES[@]} required packages and target profile ${TARGET_PROFILE}"

	build_expected_packages
	for pkg in "${EXPECTED_PACKAGES[@]}"; do
		config_symbol_is_set "$pkg" || warn "expected package is absent: ${pkg}"
	done

	audit_own_warnings
}

# Fail early on a warning that is OUR defect, while ignoring upstream noise.
#
# `make defconfig` prints two kinds of text we cannot fix:
#
#   * upstream feed metadata — luci-app-bmx7/babeld declare bmx7/babeld, which
#     the routing feed does not package.  Informational.
#   * baseline OpenWrt packages warning about OPTIONAL dependencies that are
#     simply not selected (busybox -> libpam, lldpd -> libnetsnmp,
#     kexec-tools -> liblzma).  Perfectly normal.
#
# and one kind we can: a Makefile from a tree THIS project clones in and patches
# carrying a dependency nothing in the tree provides.  luci-app-ssr-plus's
# `+PACKAGE_..._INCLUDE_Kcptun:kcptun-client` was exactly that, printed five
# times per build.  Running the audit here means such a defect stops the build
# in the configuration stage (minutes) rather than after a three-hour compile.
audit_own_warnings() {
	local mk ours=0 upstream=0 baseline=0 arith=0

	# The arithmetic errors are counted separately: they come from our own
	# mtime normalisation, and any occurrence means it silently did nothing.
	arith="$(grep -ac 'arithmetic expression: expecting EOF' "$LOG_FILE" 2>/dev/null || true)"

	# only the Makefile paths, deduplicated
	while IFS= read -r mk; do
		[ -n "$mk" ] || continue
		case "$mk" in
			package/feeds/*) upstream=$((upstream + 1)) ;;
			package/luci-app-ssr-plus/* | package/openwrt-passwall*/* | package/luci-app-h5000m-*/* | package/h5000m-*/* | package/nft-fullcone/* | package/luci-theme-argon/* | package/luci-app-argon-config/* | package/openwrt-nekobox/* | package/OpenWrt-*/* | package/OpenClash/* | package/homeproxy/* | package/openwrt-fchomo/* | package/luci-app-mosdns/* | package/luci-ssr-plus-3proxy/* | package/luci-easymesh/*)
				ours=$((ours + 1))
				warn "our Makefile has an unsatisfiable dependency: ${mk}"
				;;
			*) baseline=$((baseline + 1)) ;;
		esac
	done < <(sed 's/\x1b\[[0-9;]*m//g' "$LOG_FILE" 2>/dev/null |
		grep -aoE "WARNING: Makefile '[^']+'" |
		sed "s|^.*WARNING: Makefile '||; s|'$||" | sort -u)

	if [ "$ours" -ne 0 ]; then
		die "${ours} Makefile(s) of ours declare dependencies this tree cannot satisfy — see prune_dangling_depends() and the emit lists in this script"
	fi

	# The comment above says an arithmetic error means the normalisation did
	# nothing; that is only true if the audit refuses to continue.  It used to be
	# reported and then ignored, which is exactly how a silent no-op survives.
	[ "$arith" -eq 0 ] ||
		die "${arith} 'arithmetic expression: expecting EOF' error(s) in ${LOG_FILE} — the mtime normalisation is silently doing nothing"

	log "Warning audit: ${ours} of ours, ${baseline} baseline OpenWrt (unselected optional deps), ${upstream} upstream feed, ${arith} arithmetic error(s)"
	return 0
}

dump_enabled_packages() {
	local out="$ART/enabled-packages.txt" n

	mkdir -p "$ART"

	# This file lists .config SYMBOLS, which is not the same set as the packages
	# in the image.  Two differences bite anyone who diffs it against the
	# manifest and concludes that packages went missing:
	#
	#   * ABI-versioned libraries appear under their symbol alias here and under
	#     their real name in the manifest — libubox vs libubox20260721,
	#     libgcc vs libgcc1, jansson vs jansson4.
	#   * Some symbols are build-time knobs, not installable packages at all:
	#     MAC80211_DEBUGFS, TAR_GZIP, trusted-firmware-a-mt7981-ram-ddr3.
	#
	# The authoritative answer to "what is in the image" is the .manifest, which
	# collect_artifacts() copies next to this file.  Say so in the file itself.
	{
		printf '# .config symbols set to =y for this build.\n'
		printf '# NOT the package list of the image: ABI-versioned libraries show their\n'
		printf '# symbol alias here (libubox, libgcc1 -> libgcc) and some entries are\n'
		printf '# build-time knobs rather than packages (MAC80211_DEBUGFS, TAR_GZIP,\n'
		printf '# trusted-firmware-a-*).  For the installed set see the .manifest.\n'
		grep '^CONFIG_PACKAGE_.*=y$' "$SRC/.config" |
			sed 's/^CONFIG_PACKAGE_//; s/=y$//' | sort
	} >"$out"

	n="$(grep -vc '^#' "$out")"
	log "Wrote ${out} (${n} enabled .config symbols)"
}

# ---------------------------------------------------------------- build ------
prefetch_and_toolchain() {
	cd "$SRC"

	if is_true "$SKIP_DOWNLOAD"; then
		log "Skipping source download (--skip-download)"
	else
		log "Prefetching sources (make download)"
		run_with_timeout "$DOWNLOAD_TIMEOUT" make download -j"${THREADS}" \
			BUILD_LOG=1 BUILD_LOG_DIR="$BUILD_LOG_DIR" ||
			warn "make download reported failures; the compile step will retry them"
	fi

	if is_true "$SKIP_TOOLCHAIN"; then
		log "Skipping explicit toolchain prebuild (--skip-toolchain)"
		return 0
	fi

	log "Building toolchain (this is the long part)"
	run_with_timeout "$TOOLCHAIN_TIMEOUT" make toolchain/install -j"${THREADS}" \
		BUILD_LOG=1 BUILD_LOG_DIR="$BUILD_LOG_DIR" ||
		{
			report_build_failure
			die "Toolchain build failed"
		}
}

compile_firmware() {
	cd "$SRC"

	# Before anything else, make the image step able to find the host tools it
	# pipes through — see stack_host_bin_path for the defect this closes.
	stack_host_bin_path

	# And make sure the one of them the image step cannot do without exists.
	# A cache-restored stamp without the binary is what cost v1.4.1/v1.4.2 their
	# installability, so this is checked before the build rather than after it —
	# and a failure here is fatal on purpose.  Dying now costs nothing; carrying
	# on means finishing a three-hour build whose only sysupgrade image cannot be
	# flashed, which is exactly how this bug shipped twice.
	ensure_host_tool fwtool ||
		die "fwtool could not be restored, so the sysupgrade image would have no metadata and would be unflashable — see the diagnostics above"

	log "Compiling firmware with ${THREADS} jobs — this takes a while"

	local start make_pid heartbeat_pid
	start="$(date +%s)"

	# Fail fast on packages that have failed late in a build before.
	#
	# `make world` only reaches the packages under package/luci-app-* about 160
	# minutes in, so a failure there costs an entire run — three and a half
	# hours — to discover.  Building the named packages first (with their
	# dependencies, which is what `make <pkg>/compile` does) surfaces the same
	# failure in minutes instead, and `world` then skips them.
	#
	# Nothing is built here that `world` would not have built anyway; only the
	# order changes.  Empty by default, so a normal build is unaffected.
	if [ -n "${PREBUILD_PACKAGES:-}" ]; then
		local targets=() p

		# The kernel has to be built first, and this is not optional.
		#
		# Every package compile pulls in package/libs/toolchain and a kernel
		# module (package/kernel/gpio-button-hotplug), and those need
		# .../linux-<ver>/.config — which is generated by target/linux/compile
		# and is NOT part of the restored build cache.  Pre-building a package
		# without it fails immediately with
		#
		#   No rule to make target '.../linux-6.18.44/.config'
		#
		# which is what the first version of this did: it reported a broken
		# gpio-button-hotplug instead of the package it was asked about.  In a
		# normal `make world` that ordering is implicit; here it has to be said.
		log "Pre-build: preparing the kernel first (packages need its .config)"
		if ! make -j"${THREADS}" \
			BUILD_LOG=1 BUILD_LOG_DIR="$BUILD_LOG_DIR" \
			target/linux/compile > >(tee -a "$LOG_FILE") 2>&1; then
			report_build_failure
			die "Kernel build failed"
		fi

		for p in $PREBUILD_PACKAGES; do targets+=("${p}/compile"); done
		log "Pre-building first: ${targets[*]}"
		if ! make -j"${THREADS}" \
			BUILD_LOG=1 BUILD_LOG_DIR="$BUILD_LOG_DIR" \
			"${targets[@]}" > >(tee -a "$LOG_FILE") 2>&1; then
			report_build_failure
			die "Pre-build of ${targets[*]} failed"
		fi
		log "Pre-build finished"
	fi

	# make's output goes to build.log as well as the console.
	#
	# build.log used to hold only this script's own log() lines.  OpenWrt names a
	# failing package with exactly one line — "ERROR: <path> failed to build." —
	# printed by make, and it swallows the sub-make output, so that line is the
	# only clue there is.  It therefore has to reach the file the diagnose step
	# reads; without it the step reports "no failed to build line found" while
	# the line sits in the console output right above it.  That is exactly what
	# happened on the run this comment was written after.
	#
	# A process substitution rather than a pipe, deliberately: with
	# `make ... | tee` the `$!` below would be tee's PID, so `wait` would return
	# tee's status and a failed build would be reported as a successful one.
	# With `> >(tee ...)` $! stays make's PID and `wait` sees the real status.
	#
	# COMPILE_TIMEOUT is the one timeout this script declared and never applied.
	# The compile is the stage with no natural end, and it was left to the
	# workflow's `timeout-minutes: 350` — which budgets the whole job, not this
	# step, so a hung compile burned it silently and the log simply stopped.
	# `timeout --foreground` (as run_with_timeout uses) shares this script's
	# process group — it has to, or the group-kill would take the script down
	# with it — and it propagates the child's status, so the `wait` below still
	# sees make's own result.  make itself is what gets signalled; a parallel
	# compile still winding down is the runner's problem, which is why the
	# message below says "was killed" rather than "stopped".
	run_with_timeout "$COMPILE_TIMEOUT" make -j"${THREADS}" \
		BUILD_LOG=1 BUILD_LOG_DIR="$BUILD_LOG_DIR" \
		> >(tee -a "$LOG_FILE") 2>&1 &
	make_pid=$!

	# Heartbeat so CI logs show progress instead of going quiet for hours.
	(
		while kill -0 "$make_pid" 2>/dev/null; do
			sleep "$HEARTBEAT_INTERVAL"
			kill -0 "$make_pid" 2>/dev/null || break
			log "still compiling... $((($(date +%s) - start) / 60)) min elapsed"
		done
	) &
	heartbeat_pid=$!

	local make_rc=0
	wait "$make_pid" || make_rc=$?

	if [ "$make_rc" -ne 0 ]; then
		kill "$heartbeat_pid" 2>/dev/null || true
		report_build_failure
		# 124 is timeout(1)'s "killed on the clock"; 137 is what it reports when
		# the -k 30 grace expires and it has to SIGKILL.  Both would otherwise
		# read as an ordinary compile error and send the reader looking for a
		# failing package that does not exist.
		case "$make_rc" in
			124 | 137)
				die "Firmware compilation exceeded COMPILE_TIMEOUT=${COMPILE_TIMEOUT}s and was killed — raise COMPILE_TIMEOUT, or look for the step that hung"
				;;
		esac
		die "Firmware compilation failed"
	fi

	kill "$heartbeat_pid" 2>/dev/null || true
	wait "$heartbeat_pid" 2>/dev/null || true

	log "Compilation finished in $((($(date +%s) - start) / 60)) min"
}

# Say which package failed and why, from the logs make just wrote.
#
# OpenWrt's parallel build prints one line per failure and swallows the sub-make
# output, so "ERROR: package/X failed to build." is all the console ever shows.
# The reason is not lost, it is just somewhere else: with BUILD_LOG set,
# include/subdir.mk writes the failing target into
# $(BUILD_LOG_DIR)/<package>/error.txt and that package's entire build output
# into $(BUILD_LOG_DIR)/<package>/<step>.txt.
#
# This runs before die(), in the same job, so a failure explains itself instead
# of costing another three-hour round trip.  Three earlier failures were
# "failed to build" with nothing else, twice for the same package.
report_build_failure() {
	local err line target dir log found=0

	# Every element must be a real glob: a literal path that does not exist is
	# kept by nullglob (nullglob drops unmatched *patterns*, not missing names),
	# and the loop below would then try to read a file that is not there.
	shopt -s nullglob
	local errors=("$BUILD_LOG_DIR"/*/error.txt "$BUILD_LOG_DIR"/*/*/error.txt
		"$BUILD_LOG_DIR"/*/*/*/error.txt "$BUILD_LOG_DIR"/*/*/*/*/error.txt)
	shopt -u nullglob

	if [ "${#errors[@]}" -eq 0 ]; then
		warn "no error.txt under ${BUILD_LOG_DIR}; make's own output is in ${LOG_FILE}"
		return 0
	fi

	printf '\n\033[1;31m[h5000m:error]\033[0m %s\n' "--- the package(s) that failed ---" >&2

	for err in "${errors[@]}"; do
		# error.txt holds the failing target name, e.g.
		#   ERROR: package/luci-app-ssr-plus/shadowsocks-libev failed to build.
		# Its own location is NOT the package's directory — it sits at the level
		# of whichever subdir make was building, so several failures share one
		# file.  The target therefore has to be read out of the contents.
		while IFS= read -r line; do
			target="$(printf '%s' "$line" |
				sed 's/^[[:space:]]*ERROR:[[:space:]]*//; s/[[:space:]]*failed to build\.\{0,1\}$//')"
			[ -n "$target" ] || continue
			found=1
			printf '  %s\n' "$target" >&2

			# subdir.mk tee'd that step to <BUILD_LOG_DIR>/<target>/<step>.txt;
			# compile is the informative one, so prefer it.
			log=""
			dir="$BUILD_LOG_DIR/$target"
			if [ -f "$dir/compile.txt" ]; then
				log="$dir/compile.txt"
			elif [ -f "$BUILD_LOG_DIR/$target.txt" ]; then
				log="$BUILD_LOG_DIR/$target.txt"
			elif [ -d "$dir" ]; then
				log="$(find "$dir" -maxdepth 1 -type f -name '*.txt' \
					! -name error.txt 2>/dev/null | head -1)"
			fi

			if [ -n "$log" ] && [ -f "$log" ]; then
				printf '\n  --- last 60 lines of %s ---\n' "${log#"$ROOT_DIR"/}" >&2
				tail -60 "$log" >&2
				printf '  --- end ---\n' >&2
			else
				printf '  (no per-package log found for this target)\n' >&2
			fi
		done <"$err"
	done

	if [ "$found" = 0 ]; then
		warn "error.txt exists but named no target; see ${LOG_FILE}"
	fi
	printf '  (full per-package logs: %s)\n\n' "${BUILD_LOG_DIR#"$ROOT_DIR"/}" >&2
	return 0
}

# Assemble a single flat apk repository containing every package this build
# produced, with one freshly generated index.
#
# Why flat rather than OpenWrt's <arch>/<feed>/ tree: the firmware has to be
# told where the repository lives, and that list is written into the image
# BEFORE anything is compiled (install_local_packages runs early), so it cannot
# be derived from which feed directories ended up non-empty.  A flat repository
# needs exactly one URL and one index, which removes that ordering problem
# entirely — and removes the empty-feed problem with it, since there are no
# per-feed directories to be empty.
#
# Both package sets must be present for the repository to be useful:
#   bin/packages/<arch>/<feed>/            architecture-generic packages
#   bin/targets/<board>/<subtarget>/packages/   every kmod
# The kmods are the part a user cannot get anywhere else: the official snapshot
# repository's kmods carry a different vermagic and this kernel refuses them.
build_apk_repository() {
	local dest="$1"
	local repo="${dest}/apk-repo"
	local apk_tool=""
	local count
	local sign_args=()

	mkdir -p "$repo"

	# Collect from both locations.  cp -a on the tree would keep the per-feed
	# directories; this flattens deliberately.  Batched, because this directory
	# holds a few thousand .apk files.
	copy_files_into "$repo" find "${SRC}/bin/packages/${TARGET_ARCH}" \
		-mindepth 2 -maxdepth 2 -name '*.apk'
	copy_files_into "$repo" find "${SRC}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}/packages" \
		-maxdepth 1 -name '*.apk'

	count="$(find "$repo" -maxdepth 1 -name '*.apk' | wc -l)"
	if [ "$count" -eq 0 ]; then
		warn "No .apk files found; the apk repository will be empty"
		return 0
	fi

	# Prefer the host apk built by this tree, so the index format matches the
	# apk the firmware ships.
	if [ -x "${SRC}/staging_dir/host/bin/apk" ]; then
		apk_tool="${SRC}/staging_dir/host/bin/apk"
	elif command -v apk >/dev/null 2>&1; then
		apk_tool="$(command -v apk)"
	fi

	if [ -z "$apk_tool" ]; then
		warn "No apk tool available; shipping packages without an index (apk cannot read it)"
		return 0
	fi

	# Sign the index with this build's key.  Every device built from this tree
	# trusts the matching public key, because OpenWrt installs it at
	# /etc/apk/keys/public-key.pem — and that file is byte-identical to
	# ${SRC}/public-key.pem.  Without this, `apk update` on the device prints
	#
	#   WARNING: updating <url>: UNTRUSTED signature
	#
	# Verified both ways against the firmware's own apk: unsigned gives that
	# warning, signed gives "OK: N distinct packages available".
	#
	# --allow-untrusted still applies to the .apk files themselves, which carry
	# no signature this host trusts; the index is what the target verifies.
	if [ -f "${SRC}/private-key.pem" ]; then
		sign_args=(--sign-key "${SRC}/private-key.pem")
	else
		warn "No ${SRC}/private-key.pem; the index will be unsigned and devices will warn about an untrusted signature"
	fi

	# shellcheck disable=SC2046
	"$apk_tool" mkndx --allow-untrusted "${sign_args[@]}" -o "${repo}/packages.adb" $(find "$repo" -maxdepth 1 -name '*.apk') ||
		die "apk mkndx failed — the repository would be unreadable"

	if [ "${#sign_args[@]}" -gt 0 ]; then
		log "Signed ${repo}/packages.adb with the build key"
	fi

	# Ship the public key with the repository.  The publish job runs on a fresh
	# runner with only this artifact — it has no openwrt/ tree to look in — so
	# the key has to travel inside the artifact.  Devices flashed before the key
	# was fixed fetch it from the same place as the index.
	if [ -f "${SRC}/public-key.pem" ]; then
		cp -f "${SRC}/public-key.pem" "${repo}/public-key.pem"
		log "Repository public key: ${repo}/public-key.pem"
	fi

	log "Built apk repository: ${count} packages, $(du -sh "$repo" | cut -f1)"
	return 0
}

# A sysupgrade image with no fwtool metadata installs nowhere: the device's own
# /sbin/sysupgrade prints `Image metadata not present` and refuses the file
# (`Use sysupgrade -F to override this check`), and no download page can tell
# the difference because the name, the size and the sha256 are all correct.
#
# Upstream appends that metadata with
#   IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
#   define Build/append-metadata
#   	$(if $(SUPPORTED_DEVICES),-echo $(call metadata_json) | fwtool -I - $@)
# The leading `-` is make's "ignore this command's exit status", so if
# SUPPORTED_DEVICES evaluates empty, or fwtool rejects its input, the picture
# builds clean and unsigned-of-metadata.  v1.4.1 and v1.4.2 were released that
# way: 41011200 bytes, i.e. the tar alone, where v1.4.0 was 41011462 = the same
# tar plus 262 bytes of metadata.
#
# The trailer is how fwtool finds it: the last 16 bytes are fwimage_trailer,
# whose `size` field is the total length of the metadata block that precedes it
# (8-byte fwimage_header + JSON + trailer).  Reading it back is the only check
# that fails when the metadata is missing, so it runs on every build.
has_fwtool_metadata() {
	local image="$1"
	[ -f "$image" ] || return 1
	# tr drops the NULs, otherwise bash warns "ignored null byte in input" on
	# every image that has no metadata — and that image is the exact case this
	# probe exists for.
	[ "$(tail -c 16 "$image" | head -c 4 | tr -d '\000')" = "FWx0" ]
}

# Regenerate the images so the failure says WHY, and do it from the top level.
#
# `make -C target/linux install` is the wrong entry point and was the reason the
# first version of this diagnosed nothing: that directory does not include
# buildroot's include/rules.mk, so it never sets TARGET_PATH (staging_dir/host/bin
# etc.), and a make run from there inherits only the PATH it was given — which is
# the very thing that was broken.
#
# `make install` from ${SRC} is upstream's own image entry point: it recurses into
# target/linux with TARGET_PATH exported, so it regenerates the same images the
# same way the failed run should have.
diagnose_missing_metadata() {
	local dump log_dir
	dump="$(mktemp)"

	# A rebuilt TWICE cache hides this: include/host-build.mk tracks the installed
	# state as $(STAGING_DIR_HOST)/stamp/.fwtool_installed, and build.yml caches
	# staging_dir/host — the stamp comes back, the binary may not.  On the
	# affected run the package log recorded host-compile#0.06, i.e. 0.06 s
	# against the ~10 s a real host build takes.  ensure_host_tool() does this
	# before the build now; this second call covers trees seeded from a cache
	# that predates it.
	ensure_host_tool fwtool || true

	log "the make variables that decide whether the block is appended:"
	# -pn prints every variable including the device-scoped ones; the pattern is
	# not anchored to column 0 because make's own export statements show up as
	# "override SUPPORTED_DEVICES := ..." / "export SUPPORTED_DEVICES := ...".
	make -C "${SRC}" -pn 2>/dev/null |
		grep -m8 -E '(SUPPORTED_DEVICES|IMAGE_METADATA) *[:+?]?=' |
		sed 's/^/    /' >"$dump" || true
	cat "$dump"

	log "the image step again, at V=s, from the top level:"
	stack_host_bin_path
	log_dir="${BUILD_LOG_DIR}"
	# grep reads to EOF on purpose.  An early-exiting reader would SIGPIPE make,
	# and under pipefail that kills the regeneration that this is here to do.
	make -C "${SRC}" install V=s BUILD_LOG=1 BUILD_LOG_DIR="$log_dir" 2>&1 |
		grep -E 'fwtool|append-metadata|SUPPORTED_DEVICES|Image/Build/Profile|sysupgrade|command not found' >"$dump" || true
	local matched
	matched="$(wc -l <"$dump")"
	head -n 40 "$dump" | sed 's/^/    /'
	[ "$matched" -le 40 ] || log "    (kept the first 40 of ${matched} matching lines)"
	rm -f "$dump"
}

verify_sysupgrade_metadata() {
	local image="$1"
	local profiles="${SRC}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}/profiles.json"

	[ -f "$image" ] || die "cannot verify metadata: ${image} does not exist"
	command -v python3 >/dev/null 2>&1 ||
		die "python3 is required to verify the sysupgrade metadata of ${image}"

	if ! python3 - "$image" "$profiles" "$TARGET_PROFILE" <<'PY'
import json, os, sys

image, profiles_path, profile = sys.argv[1], sys.argv[2], sys.argv[3]
size = os.path.getsize(image)
if size < 32:
    sys.exit(f"{image}: {size} bytes is not an image")

# fwtool's own layout (package/system/fwtool, fwimage.h):
#   struct fwimage_header  { u32 version; u32 flags; }            // 8 bytes
#   struct fwimage_trailer { u32 magic(0x46577830 "FWx0"); u32 crc32;
#                            u8 type; u8 pad[3]; u32 size; }      // 16 bytes
# and `tr.size` is the WHOLE metadata block (header + json + trailer).  A
# signed image puts a second block (type 0) after the metadata (type 1), so
# walk backwards until the INFO block is reached.
TRAILER = 16
MAGIC = b"FWx0"
INFO = 1

with open(image, "rb") as fh:
    end = size
    block = 0
    for _ in range(4):
        if end < TRAILER:
            break
        fh.seek(end - TRAILER)
        tail = fh.read(TRAILER)
        if tail[:4] != MAGIC:
            sys.exit(
                f"{image}: no fwtool metadata (no 'FWx0' trailer in the last 16 "
                f"bytes of {size}).\n"
                "  The device answers 'Image metadata not present' and refuses this\n"
                "  file; use sysupgrade -F to force it.  Upstream appends the\n"
                "  metadata with Build/append-metadata, whose command starts with\n"
                "  make's '-' (ignore failure) and whose body is conditional on\n"
                "  SUPPORTED_DEVICES being non-empty — so the image builds, is\n"
                "  named correctly and hashes correctly while being uninstallable."
            )
        block = int.from_bytes(tail[12:16], "big")
        if block < 8 + TRAILER or block > end:
            sys.exit(
                f"{image}: trailer declares a {block}-byte metadata block inside "
                f"{end} bytes, which cannot be right"
            )
        if tail[8] == INFO:
            break
        end -= block
    else:
        sys.exit(f"{image}: no FWIMAGE_INFO block in the last four fwtool blocks")

    fh.seek(end - block + 8)
    raw = fh.read(block - 8 - TRAILER)

json_len = block - 8 - TRAILER
try:
    meta = json.loads(raw.decode("utf-8", "replace"))
except Exception as exc:
    sys.exit(f"{image}: metadata block is {json_len} bytes but not JSON: {exc}")

if not meta.get("metadata_version"):
    sys.exit(f"{image}: metadata has no metadata_version: {raw[:200]!r}")

devices = meta.get("supported_devices") or []
if not devices:
    sys.exit(
        f"{image}: metadata lists no supported_devices, so no device accepts it "
        f"(SUPPORTED_DEVICES was empty while building)."
    )

# profiles.json is generated from the same Device definition, so it states the
# device names the image is supposed to claim.  If the two disagree the image
# installs on hardware it was not built for, which is worse than a refusal.
expected = []
try:
    with open(profiles_path) as fh:
        entries = json.load(fh).get("profiles")
    # Upstream has written this both as a list of objects and as a dict keyed by
    # profile id, so accept either instead of guessing which revision did what.
    if isinstance(entries, dict):
        expected = (entries.get(profile) or {}).get("supported_devices") or []
    elif isinstance(entries, list):
        for entry in entries:
            if entry.get("id") == profile:
                expected = entry.get("supported_devices") or []
except Exception as exc:
    print(f"warning: cannot read {profiles_path}: {exc}", file=sys.stderr)

missing = [dev for dev in expected if dev not in devices]
if missing:
    sys.exit(
        f"{image}: metadata claims {devices} but profile {profile} needs {missing}"
    )

print(
    f"sysupgrade metadata: {json_len}-byte JSON in a {block}-byte fwtool block, "
    f"version {meta.get('version')}, devices {devices}"
)
PY
	then
		# python already printed the diagnosis; keep the exit path in one place.
		die "the sysupgrade image would not install on this device — see above"
	fi
}

collect_artifacts() {
	local bin_dir="${SRC}/bin/targets/${TARGET_BOARD}/${TARGET_SUBTARGET}"
	local dest="${ART}"

	[ -d "$bin_dir" ] || die "No build output at ${bin_dir}"

	mkdir -p "$dest"

	# Wipe last run's package output first.  These directories are copied into,
	# not replaced, so without this a second build leaves the previous build's
	# .apk files behind — observed as both base-files-1~f0d3e33.apk (the pinned
	# revision) and base-files-1~d0d8c40.apk (the next one) sitting in the same
	# directory, i.e. a published repository mixing two kernel ABIs.
	rm -rf "${dest}/packages" "${dest}/apk-repo"

	log "Collecting artifacts from ${bin_dir}"
	# Images + the metadata needed to install a matching plugin later: the
	# kernel ABI is what ties luci-app-h5000m-* packages to this firmware.
	# The rootfs tarballs are included because this config builds them
	# (CONFIG_TARGET_ROOTFS_TARGZ) and they are the artifact used for a
	# container/chroot or a manual sysupgrade.
	copy_files_into "$dest" find "$bin_dir" -maxdepth 1 -type f \
		\( -name '*.bin' -o -name '*.itb' -o -name '*.tar.gz' -o -name '*.img.gz' \
		-o -name '*.manifest' -o -name 'profiles.json' -o -name 'sha256sums' \
		-o -name 'version.buildinfo' -o -name 'config.buildinfo' -o -name 'feeds.buildinfo' \)

	# IMAGE_PREFIX comes from configs/upstream.env: it is the image name the whole
	# release pipeline looks for.  It was parsed and then never used, so an
	# upstream renaming of the target/profile would have published a directory of
	# differently-named images with no complaint — the sysupgrade file simply
	# would not be there under the name the download page advertises.
	local missing_names=""
	local suffix
	for suffix in -squashfs-sysupgrade.bin -targz-rootfs.tar.gz; do
		[ -f "${dest}/${IMAGE_PREFIX}${suffix}" ] || missing_names="${missing_names} ${IMAGE_PREFIX}${suffix}"
	done
	[ -z "$missing_names" ] ||
		die "collected artifacts are missing the expected image name(s):${missing_names} — check IMAGE_PREFIX in configs/upstream.env against the profile name and CONFIG_TARGET_ROOTFS_TARGZ"
	for suffix in -initramfs-kernel.bin -rootfs.tar.gz; do
		[ -f "${dest}/${IMAGE_PREFIX}${suffix}" ] ||
			warn "optional artifact ${IMAGE_PREFIX}${suffix} was not produced"
	done

	# The name being right says nothing about installability: v1.4.1 and v1.4.2
	# passed every name/size/sha256 check above and were still unflashable.
	local image="${dest}/${IMAGE_PREFIX}-squashfs-sysupgrade.bin"
	if ! has_fwtool_metadata "$image"; then
		# Everything else is already built, so regenerating the images costs a
		# couple of minutes rather than a rebuild, and it is the only way to see
		# WHY the metadata block is missing: the image rules hide themselves
		# behind "@", and "| append-metadata" swallows its own failures through
		# make's "-" prefix (image-commands.mk: Build/append-metadata runs
		# $-echo $(call metadata_json) | fwtool -I - $@), so a green build log
		# carries no trace of it either way — v1.4.0 and v1.4.2 logs are
		# character-for-character identical around the image step while only one
		# of them got the block.
		warn "the sysupgrade image carries no fwtool metadata trailer; regenerating the images with V=s to record why"
		diagnose_missing_metadata
		local refreshed="${bin_dir}/$(basename "$image")"
		[ -f "$refreshed" ] && cp -f "$refreshed" "$image"
		# The regeneration above is the fix, not only the diagnosis: it runs
		# with staging_dir/host/bin on PATH, which is what the original
		# `make world` failed to do.  Say so loudly and let the checks below
		# arbitrate — dying here regardless of the outcome would throw away a
		# good image and hide whether the fix worked.
		if has_fwtool_metadata "$image"; then
			warn "the REGENERATED image does carry fwtool metadata — the metadata was lost during 'make world', not by the device or the download"
		fi
	fi
	verify_sysupgrade_metadata "$image"

	if [ -d "${bin_dir}/packages" ]; then
		mkdir -p "${dest}/packages"
		copy_files_into "${dest}/packages" find "${bin_dir}/packages" -maxdepth 1 -type f -name '*.apk'
	fi

	build_apk_repository "$dest"

	write_build_info "$dest"

	log "Artifacts:"
	ls -la "$dest"
}

# `BUILD-INFO.txt` used to read `project_version=unknown` for every local build,
# because only CI exported PROJECT_VERSION.  The artifact was then impossible to
# compare with a release even though it carries the same name, so derive the same
# value build.yml's `id: version` step does — newest reachable milestone tag,
# else the newest CHANGELOG entry, else 0.0.0.  The tag filter is explicit for
# the reason recorded in that workflow: the rolling `vX.Y.Z-r<sha>` tags this
# project publishes also match `v*`, and matching those fed a previous build's
# own name back into the next one.
derive_project_version() {
	local latest

	latest="$(git -C "$ROOT_DIR" tag --list --merged HEAD 2>/dev/null |
		grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
	if [ -z "$latest" ]; then
		latest="$(sed -n 's/^## \[\([0-9][0-9.]*\)\].*/v\1/p' "${ROOT_DIR}/CHANGELOG.md" 2>/dev/null |
			head -n 1 || true)"
	fi
	if [ -n "$latest" ]; then
		printf '%s' "${latest#v}"
	else
		printf '0.0.0'
	fi
}

write_build_info() {
	local dest="$1" rev desc ver code kver abi
	local project_version="${PROJECT_VERSION:-}"
	local profiles="${dest}/profiles.json"

	[ -n "$project_version" ] || project_version="$(derive_project_version)"

	rev="$(cat "${ROOT_DIR}/.upstream-revision" 2>/dev/null || echo unknown)"
	desc="$(cat "${ROOT_DIR}/.upstream-describe" 2>/dev/null || echo unknown)"

	# The authoritative version/kernel data is the target's profiles.json, which
	# the build writes into bin/targets/<target>/<subtarget>/ and collect_artifacts
	# has already copied here.  version.buildinfo is NOT a key=value file — it is
	# the bare output of scripts/getver.sh — so parsing it for kernel_version
	# silently produced "unknown".
	#
	# linux_kernel.vermagic is the kernel ABI hash: it is what a separately built
	# plugin .apk must match to be installable on this image.
	if [ -f "$profiles" ] && command -v python3 >/dev/null 2>&1; then
		eval "$(
			python3 - "$profiles" <<'PY'
import json, shlex, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
k = d.get("linux_kernel") or {}
for name, val in (
    ("code", d.get("version_code")),
    ("ver", d.get("version_number")),
    ("kver", k.get("version")),
    ("abi", k.get("vermagic")),
):
    if val:
        print(f"{name}={shlex.quote(str(val))}")
PY
		)"
	fi

	# A shallow clone carries no tags, so scripts/getver.sh can only produce
	# `r0-<sha>`: the revision counter is derived from the nearest base tag plus
	# the commit count, and --depth 1 has neither.  When we built exactly the
	# revision this project pins, record the published snapshot id instead of a
	# misleading r0.  Any other revision keeps the tree-derived value, because
	# inventing a snapshot number we did not verify would be worse.
	if [ -n "${OPENWRT_PINNED_SNAPSHOT:-}" ] && [ -n "${OPENWRT_PINNED_REVISION:-}" ] &&
		[ "$rev" = "$OPENWRT_PINNED_REVISION" ]; then
		# The label has to describe this very commit.  The revision can be
		# overridden (OPENWRT_PINNED_REVISION / --revision) without the label
		# following along, and then the snapshot id would name a different tree —
		# worse than the honest `r0-<sha>`, so it is dropped in that case.
		case "$OPENWRT_PINNED_SNAPSHOT" in
			*"${rev:0:7}"*) code="$OPENWRT_PINNED_SNAPSHOT" ;;
			*)
				warn "OPENWRT_PINNED_SNAPSHOT=${OPENWRT_PINNED_SNAPSHOT} does not describe revision ${rev}; recording the tree-derived version instead"
				;;
		esac
	fi

	cat >"${dest}/BUILD-INFO.txt" <<EOF
project=AutoBuild-H5000M-Openwrt
# This project's own release number, next to the upstream one it was built from.
# The two answer different questions — "which firmware build is this" and "which
# OpenWrt tree is it based on" — and the release title, the artifact names and
# this file all spell the first one the same way, from the same variable.
project_version=${project_version}
upstream_url=${REPO_URL}
upstream_branch=${REPO_BRANCH}
upstream_track=${OPENWRT_TRACK}
# Where openwrt_revision came from: "latest" (the branch head at build time),
# "pinned" (OPENWRT_PINNED_REVISION) or "caller" (an exact revision handed in via
# OPENWRT_REVISION/--revision — CI does this so the tree matches the revision its
# caches were keyed on).
#
# The words above are quoted with " and never with backticks.  This comment sits
# inside an UNQUOTED heredoc, where a backtick is command substitution: written
# with backticks, the words latest and pinned ran as (missing) commands and left
# nothing behind, while caller expanded to the shell builtin's output, so the
# released BUILD-INFO.txt said "came from:  (the branch head at build time),
# (OPENWRT_PINNED_REVISION) or 3999 ./scripts/local-build.sh (an exact revision
# ...)".  A file meant to be read by a human cannot depend on the shell lacking
# a builtin of that name — and the same trap applies to every line of this
# heredoc, so anything that must appear literally needs quotes or no markup.
openwrt_revision_source=${REVISION_SOURCE:-latest}
openwrt_revision=${rev}
openwrt_version_code=${code:-unknown}
openwrt_version_number=${ver:-unknown}
openwrt_describe=${desc}
kernel_version=${kver:-unknown}
kernel_abi=${abi:-unknown}
target=${TARGET_BOARD}/${TARGET_SUBTARGET}
profile=${TARGET_PROFILE}
arch=${TARGET_ARCH}
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
enable_fancontrol=${ENABLE_FANCONTROL}
enable_netmode=${ENABLE_NETMODE}
enable_wwand=${ENABLE_WWAND}
enable_mt5700m=${ENABLE_MT5700M}
enable_upnp=${ENABLE_UPNP}
enable_adblock=${ENABLE_ADBLOCK}
enable_dockerman=${ENABLE_DOCKERMAN}
enable_nikki=${ENABLE_NIKKI}
enable_openclash=${ENABLE_OPENCLASH}
enable_mosdns=${ENABLE_MOSDNS}
enable_homeproxy=${ENABLE_HOMEPROXY}
enable_adguardhome=${ENABLE_ADGUARDHOME}
enable_ebpf_proxy_kernel=${ENABLE_EBPF_PROXY_KERNEL}
EOF

	# The feed HEADs go in last so the file reads "what tree, then what feeds".
	# Absent (older trees, --skip-feeds-update on a fresh checkout) is not an
	# error — the block simply does not appear.
	if [ -s "${ROOT_DIR}/.feeds-revisions" ]; then
		printf '# Feed HEADs at build time. feeds.conf.default points at branches, so
' >>"${dest}/BUILD-INFO.txt"
		printf '# these, not openwrt_revision, decide which package versions shipped.
' >>"${dest}/BUILD-INFO.txt"
		while IFS='=' read -r _feed _sha; do
			[ -n "$_feed" ] && [ -n "$_sha" ] || continue
			printf 'feed_%s=%s
' "$_feed" "$_sha" >>"${dest}/BUILD-INFO.txt"
		done <"${ROOT_DIR}/.feeds-revisions"
	fi

	log "Wrote ${dest}/BUILD-INFO.txt (kernel ${kver:-?}, abi ${abi:-?})"
}

# ----------------------------------------------------------------- main ------
main() {
	cd "$ROOT_DIR"
	: >"$LOG_FILE"

	if is_true "$INSTALL_DEPS"; then
		install_deps
		check_environment
		log "Build dependencies installed."
		# Stop here.  This used to fall through, so `--install-deps` installed
		# the packages and then carried on into prepare_source, feeds, patches
		# and the whole build — which is why the CI step named "Install build
		# dependencies" was observed running "Building toolchain", and why it
		# took over thirty minutes instead of three.  A flag that says it
		# installs dependencies should do exactly that and return.
		exit 0
	fi
	check_environment
	resolve_modem_stack
	show_features

	prepare_source
	assert_tree_writable
	install_signing_key
	seed_cached_toolchain
	seed_cached_build_state
	prepare_feeds
	apply_patches
	# After the feeds exist and before anything reads the Makefile: the pin is a
	# rewrite of feeds/packages/net/sing-box/Makefile (see pin_sing_box).
	pin_sing_box
	install_local_packages
	install_board_plugins
	install_theme
	install_external_packages
	# After install_external_packages, which is what clones OpenWrt-nikki-rs —
	# the clash-rs/Makefile this pins lives inside that clone.  It has to be
	# done before the download stage, which is where the pinned core is fetched.
	# (pin_sing_box above rewrites a feeds/ tree, which `feeds update` restores,
	# so that one is re-run every build; this one edits a package/ tree, which
	# no feed command touches.)
	pin_clash_rs
	# Same tree and the same "after the clone, before the build" window: this
	# rewrites the defaults that decide which destinations the datapath leaves
	# alone (see patch_nikki_ebpf_bypass_defaults).
	patch_nikki_ebpf_bypass_defaults
	install_nftables_patches
	install_proxy_repos

	# Both of these must come after install_proxy_repos: it is the step that
	# clones package/luci-app-ssr-plus, package/openwrt-passwall* and the rest.
	#
	# This ordering is the whole reason the last two CI builds failed.  The
	# mirror-hash pass used to run here — one step too early — so the directory
	# it looks at did not exist yet, its guard returned silently, and the
	# stale PKG_MIRROR_HASH survived into the download stage.  The mtime
	# normalisation had the same problem in reverse: it ran before the proxy
	# clones, so those trees kept their checkout mtimes and never hashed the
	# same way twice.
	fix_mirror_hashes
	# Needs the SSR-Plus, PassWall and PassWall2 trees, so it has to run after
	# install_proxy_repos like fix_mirror_hashes does.
	ensure_frontend_cores
	# Right after the hashes are neutralised, and therefore before `make
	# download`: a bad cached archive has to be gone by then for the download
	# stage to regenerate it.
	verify_cached_sources
	normalize_source_mtimes
	configure_build
	verify_config
	dump_enabled_packages

	if is_true "$PREPARE_ONLY"; then
		log "Prepare-only requested; stopping before download/build"
		exit 0
	fi
	if is_true "$CONFIG_ONLY"; then
		log "Config-only requested; stopping before download/build"
		exit 0
	fi

	prefetch_and_toolchain
	compile_firmware
	collect_artifacts

	log "Done."
}

main "$@"
