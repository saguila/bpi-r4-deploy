# Shared helpers for /etc/init.d/nvmet and /usr/sbin/nvmet-vol.
# Drives the kernel NVMe target through configfs; needs /lib/functions.sh.
#
# Every nv_add_* is idempotent, so "start" can be run again (for example when
# the storage interface comes up) without disturbing connected initiators.

NV=/sys/kernel/config/nvmet
NV_VG=nvmevg
NV_PREFIX=

nv_log() { logger -t nvmet "$*"; echo "nvmet: $*" >&2; }

nv_mount() {
	grep -q ' /sys/kernel/config configfs ' /proc/mounts || \
		mount -t configfs none /sys/kernel/config 2>/dev/null
	[ -d "$NV" ]
}

nv_load_globals() {
	config_get NV_VG global vg nvmevg
	config_get NV_PREFIX global nqn_prefix 'nqn.2026-11.lan.bpi-r4:'
}

# nv_wait_addr <ipv4> - wait up to 30 s for a local address
nv_wait_addr() {
	local i=0
	[ "$1" = "0.0.0.0" ] && return 0
	while ! ip -4 -o addr show | grep -q " $1/"; do
		i=$((i + 1))
		[ "$i" -gt 30 ] && return 1
		sleep 1
	done
}

# config_foreach callback: section type "host"
nv_add_host() {
	local nqn
	config_get nqn "$1" nqn
	[ -n "$nqn" ] || return 0
	[ -d "$NV/hosts/$nqn" ] || mkdir "$NV/hosts/$nqn"
}

# config_foreach callback: section type "port"
nv_add_port() {
	local id addr svc
	config_get id "$1" portid 1
	config_get addr "$1" traddr
	config_get svc "$1" trsvcid 4420
	[ -n "$addr" ] || return 0
	[ -d "$NV/ports/$id" ] && return 0
	nv_wait_addr "$addr" || { nv_log "address $addr is not up, port $id skipped"; return 0; }
	mkdir "$NV/ports/$id" || return 0
	echo -n tcp > "$NV/ports/$id/addr_trtype"
	echo -n ipv4 > "$NV/ports/$id/addr_adrfam"
	echo -n "$addr" > "$NV/ports/$id/addr_traddr"
	echo -n "$svc" > "$NV/ports/$id/addr_trsvcid"
}

# nv_subsys_nqn <section> - NQN of a subsystem section
nv_subsys_nqn() {
	local lv nqn
	config_get lv "$1" lv "$1"
	config_get nqn "$1" nqn "${NV_PREFIX}${lv}"
	echo "$nqn"
}

# list callback: nv_link_host <alias> <subsystem dir>
nv_link_host() {
	local nqn
	config_get nqn "$1" nqn
	[ -n "$nqn" ] || { nv_log "host '$1' is not defined"; return 0; }
	[ -d "$NV/hosts/$nqn" ] || mkdir "$NV/hosts/$nqn"
	[ -L "$2/allowed_hosts/$nqn" ] || ln -s "$NV/hosts/$nqn" "$2/allowed_hosts/$nqn"
}

# config_foreach callback: section type "subsystem"
nv_add_subsys() {
	local en lv vg uuid nqn id s
	config_get_bool en "$1" enabled 1
	[ "$en" = 1 ] || return 0
	config_get lv "$1" lv "$1"
	config_get vg "$1" vg "$NV_VG"
	config_get uuid "$1" uuid
	config_get id "$1" portid 1
	nqn=$(nv_subsys_nqn "$1")
	s="$NV/subsystems/$nqn"

	[ -b "/dev/$vg/$lv" ] || { nv_log "/dev/$vg/$lv missing, $nqn skipped"; return 0; }
	[ -d "$NV/ports/$id" ] || { nv_log "port $id missing, $nqn skipped"; return 0; }

	if [ ! -d "$s" ]; then
		mkdir "$s" || return 0
		echo -n 0 > "$s/attr_allow_any_host"
		# A stable serial; the kernel default is random on every boot.
		[ -n "$uuid" ] && echo -n "$(echo "$uuid" | tr -d '-' | cut -c1-20)" > "$s/attr_serial" 2>/dev/null
	fi
	if [ ! -d "$s/namespaces/1" ]; then
		mkdir "$s/namespaces/1" || return 0
		echo -n "/dev/$vg/$lv" > "$s/namespaces/1/device_path"
		[ -n "$uuid" ] && echo -n "$uuid" > "$s/namespaces/1/device_uuid"
		echo -n 1 > "$s/namespaces/1/enable" || { nv_log "enabling $nqn failed"; return 0; }
	fi
	config_list_foreach "$1" host nv_link_host "$s"
	[ -L "$NV/ports/$id/subsystems/$nqn" ] || \
		ln -s "$s" "$NV/ports/$id/subsystems/$nqn" || nv_log "exporting $nqn on port $id failed"
}

# nv_del_subsys <nqn> - disconnects its initiators
nv_del_subsys() {
	local s="$NV/subsystems/$1" l n
	[ -d "$s" ] || return 0
	for l in "$NV"/ports/*/subsystems/"$1" "$s"/allowed_hosts/*; do
		[ -L "$l" ] && rm -f "$l"
	done
	for n in "$s"/namespaces/*; do
		[ -d "$n" ] || continue
		echo -n 0 > "$n/enable"
		rmdir "$n"
	done
	rmdir "$s"
}

# nv_unlink_host <nqn of subsystem> <nqn of host>
nv_unlink_host() {
	[ -L "$NV/subsystems/$1/allowed_hosts/$2" ] && rm -f "$NV/subsystems/$1/allowed_hosts/$2"
	return 0
}

# nv_clear - remove the whole target configuration
nv_clear() {
	local d
	for d in "$NV"/subsystems/*; do
		[ -d "$d" ] && nv_del_subsys "${d##*/}"
	done
	for d in "$NV"/ports/* "$NV"/hosts/*; do
		[ -d "$d" ] && rmdir "$d"
	done
	return 0
}

# nv_apply - bring configfs in line with /etc/config/nvmet (additive)
nv_apply() {
	config_load nvmet
	nv_load_globals
	config_foreach nv_add_host host
	config_foreach nv_add_port port
	config_foreach nv_add_subsys subsystem
}
