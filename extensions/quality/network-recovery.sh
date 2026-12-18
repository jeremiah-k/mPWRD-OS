#
# Opt-in recovery for NetworkManager connections that failed to come up at
# boot or after a link drop. Installs a periodic timer whose oneshot service
# stays inert until the running device opts in through a root-owned config
# file (/etc/mpwrd-net-recovery.conf) listing the NetworkManager profiles
# that may be re-activated. Only those profiles are activated, and only on
# devices NetworkManager reports as disconnected with autoconnect enabled:
# intentional disconnection (nmcli device disconnect), autoconnect-disabled
# profiles and active, connecting or provisioning devices are left alone.
# Focused tests: extensions/quality/tests/network-recovery-test.sh
#
function pre_install_distribution_specific__network_recovery() {
	display_alert "Extension: ${EXTENSION}" "Install opt-in network recovery service and timer" "info"

	local script_path="${SDCARD}/usr/local/sbin/mpwrd-net-recovery"
	local service_path="${SDCARD}/etc/systemd/system/mpwrd-net-recovery.service"
	local timer_path="${SDCARD}/etc/systemd/system/mpwrd-net-recovery.timer"

	cat > "${script_path}" <<'MPWRD_NET_RECOVERY_SCRIPT'
#!/usr/bin/env bash
# mpwrd-net-recovery: opt-in re-activation of NetworkManager profiles.
#
# This service is inert until the device opts in. Create a root-owned config
# file listing the NetworkManager profiles that may be re-activated, one
# connection UUID (preferred) or profile name per line; blank lines and
# lines starting with '#' are ignored:
#
#   # /etc/mpwrd-net-recovery.conf
#   61b6c350-e9aa-4fc5-8f03-75fd27c10bf4
#   home-wifi
#
# The config must be owned by root and must not be group- or world-writable,
# or it is refused. The periodic timer ships enabled, so creating the file
# is the whole opt-in; removing the file (or disabling
# mpwrd-net-recovery.timer) opts out again.
#
# Recovery rules:
# - Only the listed profiles are activated, always with `nmcli connection
#   up`, never `nmcli device connect`, so unlisted profiles such as
#   provisioning hotspots cannot be picked implicitly.
# - Profiles with connection.autoconnect=no are skipped.
# - Devices whose NetworkManager autoconnect flag is off are skipped;
#   `nmcli device disconnect` clears that flag, so an intentional
#   disconnection survives every timer tick.
# - A profile that already holds an active or activating instance anywhere
#   is left alone: NetworkManager takes a single-connect profile over when
#   it is activated again, which would disconnect the working instance.
# - One device rejecting a profile does not stop the search; the next
#   eligible device is tried.
# - Only devices in NetworkManager's disconnected state (30) are touched;
#   anything active, connecting, provisioning, failed or unmanaged is left
#   alone, and NetworkManager itself reports wired devices without a link
#   as unavailable (20), so a carrier check is not needed.
# - Parsing is locale-independent: LC_ALL=C is forced and the device state
#   is compared by its numeric prefix only.
#
# MPWRD_NET_RECOVERY_CONFIG overrides the config path (used by the focused
# tests in extensions/quality/tests/).
set -u
export LC_ALL=C

CONFIG_FILE="${MPWRD_NET_RECOVERY_CONFIG:-/etc/mpwrd-net-recovery.conf}"
DEVICE_STATE_DISCONNECTED=30

log() {
	if command -v logger >/dev/null 2>&1; then
		logger -t mpwrd-net-recovery "$*"
	fi
}

# General.<field> of a device; empty when the query fails.
device_field() {
	nmcli -g "$2" device show "$1" 2>/dev/null
}

# Numeric prefix of a device's GENERAL.STATE ("30 (disconnected)" -> 30);
# 0 on query failure or a non-numeric answer, which never matches the one
# state recovery is allowed to act on.
device_state_num() {
	local raw num
	raw="$(device_field "$1" GENERAL.STATE)" || { printf '0\n'; return 0; }
	num="${raw%%[ (]*}"
	case "${num}" in
		'' | *[!0-9]*) printf '0\n' ;;
		*) printf '%s\n' "${num}" ;;
	esac
}

# Query an already resolved profile by UUID. A failed query is distinct
# from an affirmative empty interface binding.
profile_field() {
	nmcli -g "$2" connection show uuid "$1" 2>/dev/null
}

# One eligible profile id per line. A missing config opts the device out
# silently; an untrusted one is reported and ignored.
eligible_profiles() {
	local f="${CONFIG_FILE}" line owner perms
	[[ -f "${f}" ]] || return 0
	owner="$(stat -c '%u' "${f}" 2>/dev/null)" || owner=""
	perms="$(stat -c '%a' "${f}" 2>/dev/null)" || perms=""
	if [[ -L "${f}" || ! -r "${f}" || "${owner}" != "0" || -z "${perms}" ]] \
		|| (( (8#${perms} & 8#022) != 0 )); then
		log "refusing config ${f}: must be a plain, readable, root-owned file that is not group- or world-writable"
		return 0
	fi
	while IFS= read -r line || [[ -n "${line}" ]]; do
		line="${line%$'\r'}"
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		[[ -z "${line}" || "${line}" == "#"* ]] && continue
		printf '%s\n' "${line}"
	done < "${f}"
}

# Activate one eligible profile on the first matching disconnected device.
recover_profile() {
	local entry="$1" profile_uuid auto ptype pstate dtype bound dev type state devauto

	if ! profile_uuid="$(nmcli -g connection.uuid connection show "${entry}" 2>/dev/null)"; then
		log "${entry}: no such NetworkManager profile; check ${CONFIG_FILE}"
		return 0
	fi
	# A name may resolve ambiguously. Once resolved, all reads and the
	# activation must refer to the same UUID, not the mutable profile name.
	if [[ ! "${profile_uuid}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
		log "${entry}: missing or ambiguous profile UUID; skipping recovery"
		return 0
	fi

	auto="$(profile_field "${profile_uuid}" connection.autoconnect)" || return 0
	[[ "${auto}" == "yes" ]] || return 0

	# A working activation already holds this profile somewhere, or one is
	# being set up right now: NetworkManager takes a single-connect profile
	# over when it is activated again, disconnecting the working instance.
	# An answer without such a state (typically empty: no instance at all)
	# leaves the profile eligible.
	pstate="$(profile_field "${profile_uuid}" GENERAL.STATE)" || return 0
	case "${pstate}" in
		activated* | activating* | deactivating*)
			log "${entry}: profile is ${pstate} elsewhere; leaving it alone"
			return 0
			;;
	esac

	ptype="$(profile_field "${profile_uuid}" connection.type)" || return 0
	case "${ptype}" in
		802-3-ethernet) dtype="ethernet" ;;
		802-11-wireless) dtype="wifi" ;;
		*)
			log "${entry}: profile type '${ptype}' is not eligible for recovery"
			return 0
			;;
	esac

	bound="$(profile_field "${profile_uuid}" connection.interface-name)" || return 0

	while IFS=: read -r dev type; do
		[[ -n "${dev}" && "${type}" == "${dtype}" ]] || continue
		[[ -z "${bound}" || "${dev}" == "${bound}" ]] || continue
		state="$(device_state_num "${dev}")"
		[[ "${state}" == "${DEVICE_STATE_DISCONNECTED}" ]] || continue
		devauto="$(device_field "${dev}" GENERAL.AUTOCONNECT)" || continue
		[[ "${devauto}" == "yes" ]] || continue
		log "${dev}: disconnected; activating eligible profile ${entry}"
		if nmcli connection up uuid "${profile_uuid}" ifname "${dev}" >/dev/null 2>&1; then
			return 0
		fi
		# One device rejecting the profile -- a MAC-bound profile offered a
		# foreign interface, a missing carrier -- must not stop the search:
		# another eligible device may accept it.
		log "activation failed for ${entry} on ${dev}; trying the next eligible device"
		continue
	done < <(nmcli -t -f DEVICE,TYPE device status 2>/dev/null)
}

main() {
	command -v nmcli >/dev/null 2>&1 || exit 0

	local entry
	local -a entries=()
	while IFS= read -r entry; do
		[[ -n "${entry}" ]] && entries+=("${entry}")
	done < <(eligible_profiles)
	[[ "${#entries[@]}" -eq 0 ]] && exit 0

	for entry in "${entries[@]}"; do
		recover_profile "${entry}"
	done
}

main
MPWRD_NET_RECOVERY_SCRIPT
	chmod 0755 "${script_path}"

	cat > "${service_path}" <<'MPWRD_NET_RECOVERY_SERVICE'
[Unit]
Description=Activate eligible NetworkManager profiles left disconnected
After=NetworkManager.service
ConditionPathExists=/usr/local/sbin/mpwrd-net-recovery

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mpwrd-net-recovery
MPWRD_NET_RECOVERY_SERVICE
	chmod 0644 "${service_path}"

	cat > "${timer_path}" <<'MPWRD_NET_RECOVERY_TIMER'
[Unit]
Description=Periodic opt-in NetworkManager connection recovery

[Timer]
OnBootSec=90s
OnUnitActiveSec=2min
AccuracySec=15s
Unit=mpwrd-net-recovery.service

[Install]
WantedBy=timers.target
MPWRD_NET_RECOVERY_TIMER
	chmod 0644 "${timer_path}"

	display_alert "Enabling network recovery timer" "$BOARD" "info"
	chroot_sdcard systemctl enable mpwrd-net-recovery.timer
}
