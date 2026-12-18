#!/usr/bin/env bash
# Deterministic tests for the mpwrd-net-recovery runtime script embedded in
# extensions/quality/network-recovery.sh.
#
# The runtime script is extracted from its heredoc and executed against stub
# nmcli/logger/stat binaries; no NetworkManager daemon, root privileges,
# network or systemd are involved. Every scenario asserts that the run exits
# 0 and that the stub action log records exactly the expected activations
# (an attempted `nmcli device ...` command would also land in that log and
# fail the scenario).
#
# The stub mirrors the real nmcli 1.46+ behavior the script relies on:
# field queries answer from fixtures, an unknown profile yields empty
# stdout with an error on stderr and exit status 10, and terse device
# status lists devices with their short type names.
#
# Run: bash extensions/quality/tests/network-recovery-test.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXTENSION_FILE="${SCRIPT_DIR}/../network-recovery.sh"

P_WIRED="61b6c350-e9aa-4fc5-8f03-75fd27c10bf4"
P_WIFI="9f4c40d6-6d2f-4a75-9e2c-8f5fbc6a1d31"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "${WORK}"' EXIT

BIN_DIR="${WORK}/bin"
NM_DEVICES="${WORK}/devices.txt"
NM_PROFILES="${WORK}/profiles.txt"
NM_ACTIONS="${WORK}/actions.log"
NM_MESSAGES="${WORK}/messages.log"
CONFIG_FILE="${WORK}/net-recovery.conf"
RUNTIME="${WORK}/mpwrd-net-recovery"
mkdir -p "${BIN_DIR}"

# --- extract the runtime script from the extension heredoc -------------------

awk '
	/^[[:space:]]*cat > .*<<.MPWRD_NET_RECOVERY_SCRIPT.$/ { inside=1; next }
	/^MPWRD_NET_RECOVERY_SCRIPT$/ { if (inside) { exit } }
	inside { print }
' "${EXTENSION_FILE}" > "${RUNTIME}"
[[ -s "${RUNTIME}" ]] || fail "could not extract runtime script from ${EXTENSION_FILE}"
[[ "$(head -1 "${RUNTIME}")" == "#!/usr/bin/env bash" ]] || fail "extracted runtime script lacks its shebang"
bash -n "${RUNTIME}" || fail "extracted runtime script fails bash -n"
chmod 0755 "${RUNTIME}"

# --- stub binaries -----------------------------------------------------------

cat > "${BIN_DIR}/logger" <<'STUB'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${MPWRD_TEST_MESSAGES:?}"
STUB

# Test double for stat: when MPWRD_TEST_STAT_UID is set it pins the ownership
# answer, keeping every scenario deterministic regardless of the invoking
# user; mode bits and everything else come from the real /usr/bin/stat.
cat > "${BIN_DIR}/stat" <<'STUB'
#!/usr/bin/env bash
set -u
if [[ -n "${MPWRD_TEST_STAT_UID:-}" && "${2:-}" == "%u" ]]; then
	printf '%s\n' "${MPWRD_TEST_STAT_UID}"
	exit 0
fi
exec /usr/bin/stat "$@"
STUB

cat > "${BIN_DIR}/nmcli" <<'STUB'
#!/usr/bin/env bash
# Deterministic nmcli double backed by text fixtures:
#   NM_DEVICES   device:type:GENERAL.STATE:GENERAL.AUTOCONNECT
#   NM_PROFILES  id <TAB> connection.type <TAB> connection.interface-name <TAB> connection.autoconnect
#   NM_ACTIONS   appended with every activation and any device-level command
# Missing profiles answer like real nmcli: error on stderr, exit status 10,
# empty stdout.
set -u
: "${NM_DEVICES:?}" "${NM_PROFILES:?}" "${NM_ACTIONS:?}"

device_field() {
	awk -F: -v dev="$1" -v col="$2" \
		'$1 == dev { print $col; found=1; exit } END { exit found ? 0 : 1 }' \
		"${NM_DEVICES}"
}

profile_field() {
	awk -F'\t' -v id="$1" -v col="$2" \
		'$1 == id { print $col; found=1; exit } END { exit found ? 0 : 1 }' \
		"${NM_PROFILES}"
}

# Wrapper mirroring real nmcli for profile queries: a missing profile gets
# the error on stderr and exit status 10. A selected field may also fail.
profile_query() {
	local out
	out="$(profile_field "${2}" "$1")" \
		|| { printf 'Error: %s - no such connection profile.\n' "${2}" >&2; exit 10; }
	printf '%s\n' "${out}"
}

unsupported() {
	printf 'nmcli stub: unsupported command: %s\n' "$*" >&2
	exit 1
}

cmd="$1"; shift
case "${cmd}" in
	-g)
		field="$1"; object="$2"; sub="$3"; name="$4"
		[[ "${sub}" == "show" ]] || unsupported "$@"
		if [[ "${object}" == connection && "${field}" != connection.uuid ]]; then
			[[ "${name}" == uuid ]] || unsupported "$@"
			name="$5"
		fi
		[[ "${MPWRD_TEST_FAIL_FIELD:-}" != "${field}" ]] || exit 10
		case "${object}.${field}" in
			device.GENERAL.STATE) device_field "${name}" 3 ;;
			device.GENERAL.AUTOCONNECT) device_field "${name}" 4 ;;
			connection.connection.uuid)
				if [[ -n "${MPWRD_TEST_AMBIGUOUS_UUID:-}" ]]; then
					printf '%s\n%s\n' "${name}" "9f4c40d6-6d2f-4a75-9e2c-8f5fbc6a1d31"
				else
					profile_query 5 "${name}"
				fi
				;;
			connection.connection.autoconnect) profile_query 4 "${name}" ;;
			connection.connection.type) profile_query 2 "${name}" ;;
			connection.connection.interface-name) profile_query 3 "${name}" ;;
			# GENERAL.STATE of the profile itself: activated/activating/
			# deactivating only while an instance exists somewhere, empty
			# when the profile is inactive everywhere.
			connection.GENERAL.STATE) profile_query 6 "${name}" ;;
			*) unsupported "$@" ;;
		esac
		;;
	-t)
		[[ "${1:-}" == "-f" && "${2:-}" == "DEVICE,TYPE" && "${3:-}" == "device" && "${4:-}" == "status" ]] \
			|| unsupported "$@"
		awk -F: '{ print $1 ":" $2 }' "${NM_DEVICES}"
		;;
	connection)
		[[ "${1:-}" == "up" && "${2:-}" == "uuid" ]] || unsupported "$@"
		printf 'connection %s\n' "$*" >> "${NM_ACTIONS}"
		[[ -n "${MPWRD_TEST_FAIL_UP:-}" ]] && exit 1
		# Fail the activation for one device only: recovery must try the
		# next eligible device instead of giving up for the tick.
		[[ "${MPWRD_TEST_FAIL_UP_IFNAME:-}" == "${5:-}" ]] && exit 1
		;;
	device)
		printf 'device %s\n' "$*" >> "${NM_ACTIONS}"
		unsupported "$@"
		;;
	*)
		unsupported "${cmd} $*"
		;;
esac
STUB
chmod 0755 "${BIN_DIR}/logger" "${BIN_DIR}/stat" "${BIN_DIR}/nmcli"

# --- fixtures and assertions ---------------------------------------------------

reset_fixtures() {
	: > "${NM_DEVICES}"
	: > "${NM_PROFILES}"
	: > "${NM_ACTIONS}"
	: > "${NM_MESSAGES}"
}

add_device() { # dev type state devauto
	printf '%s:%s:%s:%s\n' "$1" "$2" "$3" "$4" >> "${NM_DEVICES}"
}

add_profile() { # id type ifname autoconnect [general-state]
	# Column 5 mirrors connection.uuid; column 6 is the profile's
	# GENERAL.STATE (empty for an inactive profile).
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$1" "${5:-}" >> "${NM_PROFILES}"
}

write_config() { # config lines as arguments
	: > "${CONFIG_FILE}"
	local line
	for line in "$@"; do
		printf '%s\n' "${line}" >> "${CONFIG_FILE}"
	done
}

run_recovery() { # $1: stat uid the stub should report ("" keeps the real uid)
	local rc
	MPWRD_NET_RECOVERY_CONFIG="${CONFIG_FILE}" \
		MPWRD_TEST_STAT_UID="${1:-}" \
		MPWRD_TEST_FAIL_UP="${MPWRD_TEST_FAIL_UP:-}" \
		MPWRD_TEST_FAIL_UP_IFNAME="${MPWRD_TEST_FAIL_UP_IFNAME:-}" \
		MPWRD_TEST_MESSAGES="${NM_MESSAGES}" \
		NM_DEVICES="${NM_DEVICES}" \
		NM_PROFILES="${NM_PROFILES}" \
		NM_ACTIONS="${NM_ACTIONS}" \
		PATH="${BIN_DIR}:${PATH}" \
		"${RUNTIME}"
	rc=$?
	[[ "${rc}" -eq 0 ]] || fail "runtime script exited ${rc}"
	return 0
}

expect_no_actions() {
	[[ -s "${NM_ACTIONS}" ]] || return 0
	fail "$1: expected no recorded actions, got: $(tr '\n' ';' < "${NM_ACTIONS}")"
}

expect_action() { # needle, scenario
	grep -Fq -- "$1" "${NM_ACTIONS}" || fail "$2: expected action '$1' recorded"
}

expect_action_count() { # count, scenario
	local got
	got="$(grep -c . "${NM_ACTIONS}")"
	[[ "${got}" -eq "$1" ]] || fail "$2: expected $1 action(s), got ${got}"
}

expect_message() { # needle, scenario
	grep -Fq -- "$1" "${NM_MESSAGES}" || fail "$2: expected log message containing '$1'"
}

expect_no_device_commands() {
	grep -q '^device ' "${NM_ACTIONS}" \
		&& fail "$1: recovery must never issue device-level nmcli commands"
	return 0
}

tests_run=0
pass() {
	tests_run=$(( tests_run + 1 ))
	printf 'PASS: %s\n' "$1"
}

# --- scenarios ------------------------------------------------------------------

# No config file (and an empty one): the service is a safe no-op even though
# an eligible device and profile are available.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
rm -f "${CONFIG_FILE}"
run_recovery "0"
expect_no_actions "missing config file"
: > "${CONFIG_FILE}"
run_recovery "0"
expect_no_actions "empty config file"
pass "no-config no-op"

# An existing but untrusted config (group-writable, or not root-owned) is
# refused instead of trusted.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "${P_WIRED}"
chmod 0664 "${CONFIG_FILE}"
run_recovery "0"
expect_no_actions "group-writable config"
expect_message "refusing config" "group-writable config"
chmod 0600 "${CONFIG_FILE}"
# The stub pins the reported owner to a non-root uid, so this sub-scenario
# also holds when the suite is invoked as root, where the file would
# genuinely be root-owned and pass the trust check.
run_recovery "1000"
expect_no_actions "non-root-owned config"
expect_message "refusing config" "non-root-owned config"
pass "untrusted config refused"

# Localized nmcli state words do not block recovery: only the numeric state
# prefix is compared.
reset_fixtures
add_device "eth0" "ethernet" "30 (déconnecté)" "yes"
add_device "wlan0" "wifi" "30 (déconnecté)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
add_profile "${P_WIFI}" "802-11-wireless" "" "yes"
write_config "${P_WIRED}" "${P_WIFI}"
run_recovery "0"
expect_action "connection up uuid ${P_WIRED} ifname eth0" "localized state strings"
expect_action "connection up uuid ${P_WIFI} ifname wlan0" "localized state strings"
expect_action_count 2 "localized state strings"
pass "localized output independence"

# Intentional disconnection survives: a device whose NetworkManager
# autoconnect flag is off (what `nmcli device disconnect` clears) and a
# profile with connection.autoconnect=no are never re-activated.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "no"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "${P_WIRED}"
run_recovery "0"
expect_no_actions "device autoconnect=no"
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "no"
write_config "${P_WIRED}"
run_recovery "0"
expect_no_actions "profile autoconnect=no"
pass "autoconnect-off skips"

# A config entry that no longer matches any NetworkManager profile is
# reported and ignored, while the remaining entries still recover.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "deleted-profile" "${P_WIRED}"
run_recovery "0"
expect_action "connection up uuid ${P_WIRED} ifname eth0" "unknown config entry"
expect_action_count 1 "unknown config entry"
expect_message "no such NetworkManager profile" "unknown config entry"
pass "unknown profile ignored"

# Eligible recovery: exactly one activation of the listed profile on the
# matching device, comments and blank config lines ignored, whitespace
# trimmed, and never a device-level nmcli command.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "# wired profile" "" "  ${P_WIRED}  "
run_recovery "0"
expect_action "connection up uuid ${P_WIRED} ifname eth0" "eligible recovery"
expect_action_count 1 "eligible recovery"
expect_message "activating eligible profile ${P_WIRED}" "eligible recovery"
expect_no_device_commands "eligible recovery"
pass "eligible recovery"

# Anything that is not plain disconnected is left alone: ethernet without a
# link (NetworkManager reports it unavailable), an active hotspot or
# provisioning session, connecting, and unmanaged devices.
reset_fixtures
add_device "eth0" "ethernet" "20 (unavailable)" "yes"
add_device "wlan0" "wifi" "100 (activated)" "yes"
add_device "wlan1" "wifi" "70 (connecting)" "yes"
add_device "wlan2" "wifi" "10 (unmanaged)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
add_profile "${P_WIFI}" "802-11-wireless" "" "yes"
write_config "${P_WIRED}" "${P_WIFI}"
run_recovery "0"
expect_no_actions "active, connecting, unmanaged or link-less devices"
pass "active device skips"

# Interface binding is respected: a profile bound to another device is not
# forced onto a disconnected one, and a matching binding activates only that
# device even when a second one is also disconnected.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "eth9" "yes"
write_config "${P_WIRED}"
run_recovery "0"
expect_no_actions "profile bound to a missing device"
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_device "eth1" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "eth1" "yes"
write_config "${P_WIRED}"
run_recovery "0"
expect_action "connection up uuid ${P_WIRED} ifname eth1" "bound interface recovery"
expect_action_count 1 "bound interface recovery"
pass "interface binding respected"

# A failed activation is reported and tolerated: the timer keeps running and
# the run still exits zero.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "${P_WIRED}"
MPWRD_TEST_FAIL_UP=1
run_recovery "0"
unset MPWRD_TEST_FAIL_UP
expect_action_count 1 "activation failure tolerated"
expect_message "activation failed" "activation failure tolerated"
pass "activation failure tolerated"

# A profile with an active instance elsewhere is left alone: re-activating
# a single-connect profile would disconnect the working instance (Network-
# Manager takes the profile over on the new device).
reset_fixtures
add_device "wlan0" "wifi" "100 (connected)" "yes"
add_device "wlan1" "wifi" "30 (disconnected)" "yes"
add_profile "${P_WIFI}" "802-11-wireless" "" "yes" "activated"
write_config "${P_WIFI}"
run_recovery "0"
expect_no_actions "active profile elsewhere is never re-activated"
expect_message "activated elsewhere" "active profile is reported"
expect_no_device_commands "active profile elsewhere"
pass "profile active elsewhere left alone"

# The same guard covers an activation that is still starting elsewhere.
reset_fixtures
add_device "wlan0" "wifi" "100 (connecting)" "yes"
add_device "wlan1" "wifi" "30 (disconnected)" "yes"
add_profile "${P_WIFI}" "802-11-wireless" "" "yes" "activating"
write_config "${P_WIFI}"
run_recovery "0"
expect_no_actions "activating profile elsewhere is never re-activated"
expect_message "activating elsewhere" "activating profile is reported"
pass "profile activating elsewhere left alone"

# A profile with no instance anywhere stays eligible (empty GENERAL.STATE).
reset_fixtures
add_device "wlan0" "wifi" "100 (connected)" "yes"
add_device "wlan1" "wifi" "30 (disconnected)" "yes"
add_profile "${P_WIFI}" "802-11-wireless" "" "yes" ""
write_config "${P_WIFI}"
run_recovery "0"
expect_action "connection up uuid ${P_WIFI} ifname wlan1" "inactive profile recovered"
pass "inactive profile stays eligible"

# One device rejecting the profile must not stop the search: a MAC-bound
# profile without connection.interface-name is offered every eligible
# device, and NetworkManager rejects the ones it does not match.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_device "eth1" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "${P_WIRED}"
MPWRD_TEST_FAIL_UP_IFNAME=eth0 run_recovery "0"
expect_action "connection up uuid ${P_WIRED} ifname eth0" "rejected device attempted"
expect_action "connection up uuid ${P_WIRED} ifname eth1" "next eligible device tried"
expect_action_count 2 "both eligible devices attempted"
pass "rejected activation does not stop the search"

# A symlinked config is refused even when its target is a plain root-owned
# file: the opt-in must be the file itself, not a path to it.
reset_fixtures
add_device "eth0" "ethernet" "30 (disconnected)" "yes"
add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
write_config "${P_WIRED}"
mv "${CONFIG_FILE}" "${CONFIG_FILE}.target"
ln -s "${CONFIG_FILE}.target" "${CONFIG_FILE}"
run_recovery "0"
expect_no_actions "symlinked config"
expect_message "refusing config" "symlinked config"
pass "symlinked config refused"

# Missing authorization or binding facts must not permit activation.
rm -f "${CONFIG_FILE}"
for field in connection.autoconnect connection.interface-name GENERAL.AUTOCONNECT; do
	reset_fixtures
	add_device "eth0" "ethernet" "30 (disconnected)" "yes"
	add_profile "${P_WIRED}" "802-3-ethernet" "" "yes"
	write_config "${P_WIRED}"
	export MPWRD_TEST_FAIL_FIELD="${field}"
	run_recovery "0"
	unset MPWRD_TEST_FAIL_FIELD
	expect_no_actions "failed ${field} query"
done
pass "failed authorization queries refuse recovery"

export MPWRD_TEST_AMBIGUOUS_UUID=1
run_recovery "0"
unset MPWRD_TEST_AMBIGUOUS_UUID
expect_no_actions "ambiguous profile UUID"
pass "ambiguous profile UUID refused"

printf '%s test scenarios passed\n' "${tests_run}"
