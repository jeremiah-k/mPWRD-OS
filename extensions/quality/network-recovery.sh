#
# Re-activate NetworkManager-managed connections that failed to come up at
# boot or after a link drop. Runs as a periodic systemd timer and uses only
# the profiles already known to NetworkManager; interfaces and profiles are
# discovered dynamically, so it works unchanged on every supported board.
# Devices holding an active connection (provisioning hotspots, AP mode) are
# never touched.
#
function pre_install_distribution_specific__network_recovery() {
	display_alert "Extension: ${EXTENSION}" "Install network recovery service and timer" "info"

	local script_path="${SDCARD}/usr/local/sbin/mpwrd-net-recovery"
	local service_path="${SDCARD}/etc/systemd/system/mpwrd-net-recovery.service"
	local timer_path="${SDCARD}/etc/systemd/system/mpwrd-net-recovery.timer"

	cat > "${script_path}" <<'EOF'
#!/usr/bin/env bash
# Re-activate NetworkManager connections that failed to come up at boot or
# after a link drop. Only devices sitting in the disconnected state with a
# usable link are activated; anything with an active connection (hotspots,
# provisioning, AP mode) is left alone.
set -u

log() {
	if command -v logger >/dev/null 2>&1; then
		logger -t mpwrd-net-recovery "$*"
	fi
}

# Return 0 when the device is in the disconnected state and safe to activate.
is_disconnected() {
	local dev="$1" state
	state="$(nmcli -g GENERAL.STATE device show "$dev" 2>/dev/null)" || return 1
	[ "${state}" = "30 (disconnected)" ]
}

recover_ethernet() {
	local dev="$1"
	local carrier

	# Do nothing without a cable and link partner.
	carrier="$(cat "/sys/class/net/${dev}/carrier" 2>/dev/null)" || return 0
	[ "${carrier}" = "1" ] || return 0
	is_disconnected "${dev}" || return 0

	log "${dev} has carrier but is disconnected; activating"
	nmcli --wait 30 device connect "${dev}" >/dev/null 2>&1 \
		|| log "activation failed on ${dev}"
}

recover_wifi() {
	local dev="$1" conn

	is_disconnected "${dev}" || return 0
	# An existing connection entry means a hotspot or provisioning session is
	# active on this device; leave it alone.
	conn="$(nmcli -g GENERAL.CONNECTION device show "$dev" 2>/dev/null)" || return 0
	[ -n "${conn}" ] && return 0

	log "${dev} is disconnected; attempting rejoin with existing profiles"
	nmcli --wait 30 device connect "${dev}" >/dev/null 2>&1 \
		|| log "rejoin failed on ${dev}"
}

main() {
	command -v nmcli >/dev/null 2>&1 || exit 0

	local dev type
	while IFS=: read -r dev type _; do
		[ -n "${dev}" ] || continue
		case "${type}" in
			ethernet) recover_ethernet "${dev}" ;;
			wifi) recover_wifi "${dev}" ;;
		esac
	done < <(nmcli -t -f DEVICE,TYPE device status 2>/dev/null)
}

main
EOF
	chmod 0755 "${script_path}"

	cat > "${service_path}" <<'EOF'
[Unit]
Description=Re-activate NetworkManager connections missed at boot
After=NetworkManager.service
ConditionPathExists=/usr/local/sbin/mpwrd-net-recovery

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mpwrd-net-recovery
EOF
	chmod 0644 "${service_path}"

	cat > "${timer_path}" <<'EOF'
[Unit]
Description=Periodic NetworkManager connection recovery

[Timer]
OnBootSec=90s
OnUnitActiveSec=2min
AccuracySec=15s
Persistent=true
Unit=mpwrd-net-recovery.service

[Install]
WantedBy=timers.target
EOF
	chmod 0644 "${timer_path}"

	display_alert "Enabling network recovery timer" "$BOARD" "info"
	chroot_sdcard systemctl enable mpwrd-net-recovery.timer
}
