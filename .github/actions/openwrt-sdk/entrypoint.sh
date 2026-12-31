#!/bin/bash

set -ef

GROUP=

group() {
	endgroup
	echo "::group::  $1"
	GROUP=1
}

endgroup() {
	if [ -n "$GROUP" ]; then
		echo "::endgroup::"
	fi
	GROUP=
}

trap 'endgroup' ERR

group "bash setup.sh"
# snapshot containers don't ship with the SDK to save bandwidth
# run setup.sh to download and extract the SDK
#
# ddimension: one host after the other instead of one try at FILE_HOST. On
# 2026-12-31 downloads.cdn.openwrt.org answered 500 for snapshots/ and was fast
# for releases/25.12-SNAPSHOT/, while downloads.openwrt.org stalled on exactly
# those (20 s for a 1 kB sha256sums) -- the same file failed on one and loaded
# from the other. Outside mirrors carry only numbered releases (releases/X.Y.Z:
# halifax, garr, ...), so they are tried for those paths only. snapshots/ has
# none: ustc answers every snapshots/ path with a 301 to the origin
# (2026-12-31), tuna, sjtu, nju and aliyun with 404.
# A mirror cannot slip anything in: setup.sh checks sha256sums against its GPG
# signature with the keys baked into the image, and the archive against that
# sha256sums. setup.sh deletes keys/ after importing them, so a retry gets a copy
# back; a half-downloaded archive is removed, wget would otherwise save the next
# one as NAME.1 and sha256sum -c would check the broken file.
if [ -f setup.sh ]; then
	# Order: the CDN (OpenWrt's own way to carry the load), the outside mirrors
	# of the path, the origin last so it is spared.
	sdk_mirrors=""
	case "${VERSION_PATH:-snapshots}" in
	releases/[0-9]*.[0-9]*.[0-9]*)
		sdk_mirrors="https://ftp.halifax.rwth-aachen.de/openwrt https://openwrt.mirror.garr.it/openwrt" ;;
	esac
	sdk_hosts="${UPSTREAM_URL:-} https://downloads.cdn.openwrt.org $sdk_mirrors https://downloads.openwrt.org"
	rm -rf /tmp/sdk-keys; [ ! -d keys ] || cp -a keys /tmp/sdk-keys
	sdk_ok=
	for h in $sdk_hosts; do
		for try in 1 2; do
			[ -d keys ] || [ ! -d /tmp/sdk-keys ] || cp -a /tmp/sdk-keys keys
			find . -maxdepth 1 \( -name 'sha256sums*' -o -name 'openwrt-*.tar.*' \) -delete
			echo ">> SDK von $h (Versuch $try)"
			if UPSTREAM_URL="$h" timeout 2400 bash setup.sh; then sdk_ok=1; break 2; fi
			echo "::warning::SDK-Download von $h fehlgeschlagen (Versuch $try)"
			sleep 15
		done
	done
	[ -n "$sdk_ok" ] || { echo "::error::SDK von keinem Host ladbar: $sdk_hosts"; exit 1; }
fi
endgroup

# --- persistente, arch-uebergreifend geteilte Caches -----------------------
# Named Volumes werden vom Runner als -v /dl bzw. -v /ccache eingehaengt (und dort
# auf uid 1000 gechownt). Fehlen die Mounts, laeuft alles unveraendert weiter.
#   dl/     : Quell-Tarballs (arch-unabhaengig) -> ein geteiltes Volume
#   ccache  : Compile-Cache (ccache keyt nach Compiler/Flags, kollidiert nicht)
if [ -d /dl ]; then
	rm -rf dl && ln -s /dl dl
fi
if [ -d /ccache ]; then
	# OpenWrt ignoriert eine CCACHE_DIR-Env und nutzt $(TOPDIR)/.ccache (rules.mk).
	# Also .ccache auf das Volume symlinken -- analog zu dl.
	echo "CONFIG_CCACHE=y" >> .config
	rm -rf .ccache && ln -s /ccache .ccache
fi
# ---------------------------------------------------------------------------

FEEDNAME="${FEEDNAME:-action}"
# Build requested packages by default, otherwise just check
BUILD="${BUILD:-1}"
BUILD_LOG="${BUILD_LOG:-1}"
# make parallelism. nproc reports the NODE's cores: the runner CT's cgroup
# quota is invisible in here (own cgroup namespace -> cpu.max = max), so
# $(nproc) overshoots by a factor on a quota-limited runner. On top of that,
# since hostapd set PKG_PARALLEL_VARIANTS (upstream b029d56e) all 31 of its
# variants build in ONE job pool and race over the shared $(TMP_DIR)/<pkg>.list
# of the subpackages they have in common (hostapd-utils, wpa-cli, eapol-test):
#   mv: cannot stat '/builder/tmp/hostapd-utils.list'
# The wider the pool, the likelier that race. The caller passes the cores its
# CT really got as NPROC (build.yml reads the quota where it is visible).
NPROC="${NPROC:-$(nproc)}"

if [ -n "$KEY_BUILD" ]; then
	echo "$KEY_BUILD" > key-build
	CONFIG_SIGNED_PACKAGES="y"
fi

if [ -n "$PRIVATE_KEY" ]; then
	echo "$PRIVATE_KEY" > private-key.pem
	CONFIG_SIGNED_PACKAGES="y"
fi

if [ -z "$NO_DEFAULT_FEEDS" ]; then
	sed \
		-e 's,https://git.openwrt.org/feed/,https://github.com/openwrt/,' \
		-e 's,https://git.openwrt.org/openwrt/,https://github.com/openwrt/,' \
		-e 's,https://git.openwrt.org/project/,https://github.com/openwrt/,' \
		feeds.conf.default > feeds.conf
fi

echo "src-link $FEEDNAME /feed/" >> feeds.conf

ALL_CUSTOM_FEEDS="$FEEDNAME "
#shellcheck disable=SC2153
for EXTRA_FEED in $EXTRA_FEEDS; do
	echo "$EXTRA_FEED" | tr '|' ' ' >> feeds.conf
	ALL_CUSTOM_FEEDS+="$(echo "$EXTRA_FEED" | cut -d'|' -f2) "
done

group "feeds.conf"
cat feeds.conf
endgroup

# Authenticate the feed clones when a token is available.
#
# These are public repositories and an anonymous clone normally works — until
# GitHub rate-limits the runner's IP, and then it does not fail politely: the
# server answers 401, git tries to PROMPT for a username, finds no terminal, and
# reports "could not read Username for 'https://github.com': No such device or
# address". Every feed fails, feeds/packages never appears, and the build dies
# at the first Makefile that includes something from it — which reads like a
# broken package rather than a network problem. Cost a full build matrix on
# 2026-09-02; the same matrix passed on 2026-08-31 from the same commit range.
#
# A token lifts the anonymous limit. Nothing changes when GH_TOKEN is unset, so
# a fork or a local run behaves exactly as before. insteadOf keeps the token out
# of feeds.conf (which this script prints) — it lives only in the ephemeral
# container's git config.
if [ -n "${GH_TOKEN:-}" ]; then
	git config --global \
		url."https://x-access-token:${GH_TOKEN}@github.com/".insteadOf \
		"https://github.com/"
fi

group "feeds update -a"
./scripts/feeds update -a
endgroup

# EXTRA_CONFIG: build-time symbols the caller wants set, one "CONFIG_X=y" per
# whitespace-separated word, or "CONFIG_X=n" to keep one OUT of the build.
# defconfig writes an =n back as "# CONFIG_X is not set", and that line is
# what is verified: a symbol defconfig dropped (unknown, renamed upstream, its
# package not in the tree) fails like any other, rather than passing as "not
# built" while the thing stays on under another name.
#
# Called AFTER the feeds are installed, never before: a package's Kconfig only
# exists once its feed is in the tree, so both CONFIG_PACKAGE_<pkg> and any
# symbol scoped to it (`depends on PACKAGE_<pkg>`) are silently dropped by a
# defconfig that runs earlier. That ordering cost a red stable matrix once.
apply_extra_config() {
	[ -n "$EXTRA_CONFIG" ] || return 0

	group "apply EXTRA_CONFIG"

	for OPT in $EXTRA_CONFIG; do
		echo "$OPT" >> .config
	done

	make defconfig

	# Verify every symbol SURVIVED. defconfig drops a symbol whose Kconfig is
	# not in the tree or whose dependencies are unmet, and it does so in
	# silence — a build option that is silently ignored is worse than a build
	# that fails, because the result looks correct and is not.
	MISSING=""
	for OPT in $EXTRA_CONFIG; do
		case "$OPT" in
		*=n)
			grep -qxF "# ${OPT%=n} is not set" .config || MISSING="$MISSING $OPT" ;;
		*)
			grep -qxF "$OPT" .config || MISSING="$MISSING $OPT" ;;
		esac
	done

	if [ -n "$MISSING" ]; then
		echo "ERROR: EXTRA_CONFIG did not survive defconfig:$MISSING" >&2
		echo "       (is the feed installed, and is CONFIG_PACKAGE_* selected?)" >&2
		exit 1
	fi

	endgroup
}

group "make defconfig"
# Fresh selection on every run: a leftover .config (persistent volume or
# reused builder) keeps old CONFIG_PACKAGE_* selections alive — defconfig
# only normalizes, it never deselects. That is how stray packages (e.g.
# perl) end up in a per-package build.
rm -f .config .config.old
make defconfig

endgroup

if [ -z "$PACKAGES" ]; then
	# compile all packages in feed
	for FEED in $ALL_CUSTOM_FEEDS; do
		group "feeds install -p $FEED -f -a"
		./scripts/feeds install -p "$FEED" -f -a
		endgroup
	done

	apply_extra_config

	RET=0

	make \
		BUILD_LOG="$BUILD_LOG" \
		CONFIG_SIGNED_PACKAGES="$CONFIG_SIGNED_PACKAGES" \
		IGNORE_ERRORS="$IGNORE_ERRORS" \
		CONFIG_AUTOREMOVE=y \
		V="$V" \
		-j "$NPROC" || RET=$?
else
	# Install everything that will be built BEFORE touching .config, so a
	# package-scoped Kconfig symbol from EXTRA_CONFIG has something to attach
	# to. The per-package installs below then repeat harmlessly (-f forces).
	for FEED in $ALL_CUSTOM_FEEDS; do
		group "feeds install -p $FEED -f $PACKAGES"
		# shellcheck disable=SC2086  # word splitting is the point
		./scripts/feeds install -p "$FEED" -f $PACKAGES
		endgroup
	done

	apply_extra_config

	# compile specific packages with checks
	for PKG in $PACKAGES; do
		for FEED in $ALL_CUSTOM_FEEDS; do
			group "feeds install -p $FEED -f $PKG"
			./scripts/feeds install -p "$FEED" -f "$PKG"
			endgroup
		done

		group "make package/$PKG/download"
		make \
			BUILD_LOG="$BUILD_LOG" \
			IGNORE_ERRORS="$IGNORE_ERRORS" \
			"package/$PKG/download" V=s
		endgroup

		[ "$BUILD" = '1' ] && group "make package/$PKG/check"
		make \
			BUILD_LOG="$BUILD_LOG" \
			IGNORE_ERRORS="$IGNORE_ERRORS" \
			"package/$PKG/check" V=s 2>&1 | \
				tee logtmp

		RET=${PIPESTATUS[0]}
		[ "$BUILD" = '1' ] && endgroup

		if [ "$RET" -ne 0 ]; then
			echo 'Package check failed'
			exit "$RET"
		elif [ "$BUILD" = 0 ]; then
			echo 'Package check successful'
		fi

		badhash_msg="HASH does not match "
		badhash_msg+="|HASH uses deprecated hash,"
		badhash_msg+="|HASH is missing,"
		if grep -qE "$badhash_msg" logtmp; then
			echo "Package HASH check failed"
			exit 1
		fi

		PATCHES_DIR=$(find /feed -path "*/$PKG/patches")
		if [ -d "$PATCHES_DIR" ] && [ -z "$NO_REFRESH_CHECK" ]; then
			[ "$BUILD" = '1' ] && group "make package/$PKG/refresh"
			make \
				BUILD_LOG="$BUILD_LOG" \
				IGNORE_ERRORS="$IGNORE_ERRORS" \
				"package/$PKG/refresh" V=s
			[ "$BUILD" = '1' ] && endgroup

			if ! git -C "$PATCHES_DIR" diff --quiet -- .; then
				echo "Dirty patches detected, please refresh and review the diff"
				git -C "$PATCHES_DIR" checkout -- .
				exit 1
			fi

			group "make package/$PKG/clean"
			make \
				BUILD_LOG="$BUILD_LOG" \
				IGNORE_ERRORS="$IGNORE_ERRORS" \
				"package/$PKG/clean" V=s
			endgroup
		fi

		FILES_DIR=$(find /feed -path "*/$PKG/files")
		if [ -d "$FILES_DIR" ] && [ -z "$NO_SHFMT_CHECK" ]; then
			find "$FILES_DIR" -name "*.init" -exec shfmt -w -sr -s '{}' \;
			if ! git -C "$FILES_DIR" diff --quiet -- .; then
				echo "init script must be formatted. Please run through shfmt -w -sr -s"
				git -C "$FILES_DIR" checkout -- .
				exit 1
			fi
		fi
	done

	if [ "$BUILD" != '1' ]; then
		echo 'Skipping build'
		exit
	fi

	make \
		-f .config \
		-f tmp/.packagedeps \
		-f <(echo "\$(info \$(sort \$(package-y) \$(package-m)))"; echo -en "a:\n\t@:") \
			| tr ' ' '\n' > enabled-package-subdirs.txt

	RET=0

	# One compile attempt of a package at the given parallelism.
	#
	# With CONFIG_AUTOREMOVE switched OFF, explicitly. The SDK turns it on:
	# its own Config.in has `default y` (target/sdk/files/Config.in:118-120,
	# OpenWrt 9ed087e0dd, 2026-09-11), so the fresh defconfig above always
	# carries it — leaving it off this command line changed nothing, as run
	# 36530755329 showed (still 11 clean-builds per 25.12 leg). Each package
	# here is its own make, and with AUTOREMOVE every make first runs
	# `make -q` on each dependency and clean-builds any it cannot prove
	# current (include/subdir.mk:52-60), after emptying the build dirs of
	# what it compiled (include/package.mk:307-312). package/kernel/linux
	# fails that check, so every feed package that depends on a kmod rebuilt
	# the whole kernel package: 20-55 min each, 146-300 min per 25.12 leg,
	# aarch64_generic cut off at the 300-min limit. An empty value on the
	# command line overrides the .config one in every sub-make, and both
	# tests (`ifdef` there, `ifneq ($(CONFIG_AUTOREMOVE),)` in package.mk)
	# read it as off. The build dirs stay until the container goes.
	pkg_compile() {
		make \
			BUILD_LOG="$BUILD_LOG" \
			IGNORE_ERRORS="$IGNORE_ERRORS" \
			CONFIG_AUTOREMOVE= \
			V="$V" \
			-j "$1" \
			"package/$PKG/compile"
	}

	# ONE make for all of them first. A make per package re-examines every
	# shared dependency each time, and on openwrt-25.12 something in that
	# chain is rebuilt on every invocation: run 36573068015 spent 10-15
	# silent minutes after `ucode compile` before each wwand-family package
	# (snapshot: once, then seconds), 278 of its 300 allowed minutes in all.
	# One invocation evaluates each dependency once. The per-package loop
	# below stays as the fallback: it is what retries a package serially
	# (the hostapd race) and names the one that really fails.
	BUILD_PKGS=""
	for PKG in $PACKAGES; do
		if ! grep -m1 -qE "(^|/)$PKG$" enabled-package-subdirs.txt; then
			echo "::warning file=$PKG::Skipping $PKG due to unsupported architecture"
			continue
		fi
		BUILD_PKGS="$BUILD_PKGS $PKG"
	done

	ALL_DONE=0
	if [ -n "$BUILD_PKGS" ]; then
		group "compile all at once:$BUILD_PKGS"
		# shellcheck disable=SC2046  # one target per package is the point
		if make \
			BUILD_LOG="$BUILD_LOG" \
			IGNORE_ERRORS="$IGNORE_ERRORS" \
			CONFIG_AUTOREMOVE= \
			V="$V" \
			-j "$NPROC" \
			$(for P in $BUILD_PKGS; do printf 'package/%s/compile ' "$P"; done); then
			ALL_DONE=1
		else
			echo "::warning::the combined compile failed, building package by package"
		fi
		endgroup
	fi

	[ "$ALL_DONE" = 1 ] || for PKG in $BUILD_PKGS; do
		# Second attempt at -j1 before giving up. Reason: hostapd sets
		# PKG_PARALLEL_VARIANTS (upstream b029d56e), but its variants DO share
		# files outside their build directories -- which that feature forbids.
		# Every variant shipping hostapd-utils/wpa-cli/eapol-test writes the
		# global $(TMP_DIR)/<pkg>.list (include/package-pack.mk; TMP_DIR is
		# $(TOPDIR)/tmp) and the same bin/packages/… apk, so two overlapping
		# variants produce "mv: cannot stat '/builder/tmp/hostapd-utils.list'"
		# or "Package wpa-cli is missing dependencies for the following
		# libraries". Only snapshot is affected (25.12 has no such hostapd) and
		# only sometimes: bounding -j narrowed it from 7 legs of 16 to 1
		# (36220704725, snapshot/x86_64, variant supplicant-mini) but cannot
		# close it. -j1 builds the variants one after another, so the race is
		# gone; a package that fails serially too is a real error and stays red.
		rc=0
		pkg_compile "$NPROC" || rc=$?
		if [ "$rc" -ne 0 ]; then
			echo "::warning file=$PKG::$PKG failed at -j$NPROC (rc=$rc), retrying serially with -j1"
			rc=0
			pkg_compile 1 || rc=$?
		fi
		if [ "$rc" -ne 0 ]; then
			RET=$rc
			break
		fi
	done
fi

if [ "$INDEX" = '1' ];then
	group "make package/index"
	make \
		CONFIG_SIGNED_PACKAGES="$CONFIG_SIGNED_PACKAGES" \
		V=s \
		package/index
	endgroup
fi

# /artifacts is a volume (different filesystem) and may hold leftovers from
# a previous job — plain `mv` refuses a non-empty target across devices.
# Clear and copy instead.
if [ -d bin/ ]; then
	rm -rf /artifacts/bin
	cp -a bin /artifacts/
	rm -rf bin/
fi

if [ -d logs/ ]; then
	rm -rf /artifacts/logs
	cp -a logs /artifacts/
	rm -rf logs/
fi

exit "$RET"
