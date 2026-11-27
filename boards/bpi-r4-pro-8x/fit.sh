export_fitblk_bootdev() {
	[ -e /sys/firmware/devicetree/base/chosen/rootdisk ] || return
	local rootdisk="$(cat /sys/firmware/devicetree/base/chosen/rootdisk)"
	local handle bootdev
	for handle in /sys/class/mtd/mtd*/of_node/volumes/*/phandle; do
		[ ! -e "$handle" ] && continue
		if [ "$rootdisk" = "$(cat "$handle")" ]; then
			if [ -e "${handle%/phandle}/volname" ]; then
				export CI_KERNPART="$(cat "${handle%/phandle}/volname")"
			elif [ -e "${handle%/phandle}/volid" ]; then
				export CI_KERNVOLID="$(cat "${handle%/phandle}/volid")"
			else
				return
			fi
			export CI_UBIPART="$(cat "${handle%%/of_node*}/name")"
			export CI_METHOD="ubi"
			return
		fi
	done
	for handle in /sys/class/mtd/mtd*/of_node/phandle; do
		[ ! -e "$handle" ] && continue
		if [ "$rootdisk" = "$(cat $handle)" ]; then
			bootdev="${handle%/of_node/phandle}"
			bootdev="${bootdev#/sys/class/mtd/}"
			export PART_NAME="/dev/$bootdev"
			export CI_METHOD="default"
			return
		fi
	done
	for handle in /sys/class/block/*/of_node/phandle; do
		[ ! -e "$handle" ] && continue
		if [ "$rootdisk" = "$(cat $handle)" ]; then
			bootdev="${handle%/of_node/phandle}"
			bootdev="${bootdev#/sys/class/block/}"
			export EMMC_KERN_DEV="/dev/$bootdev"
			export CI_METHOD="emmc"
			return
		fi
	done
	for handle in /sys/devices/platform/soc/*/of_node/phandle; do
		[ ! -e "$handle" ] && continue
		if [ "$rootdisk" = "$(cat $handle)" ]; then
			export CI_METHOD="nvme"
			return
		fi
	done
}

nvme_do_upgrade() {
	local itb="$1"
	local mnt=/mnt/nvme_upgrade
	# The eMMC U-Boot loads a differently named ITB than the NAND U-Boot, so
	# that a boot from NAND with the SSD installed still starts the NAND system.
	local itb_name="bpi-r4-pro-8x-emmcboot.itb"
	grep -q 'ubi\.block' /proc/cmdline && itb_name="bpi-r4-pro-8x.itb"

	# Kernel: the ITB file on p1 (ext4), replaced atomically.
	mkdir -p $mnt
	if ! mount /dev/nvme0n1p1 $mnt; then
		echo "ERROR: Cannot mount /dev/nvme0n1p1"
		return 1
	fi
	if ! cp "$itb" $mnt/$itb_name.new; then
		rm -f $mnt/$itb_name.new
		umount $mnt
		echo "ERROR: Cannot write the ITB to /dev/nvme0n1p1"
		return 1
	fi
	sync
	mv $mnt/$itb_name.new $mnt/$itb_name
	sync
	umount $mnt

	# Root filesystem: the raw FIT on p2, written by the eMMC helper. It sets
	# EMMC_KERNEL_BLOCKS, and with CI_METHOD=emmc platform_copy_config then
	# puts the config backup right behind the FIT (emmc_copy_config), so the
	# settings survive the upgrade exactly as on eMMC.
	export EMMC_KERN_DEV=/dev/nvme0n1p2
	emmc_upgrade_fit "$itb"
	sync
	export CI_METHOD=emmc
}

fit_do_upgrade() {
	export_fitblk_bootdev
	[ -n "$CI_METHOD" ] || return 1
	[ -e /dev/fit0 ] && fitblk /dev/fit0
	[ -e /dev/fitrw ] && fitblk /dev/fitrw
	case "$CI_METHOD" in
	emmc)
		emmc_do_upgrade "$1"
		;;
	default)
		default_do_upgrade "$1"
		;;
	ubi)
		nand_do_upgrade "$1"
		;;
	nvme)
		nvme_do_upgrade "$1"
		;;
	esac
}

fit_check_image() {
	local magic="$(get_magic_long "$1")"
	[ "$magic" != "d00dfeed" ] && {
		echo "Invalid image type."
		return 74
	}
	fit_check_sign -f "$1" >/dev/null || return 74
}