# Cuentas del sistema que la imagen necesita y que no pueden vivir en git.
#
# passwd y group son ficheros del overlay (boards/<board>/files/etc/), sin
# secretos. shadow sí tiene hashes, así que se genera al construir, en el árbol
# de build (openwrt/files), a partir de SOPS de x96max. Nunca se escribe en el
# repo.
#
# Variables de SOPS que lee (kairos-x96max, machines/x96max/secrets.enc.yaml):
#   OPENWRT_TOFU_PASSWORD      contraseña de LuCI del usuario tofu (texto plano)
#   OPENWRT_ROOT_PASSWORD_HASH hash de root tal cual está en /etc/shadow del router
#                              (ya hasheado; no se vuelve a hashear)
# Ruta del fichero cifrado: OPENWRT_SECRETS (por defecto, el de kairos-x96max
# junto a este repo). Clave age: SOPS_AGE_KEY, o la de Keychain (sops-age-key).

add_accounts() {
	local secrets=${OPENWRT_SECRETS:-$REPO/../../kairos-x96max/machines/x96max/secrets.enc.yaml}
	[ -f "$secrets" ] || { echo "falta $secrets (OPENWRT_SECRETS)" >&2; return 1; }

	if [ -z "${SOPS_AGE_KEY:-}" ]; then
		SOPS_AGE_KEY=$(security find-generic-password -a "$USER" -s sops-age-key -w) \
			|| { echo "no hay clave age (SOPS_AGE_KEY o Keychain sops-age-key)" >&2; return 1; }
		export SOPS_AGE_KEY
	fi

	local tofu_pw root_hash tofu_hash
	tofu_pw=$(sops -d --extract '["OPENWRT_TOFU_PASSWORD"]' "$secrets") \
		|| { echo "OPENWRT_TOFU_PASSWORD no está en SOPS" >&2; return 1; }
	root_hash=$(sops -d --extract '["OPENWRT_ROOT_PASSWORD_HASH"]' "$secrets" 2>/dev/null) || root_hash=
	[ -n "$root_hash" ] || { echo "falta OPENWRT_ROOT_PASSWORD_HASH en SOPS (hash de root del router; ver README)" >&2; return 1; }

	tofu_hash=$(printf '%s' "$tofu_pw" | openssl passwd -6 -stdin)
	unset tofu_pw

	# Cuentas de sistema bloqueadas (*), como en el router; root y tofu con hash.
	mkdir -p files/etc
	umask 077
	{
		printf 'root:%s:0:0:99999:7:::\n' "$root_hash"
		for u in daemon ftp network nobody avahi ntp dbus dnsmasq docker logd rsyncd ubus minidlna p910nd; do
			printf '%s:*:0:0:99999:7:::\n' "$u"
		done
		printf 'tofu:%s:0:0:99999:7:::\n' "$tofu_hash"
	} > files/etc/shadow
	chmod 600 files/etc/shadow
	echo "shadow generado en files/etc/shadow (root y tofu desde SOPS)"
}
