#!/bin/sh
# BPI-R4 Pro 8X - install OpenWrt to an NVMe SSD from the running eMMC system.
#
# For the "eMMC U-Boot boots NVMe" setup: the boot switch stays on eMMC and the
# eMMC U-Boot (built with NVMe support) loads the kernel from the SSD.
#
# Writes ONLY the NVMe disk. It does not touch the NAND, the eMMC or any U-Boot
# environment, so the boot order is unchanged until the eMMC U-Boot itself is
# updated.
#
# Layout:
#   p1  512 MiB  ext4  "boot"        /bpi-r4-pro-8x-emmcboot.itb (read by U-Boot)
#   p2   16 GiB  raw   "production"  the same FIT (squashfs root + f2fs overlay)
#   p3   rest    LVM   "lvm"         volume group for the NVMe-oF volumes
#
# The ITB name differs on purpose from the one the NAND U-Boot looks for
# (/bpi-r4-pro-8x.itb), so a boot from NAND still starts the NAND system.
#
# Usage: install-nvme-from-emmc.sh [path/to/bpi-r4-pro-8x.itb]

ITB="${1:-/tmp/bpi-r4-pro-8x.itb}"
ITB_NAME="bpi-r4-pro-8x-emmcboot.itb"
DISK=/dev/nvme0n1
VG=nvmevg
MNT=/tmp/nvme-install
MIN_SECTORS=62500000	# 32 GB in 512-byte sectors
CHOSEN=/sys/firmware/devicetree/base/chosen

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

die() { printf "\n${RED}ERROR: %s${NC}\n\n" "$*" >&2; exit 1; }
step() { printf "\n[ %s ] %s\n" "$1" "$2"; }
ok() { printf "        ${GREEN}OK${NC} -- %s\n" "$*"; }

printf "\n=================================================\n"
printf "  BPI-R4 Pro 8X - Install OpenWrt to NVMe (from eMMC)\n"
printf "=================================================\n"

# -- 1. Boot medium -----------------------------------------------------------
step 1/8 "Checking boot medium..."
grep -q 'ubi\.block' /proc/cmdline && die "Booted by the NAND U-Boot. Run this from the eMMC system."
[ -e "$CHOSEN/rootdisk" ] && [ -e "$CHOSEN/rootdisk-emmc" ] || die "Cannot tell the root device (no /chosen/rootdisk-emmc)."
cmp -s "$CHOSEN/rootdisk" "$CHOSEN/rootdisk-emmc" || die "The running root is not the eMMC production system."
ok "running from the eMMC production system"

# -- 2. Tools and image -------------------------------------------------------
step 2/8 "Checking tools and image..."
for t in sgdisk wipefs partprobe mkfs.ext4 blkid fwtool lvm; do
	command -v "$t" >/dev/null 2>&1 || die "Required tool missing: $t"
done
. /lib/functions.sh
. /lib/upgrade/common.sh
[ -f "$ITB" ] || die "$ITB not found. Copy bpi-r4-pro-8x.itb to /tmp first."
[ "$(get_magic_long "$ITB")" = "d00dfeed" ] || die "$ITB is not a FIT image."
ok "$ITB"

# -- 3. NVMe disk -------------------------------------------------------------
step 3/8 "Checking NVMe disk..."
[ -b "$DISK" ] || die "$DISK not found. The SSD must be in slot CN14 (M-key)."
SECTORS=$(cat "/sys/block/${DISK##*/}/size" 2>/dev/null)
[ -n "$SECTORS" ] && [ "$SECTORS" -ge "$MIN_SECTORS" ] || die "$DISK is smaller than 32 GB."
grep -q "^${DISK}" /proc/mounts && die "A partition of $DISK is mounted. Unmount it first (and keep fstab anon_mount at 0)."
ok "$DISK, $((SECTORS / 2097152)) GiB"

# -- 4. SMART -----------------------------------------------------------------
step 4/8 "Checking disk health (SMART)..."
SMART_OUT=$(smartctl -a "$DISK" 2>/dev/null)
if [ -z "$SMART_OUT" ]; then
	printf "        ${YELLOW}WARNING: no SMART data, health check skipped.${NC}\n"
else
	FAIL=0
	printf "        Disk    : %s\n" "$(echo "$SMART_OUT" | grep 'Model Number' | sed 's/.*: *//')"
	printf "        Serial  : %s\n" "$(echo "$SMART_OUT" | grep 'Serial Number' | sed 's/.*: *//')"
	echo "$SMART_OUT" | grep 'SMART overall-health' | grep -q FAILED && { printf "        ${RED}[FAIL] SMART overall-health${NC}\n"; FAIL=1; }
	CRIT=$(echo "$SMART_OUT" | grep 'Critical Warning' | awk '{print $NF}')
	[ -n "$CRIT" ] && [ "$CRIT" != "0x00" ] && { printf "        ${RED}[FAIL] Critical Warning: %s${NC}\n" "$CRIT"; FAIL=1; }
	SPARE=$(echo "$SMART_OUT" | grep 'Available Spare:' | awk '{print $NF}' | tr -d '%')
	[ -n "$SPARE" ] && [ "$SPARE" -lt 10 ] && { printf "        ${RED}[FAIL] Available Spare: %s%%${NC}\n" "$SPARE"; FAIL=1; }
	USED=$(echo "$SMART_OUT" | grep 'Percentage Used' | awk '{print $NF}' | tr -d '%')
	[ -n "$USED" ] && [ "$USED" -ge 100 ] && { printf "        ${RED}[FAIL] Percentage Used: %s%%${NC}\n" "$USED"; FAIL=1; }
	[ "$FAIL" = 1 ] && die "The disk is not suitable for installation."
	ok "spare ${SPARE:-?}%, used ${USED:-?}%"
fi

# -- 5. Confirmation ----------------------------------------------------------
step 5/8 "Confirmation"
if blkid "${DISK}p3" 2>/dev/null | grep -q LVM2_member; then
	printf "        ${YELLOW}%sp3 already holds an LVM physical volume. ALL its volumes will be destroyed.${NC}\n" "$DISK"
	printf "        Type DESTROY-LVM to continue: "
	read ANSWER
	[ "$ANSWER" = "DESTROY-LVM" ] || die "Cancelled."
	[ -x /etc/init.d/nvmet ] && /etc/init.d/nvmet stop 2>/dev/null
	lvm vgchange -an >/dev/null 2>&1
fi
printf "        ${RED}Everything on %s will be erased.${NC} Type YES to continue: " "$DISK"
read ANSWER
[ "$ANSWER" = "YES" ] || die "Cancelled."

# -- 6. Partitioning ----------------------------------------------------------
step 6/8 "Partitioning $DISK..."
wipefs -a "${DISK}p3" >/dev/null 2>&1
sgdisk --zap-all "$DISK" >/dev/null 2>&1
wipefs -a "$DISK" >/dev/null 2>&1
dd if=/dev/zero of="$DISK" bs=1M count=16 conv=fsync 2>/dev/null
sgdisk -n 1:1M:+512M -t 1:8300 -c 1:boot \
       -n 2:0:+16G   -t 2:FFFF -c 2:production \
       -n 3:0:0      -t 3:8E00 -c 3:lvm "$DISK" >/dev/null || die "sgdisk failed."
partprobe "$DISK" 2>/dev/null
sleep 2
for p in 1 2 3; do [ -b "${DISK}p$p" ] || die "${DISK}p$p did not appear."; done
ok "p1 boot, p2 production, p3 lvm"

# -- 7. System ----------------------------------------------------------------
step 7/8 "Writing the system..."
mkfs.ext4 -q -F -L boot "${DISK}p1" || die "mkfs.ext4 on ${DISK}p1 failed."
mkdir -p "$MNT"
mount -t ext4 "${DISK}p1" "$MNT" || die "Cannot mount ${DISK}p1."
cp "$ITB" "$MNT/$ITB_NAME" && sync || { umount "$MNT"; die "Copying the ITB to p1 failed."; }
umount "$MNT"
ok "kernel on p1 as /$ITB_NAME"

# Same pipeline as emmc_upgrade_fit: the FIT without its metadata trailer.
BLOCKS=$(($(get_image "$ITB" | fwtool -i /dev/null -T - | dd of="${DISK}p2" bs=512 2>&1 | grep "records out" | cut -d' ' -f1)))
sync
[ "$BLOCKS" -gt 1000 ] || die "Writing the FIT to p2 failed."
ok "root filesystem on p2 ($BLOCKS blocks)"

printf "\n        Carry the current configuration over to the NVMe system? [Y/n] "
read ANSWER
case "$ANSWER" in
n|N)
	dd if=/dev/zero of="${DISK}p2" bs=512 seek="$BLOCKS" count=8 conv=fsync 2>/dev/null
	ok "NVMe system starts with factory defaults (192.168.1.1)"
	;;
*)
	# Same place emmc_copy_config uses: the backup right behind the FIT is
	# picked up as the initial overlay content on first boot.
	if sysupgrade -b /tmp/nvme-seed.tgz && dd if=/tmp/nvme-seed.tgz of="${DISK}p2" bs=512 seek="$BLOCKS" conv=fsync 2>/dev/null; then
		ok "configuration seeded"
	else
		dd if=/dev/zero of="${DISK}p2" bs=512 seek="$BLOCKS" count=8 conv=fsync 2>/dev/null
		printf "        ${YELLOW}WARNING: seeding failed; restore a backup with 'sysupgrade -r' after the first NVMe boot.${NC}\n"
	fi
	rm -f /tmp/nvme-seed.tgz
	;;
esac

# -- 8. LVM -------------------------------------------------------------------
step 8/8 "Creating the LVM volume group..."
if lvm pvcreate -ff -y "${DISK}p3" >/dev/null 2>&1 && lvm vgcreate "$VG" "${DISK}p3" >/dev/null 2>&1; then
	ok "volume group $VG on ${DISK}p3"
else
	printf "        ${YELLOW}WARNING: could not create the volume group now. After the first NVMe boot run:${NC}\n"
	printf "          lvm pvcreate %sp3 && lvm vgcreate %s %sp3\n" "$DISK" "$VG" "$DISK"
fi

printf "\n${GREEN}=================================================\n"
printf "  NVMe is prepared.\n"
printf "=================================================${NC}\n"
printf "  The boot order has NOT changed. The board boots from the SSD once the\n"
printf "  eMMC U-Boot with NVMe support and its default environment are in place.\n"
printf "  'boot-emmc' / 'boot-nvme' switch between the two systems afterwards.\n\n"
