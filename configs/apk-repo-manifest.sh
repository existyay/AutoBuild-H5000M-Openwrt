# apk-repo-manifest.sh — the one place that lists what the published repository
# has to be able to install.
#
# This file is SOURCED, never executed, so its arrays look unused to a linter.
# That warning is silenced per declaration below (SC2034), because a file-wide
# directive has to precede every other comment to take effect and this header
# has to stay readable.
#
# Why this file exists: the same six package lists used to live in two places —
# here-ish (scripts/verify-apk-repo.sh) and again, verbatim, in the CI step that
# gates publication (.github/workflows/build.yml, "Verify the built repository
# can satisfy every frontend on its own").  Both copies carried a comment
# telling the reader to keep them in step, which is the standard way of saying
# nobody would.  Adding a front-end meant two edits and a silent skip if you
# made one.
#
# So the lists are declared once, as shell arrays and associative arrays, and
# both consumers source this file.  It is `sh`-compatible in the sense that
# nothing here evaluates anything — but the associative arrays need bash, and
# neither consumer runs under dash.
#
# The names are fixed feed package names, NOT luci.mk-generated ones, which
# rename with LuCI's language suffix (easymesh ships luci-i18n-easymesh-zh_Hans)
# — which is why the build treats the generated ones as warnings instead.

# Front-ends a user may `apk add`.  The LuCI app AND its Chinese translation,
# because upstream ships the translation separately and nothing pulls it in.
# shellcheck disable=SC2034
FRONTENDS=(
	luci-app-passwall luci-app-passwall2 luci-app-ssr-plus luci-app-homeproxy
	luci-app-nikki-rs luci-app-momo luci-app-openclash luci-app-mosdns
	luci-app-nekobox luci-app-xray luci-app-hijpass luci-app-fchomo
	luci-app-v2raya luci-app-adblock luci-app-adblock-fast
)

# The Chinese translation for every front-end above that ships one: upstream
# publishes translations as their own package and nothing pulls them in, so the
# promise "本体 + luci + 中文翻译" has to be asserted, not assumed.  openclash,
# nekobox and xray carry no separate translation upstream (verified against the
# published index), so they are absent from this list on purpose.
# shellcheck disable=SC2034
TRANSLATIONS=(
	luci-i18n-passwall-zh-cn luci-i18n-passwall2-zh-cn
	luci-i18n-ssr-plus-zh-cn luci-i18n-homeproxy-zh-cn
	luci-i18n-nikki-rs-zh-cn luci-i18n-momo-zh-cn
	luci-i18n-mosdns-zh-cn luci-i18n-hijpass-zh-cn
	luci-i18n-fchomo-zh-cn luci-i18n-v2raya-zh-cn
	luci-i18n-adblock-zh-cn luci-i18n-adblock-fast-zh-cn
)

# Cores and daemons: a front-end without one of these installs and then cannot
# start a node.
# shellcheck disable=SC2034
DAEMONS=(
	xray-core mihomo sing-box mosdns nikki-rs clash-rs momo adblock adblock-fast
	dns2tcp ip-full ucode-mod-math
)

# The front-ends whose dependency resolution is asked about at all.  Kept
# separate from FRONTENDS because a front-end can be present and even
# installable while resolving without a core, which is the failure this gate was
# built for.
# shellcheck disable=SC2034
RESOLVE=(
	luci-app-ssr-plus luci-app-homeproxy luci-app-passwall luci-app-passwall2
	luci-app-nikki-rs luci-app-momo luci-app-openclash luci-app-mosdns
	luci-app-nekobox luci-app-adblock-fast
)

# adblock / adblock-fast hand a blocklist to a DNS server.  dnsmasq-full is the
# variant with ipset and nftset compiled in; `nftables-json` (already in KMODS'
# userspace half) supplies the `nft` tool nftset needs; `ipset` is the userspace
# tool the ipset backend probes.  The four GNU tools are adblock-fast's
# *recommended* packages — it warns when they are absent even though busybox
# provides awk/grep/sed/sort — so the repository has to carry them for the
# warning's own `apk add` suggestion to work.
DNS_BACKENDS=(dnsmasq-full ipset)
# shellcheck disable=SC2034
ADBLOCK_TOOLS=(gawk grep sed coreutils-sort)

# Package -> the paths adblock-fast probes for it, copied from
# `_check_recommended_packages()` in feeds/packages/net/adblock-fast/files/lib/
# adblock-fast/adblock-fast.uc.  It looks gawk up by name (either bin directory
# counts) but asks for absolute paths for the other three, and those paths exist
# only in the GNU packages.  That is why the four are in the repository at all.
declare -A ADBLOCK_TOOL_PATHS=(
	[gawk]="usr/bin/gawk usr/sbin/gawk"	[grep]="usr/libexec/grep-gnu"
	[sed]="usr/libexec/sed-gnu"
	[coreutils-sort]="usr/libexec/sort-coreutils"
)

# Kernel modules the proxy stack redirects traffic through.  They can only come
# from a repository built against this exact kernel: the official snapshot's
# modules carry a different vermagic, and their files disappear as the snapshot
# moves on.  kmod-ipt-ipset is what the ipset userspace tool drives.
KMODS=(
	kmod-tun kmod-inet-diag kmod-dummy kmod-nft-queue kmod-nfnetlink-queue
	kmod-nft-tproxy kmod-nft-socket kmod-nft-fullcone kmod-ipt-tproxy
	kmod-ipt-conntrack-extra kmod-ipt-filter kmod-netlink-diag
	kmod-nf-nathelper kmod-macvlan kmod-sched-core kmod-sched-bpf
	kmod-ifb kmod-tcp-bbr kmod-ipt-ipset kmod-veth
)

# Package -> the cores it must resolve.  The whole point: the core has to be part
# of the dependency resolution, not merely present in the repository.
declare -A REQUIRED_CORES=(
	[luci-app-ssr-plus]="xray-core mihomo"
	[luci-app-passwall]="xray-core sing-box"
	[luci-app-passwall2]="xray-core sing-box"
	[luci-app-homeproxy]="sing-box"
	[luci-app-nikki-rs]="nikki-rs clash-rs"
	[luci-app-momo]="momo"
	[luci-app-adblock-fast]="adblock-fast"
)
