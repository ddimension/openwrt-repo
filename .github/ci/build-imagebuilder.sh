#!/bin/bash
# ImageBuilder-Bau (apk) fuer upstream-Geraete (nr7101, lte3301-plus) — kein
# Toolchain-Build. Bindet den wwand-Feed aus gh-pages SIGNIERT ein (Public-Key in
# keys/, CONFIG_SIGNATURE_CHECK bleibt an). Laeuft im openwrt-builder-Container.
# Mounts: /ci (Repo-Checkout: dieses Skript + keys/), /work (Scratch), /out (Artefakte).
# Env: BASE      OpenWrt-Basis: master (snapshot-IB) | stable (neuestes 25.12.x)
#      GHP_DIR   Release-Verzeichnis im Feed: snapshot | openwrt-25.12
#      FEED_CHANNEL  Feed-Kanal [stable] — Images bauen immer gegen stable
#      DEVICES ARCH FEED_ROOT
set -euo pipefail

: "${BASE:?}"; : "${DEVICES:?}"; : "${GHP_DIR:?}"
ARCH="${ARCH:-mipsel_24kc}"
FEED_ROOT="${FEED_ROOT:-https://ddimension.github.io/openwrt-repo}"
FEED_CHANNEL="${FEED_CHANNEL:-stable}"
export HOME=/home/builder
cd /work

# 1) offiziellen ramips/mt7621 ImageBuilder holen (snapshot bzw. neuestes 25.12.x)
if [ "$BASE" = "master" ]; then
	IB_DIR="https://downloads.openwrt.org/snapshots/targets/ramips/mt7621"
else
	REL="$(wget -qO- https://downloads.openwrt.org/releases/ | grep -oE '25\.12\.[0-9]+/' | tr -d / | sort -V | uniq | tail -1)"
	[ -n "$REL" ] || { echo "FEHLER: keine 25.12.x Release gefunden"; exit 2; }
	echo "stable release: $REL"
	IB_DIR="https://downloads.openwrt.org/releases/${REL}/targets/ramips/mt7621"
fi
IBFILE="$(wget -qO- "$IB_DIR/" | grep -oE 'openwrt-imagebuilder-[^"]*ramips-mt7621\.Linux-x86_64\.tar\.(zst|xz)' | head -1)"
[ -n "$IBFILE" ] || { echo "FEHLER: ImageBuilder nicht gefunden unter $IB_DIR"; exit 2; }
echo "::group::download $IBFILE"
wget -qO ib.tar "$IB_DIR/$IBFILE"
rm -rf ib && mkdir ib && tar -C ib --strip-components=1 -xaf ib.tar
echo "::endgroup::"
cd ib

# 2) wwand-Feed SIGNIERT einbinden
cp -f /ci/keys/ddimension.pem keys/ddimension.pem
FEED="${FEED_ROOT}/${FEED_CHANNEL}/${GHP_DIR}/${ARCH}"
echo "${FEED}/packages.adb" >> repositories
echo "signierter Feed: ${FEED}/packages.adb (Key: keys/ddimension.pem)"

# wwand itself is backend-neutral: every backend the full builds carry
# (config.wwand) goes in here too. With wwand-qmi alone, a sysupgrade took the
# MBIM backend away from an LTE3301-PLUS whose EG06 runs in MBIM mode, and the
# modem stayed UNRESOLVED ("wwand-mbim package not installed") until it was
# installed by hand (2026-10-30). wwand-qmi is also the hard dependency of
# wwand-esim, which carries the eSIM/eUICC profile management -- wwand-lpac
# only ships the lpac binary.
# ddimension-feed comes from the same stable tree and names it: the flashed
# device follows this feed's stable channel, key included, with no bootstrap.
# What wwand-ims needs (IPsec, the null cipher, ip-full, ucode-mod-socket),
# VoWiFi's strongSwan (charon over vici, EAP-AKA with ext-aka, p-cscf,
# epdg-idr; the feed's copy, its r1xx sorts above the release's) with the
# XFRM interface (kmod-xfrm-interface, xfrm), and the bench tools: as
# config.wwand, where the reasons are — wwand-ims itself stays out there
# too. The ImageBuilder resolves the kmods from the image's own release.
PKGS="wwand wwand-qmi wwand-mbim wwand-ncm wwand-mhi wwand-esim wwand-lpac \
luci-app-wwand luci-proto-wwand \
ddimension-feed \
umbim mbim-utils kmod-usb-net-cdc-mbim kmod-usb-net-qmi-wwan kmod-rmnet \
kmod-usb-serial-option kmod-vrf luci lldpd \
kmod-ipsec kmod-ipsec4 kmod-ipsec6 kmod-crypto-null ip-full ucode-mod-socket \
tcpdump pciutils usbutils"
VOWIFI="strongswan strongswan-charon strongswan-mod-vici strongswan-swanctl \
strongswan-mod-kernel-netlink strongswan-mod-socket-default strongswan-mod-random \
strongswan-mod-kdf strongswan-mod-aes strongswan-mod-gcm strongswan-mod-sha1 \
strongswan-mod-sha2 strongswan-mod-hmac strongswan-mod-mgf1 strongswan-mod-gmp \
strongswan-mod-curve25519 strongswan-mod-x509 strongswan-mod-pubkey \
strongswan-mod-pkcs1 strongswan-mod-pem strongswan-mod-constraints \
strongswan-mod-eap-identity strongswan-mod-eap-aka strongswan-mod-fips-prf \
strongswan-mod-ext-aka strongswan-mod-eap-simaka-pseudonym \
strongswan-mod-eap-simaka-reauth strongswan-mod-p-cscf strongswan-mod-epdg-idr \
kmod-xfrm-interface kmod-crypto-gcm xfrm"
# VoWiFi only with a feed tree that carries it: the stable tree is the newest
# RELEASE, these scripts come from main, and a release from before the feed's
# strongswan (2026.11.16: none, it came to main on 2026-11-21) has no ext-aka,
# eap-aka, p-cscf or epdg-idr -- asking for them fails `make image` on every
# profile. ext-aka is the marker: only this feed builds it. The list goes
# through a variable, not a pipe into `grep -q`: under pipefail the early exit
# of grep -q can SIGPIPE `make` and turn a hit into a miss.
IB_PKGS="$(make package_list 2>/dev/null || true)"
if printf '%s\n' "$IB_PKGS" | grep '^strongswan-mod-ext-aka-[0-9]' >/dev/null; then
	PKGS="$PKGS $VOWIFI"
else
	echo "::notice::Feed-Stand ohne VoWiFi (kein strongswan-mod-ext-aka): Image ohne strongSwan"
fi

# 3) je Geraet ein Image (Signaturpruefung aktiv)
#
# Retry gegen den Publish-Race: unmittelbar nach einem Feed-Publish kann der
# Pages-CDN noch das vorherige packages.adb ausliefern, waehrend die darin
# genannten .apk-Dateien bereits ersetzt sind -- apk bricht dann mit
# "wget: exited with error 8" / "unexpected end of file" ab. Der Workflow wartet
# vorher, bis der stable-Baum den Stempel (.published) des ausloesenden Commits
# traegt; das hier faengt die Rest-Latenz ab. Jeder Versuch laedt den Index neu,
# ein zweiter Anlauf sieht also den frischen Stand.
make_image() {
	local profile="$1" attempt rc

	for attempt in 1 2 3; do
		rc=0
		make image PROFILE="$profile" PACKAGES="$PKGS" || rc=$?
		[ "$rc" -eq 0 ] && return 0
		if [ "$attempt" -eq 3 ]; then
			echo "FEHLER: make image PROFILE=$profile nach $attempt Versuchen fehlgeschlagen"
			return "$rc"
		fi
		echo "make image PROFILE=$profile fehlgeschlagen (Versuch $attempt/3, rc=$rc) --"
		echo "vermutlich noch ein veralteter Feed-Index; 90 s warten und neu versuchen"
		sleep 90
	done
}

for d in $DEVICES; do
	echo "::group::make image PROFILE=$d ($BASE)"
	make_image "$d"
	echo "::endgroup::"
done

# 4) Artefakte
dst="/out/ramips-mt7621-${BASE}"
mkdir -p "$dst"
cp -a bin/targets/ramips/mt7621/. "$dst/" 2>/dev/null || true
echo "=== artefakte ==="
find "$dst" -maxdepth 1 -type f \( -name '*.bin' -o -name '*.manifest' -o -name 'sha256sums' \) -printf '  %f\n' | sort
