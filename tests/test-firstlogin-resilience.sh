#!/bin/bash

# Deterministic checks for the resilience behavior of
# overlay/fs/usr/lib/armbian/armbian-firstlogin: interrupt handling,
# pending-marker lifecycle, account recovery records, and argument/preset
# guards. Each case runs inside a private mount namespace (unshare -rm)
# with throwaway /etc, /root, /home and /var/lib and command shims on
# PATH, so no host state is read as a fixture or modified.

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/overlay/fs/usr/lib/armbian/armbian-firstlogin"
failures=0

bash -n "$SCRIPT" || exit 1

if ! unshare -rm true 2> /dev/null; then
	echo "SKIP: unprivileged mount namespaces (unshare -rm) are unavailable; NO tests ran." >&2
	exit 77
fi

# Throwaway sandbox support
SANDBOX="$(mktemp -d)"
SHIM="${SANDBOX}/shims"
LOG="${SANDBOX}/shims.log"
PRELUDE="${SANDBOX}/prelude.sh"
LIB="${SANDBOX}/lib.sh"
: > "$LOG"
# awk is usually an /etc/alternatives symlink; the sandbox replaces /etc,
# so resolve the real binary from the filesystem (not command -v, which
# may report a shell builtin) and relink it inside the namespace.
AWK_BIN=$(readlink -f /etc/alternatives/awk 2> /dev/null || readlink -f /usr/bin/awk 2> /dev/null || true)
case "${AWK_BIN}" in
	/*) ;;
	*) AWK_BIN=/usr/bin/mawk ;;
esac
export AWK_BIN


# Command shims. They log their invocation and fail or produce output only
# as directed by the per-case environment.
shim() {
	local name=$1 body=$2
	printf '%s\n' "$body" > "${SHIM}/${name}"
	chmod +x "${SHIM}/${name}"
}

mkdir -p "$SHIM"
# The helpers stage downloads with curl -o, so the shim redirects the
# config's output into the -o target the way a real curl would on retry.
shim curl '#!/bin/sh
printf "curl %s\n" "$*" >> "$SHIMLOG"
out=""
prev=""
for a in "$@"; do
	[ "$prev" = "-o" ] && out="$a"
	prev="$a"
done
[ -n "${CURL_CONFIG:-}" ] && [ -f "$CURL_CONFIG" ] || exit 1
if [ -n "$out" ]; then
	. "$CURL_CONFIG" > "$out"
else
	. "$CURL_CONFIG"
fi
exit 1'
shim timedatectl '#!/bin/sh
printf "timedatectl %s\n" "$*" >> "$SHIMLOG"
exit "${TIMEDATECTL_STATUS:-0}"'
shim dpkg-reconfigure '#!/bin/sh
exit 0'
shim tzselect '#!/bin/sh
printf "Etc/UTC\n"'
shim locale-gen '#!/bin/sh
printf "locale-gen %s\n" "$*" >> "$SHIMLOG"
exit "${LOCALEGEN_STATUS:-0}"'
shim netplan '#!/bin/sh
printf "netplan %s\n" "$*" >> "$SHIMLOG"
exit "${NETPLAN_STATUS:-0}"'
# mktemp passthrough with a failure trigger for Wi-Fi wizard staging: the
# Nth staging call for the wizard's candidate file fails, simulating an
# unwritable staging directory on a later attempt. WIFI_MKTEMP_FAIL_AT=0
# (the default) never triggers.
shim mktemp '#!/bin/sh
case "${1:-}" in
	/etc/netplan/30-wifis-dhcp.yaml.tmp.*)
		mkdir -p /var/lib/mpwrd 2>/dev/null
		n=$(cat /var/lib/mpwrd/.wifi-mktemp-count 2>/dev/null || echo 0)
		n=$((n + 1))
		printf "%s" "$n" > /var/lib/mpwrd/.wifi-mktemp-count
		[ "${WIFI_MKTEMP_FAIL_AT:-0}" -gt 0 ] && [ "$n" -ge "$WIFI_MKTEMP_FAIL_AT" ] && exit 1
		;;
esac
exec /usr/bin/mktemp "$@"'
shim ip '#!/bin/sh
case "$*" in
	link\ set*) exit 0 ;;
	"link") [ -n "${IP_LINK_OUTPUT:-}" ] && printf "%b\n" "$IP_LINK_OUTPUT" ;;
esac
exit 0'
shim iw '#!/bin/sh
case "$*" in
	"dev") [ -n "${IW_DEV_OUTPUT:-}" ] && printf "%b\n" "$IW_DEV_OUTPUT" ;;
	dev\ *scan*) [ -n "${IW_SCAN_OUTPUT:-}" ] && printf "%b\n" "$IW_SCAN_OUTPUT" ;;
	*\ link) [ -n "${IW_LINK_OUTPUT:-}" ] && printf "%b\n" "$IW_LINK_OUTPUT" ;;
esac
exit 0'
shim systemctl '#!/bin/sh
printf "systemctl %s\n" "$*" >> "$SHIMLOG"
case "$*" in
	list-unit-files\ ssh.service)
		[ -n "${SSH_UNIT_ABSENT:-}" ] || printf "ssh.service enabled\n"
		;;
esac
exit 0'
shim useradd '#!/bin/sh
home=""
comment=""
user=""
prev=""
for a in "$@"; do
	case "$prev" in
		--home-dir) home=$a ;;
		--comment) comment=$a ;;
	esac
	case "$a" in
		--*) prev=$a ;;
		*) prev=""; user=$a ;;
	esac
done
[ -n "$home" ] || home="/home/$user"
mkdir -p "$home"
cp -r /etc/skel/. "$home"/
printf "%s:x:1001:1001:%s,,,:%s:/bin/bash\n" "$user" "${comment:-$user}" "$home" >> /etc/passwd
printf "%s:x:1001:\n" "$user" >> /etc/group
printf "useradd %s\n" "$user" >> "$SHIMLOG"
exit "${USERADD_STATUS:-0}"'
shim usermod '#!/bin/sh
exit 0'
shim groupadd '#!/bin/sh
printf "%s:x:102:\n" "$*" >> /etc/group
exit 0'
shim chsh '#!/bin/sh
printf "chsh %s\n" "$*" >> "$SHIMLOG"
exit 0'
# Optional commands must resolve inside the sandbox on every host: with a
# host psd or cracklib-check visible, add_user takes branches that depend
# on files the sandbox does not provide, and the account cases pass on
# some machines and fail on others.
shim psd '#!/bin/sh
exit 0'
shim cracklib-check '#!/bin/sh
cat > /dev/null
printf "x: OK\n"'
shim passwd '#!/bin/sh
cat > /dev/null
printf "passwd %s\n" "$*" >> "$SHIMLOG"
exit "${PASSWD_STATUS:-0}"'
# Ownership changes cannot really happen inside a single-map user
# namespace (chown to an unmapped uid fails with EINVAL), so chown is
# shimmed and cases assert the ownership calls instead of file owners.
shim chown '#!/bin/sh
printf "chown %s\n" "$*" >> "$SHIMLOG"
exit 0'


# atomic_write: verbatim copy of the bsp implementation in
# armbian-build packages/bsp/common/usr/lib/armbian/armbian-common,
# which is not present on the machines these tests run on.
cat > "${SANDBOX}/atomic-write.sh" <<'EOF'
atomic_write() {
	local src="$1" dest="$2" mode="${3:-}" owner="${4:-}"
	if [[ -n "${mode}" ]]; then
		chmod "${mode}" "${src}" || return
	elif [[ -e "${dest}" ]]; then
		chmod --reference="${dest}" "${src}" || return
	fi
	[[ -z "${owner}" ]] || chown "${owner}" "${src}" || return
	mv -f "${src}" "${dest}" || return
	sync -f "${dest}" 2>/dev/null || sync || return
	sync -f "$(dirname "${dest}")" 2>/dev/null || sync
}
EOF

# Prelude executed inside the namespace: isolated filesystems, minimal
# system files, shims first on PATH, assertion helpers.
cat > "$PRELUDE" <<'EOF'
for m in /etc /root /home /var/lib; do
	mount -t tmpfs tmpfs "$m" || exit 97
done
mkdir -p /etc/alternatives
ln -s "${AWK_BIN}" /etc/alternatives/awk
printf 'root:x:0:0:root:/root:/bin/bash\n' > /etc/passwd
printf 'root:x:0:\n' > /etc/group
printf '/bin/sh\n/bin/bash\n/bin/zsh\n/bin/bash-static\n/bin/dash\n' > /etc/shells
printf 'BOARD_NAME=testboard\nVENDOR=mPWRD\nVERSION=1.0\n' > /etc/armbian-release
mkdir -p /etc/skel /etc/default /etc/netplan /etc/ssh /etc/lightdm/lightdm.conf.d /etc/sudoers.d
printf 'SHELL=/bin/sh\n' > /etc/default/useradd
printf '# en_US.UTF-8 UTF-8\n# de_DE.UTF-8 UTF-8\n' > /etc/locale.gen
printf 'LANG=C.UTF-8\n' > /etc/default/locale
printf '# /etc/skel stub\n' > /etc/skel/.profile
PATH="${SHIMDIR}:$PATH"
export SHIMLOG
# Each case starts with an empty shim log.
: > "$SHIMLOG"
SANDBOX_FAILS=0

assert_eq() {
	if [[ "$1" == "$2" ]]; then
		echo "  inner-ok: $3"
	else
		echo "  inner-FAIL: $3 (got '$1' want '$2')"
		SANDBOX_FAILS=$((SANDBOX_FAILS + 1))
	fi
}
assert_file() {
	if [[ -e "$1" ]]; then
		echo "  inner-ok: file exists: $1"
	else
		echo "  inner-FAIL: file missing: $1"
		SANDBOX_FAILS=$((SANDBOX_FAILS + 1))
	fi
}
assert_no_file() {
	if [[ ! -e "$1" ]]; then
		echo "  inner-ok: file absent: $1"
	else
		echo "  inner-FAIL: file present: $1"
		SANDBOX_FAILS=$((SANDBOX_FAILS + 1))
	fi
}
preset_net_setup() { # $1 = preset body
	printf '%b\n' "$1" > /root/.not_logged_in_yet
	printf 'network:\n  version: 2\n  ethernets:\n    all:\n      match:\n        name: "!*lo"\n      dhcp4: true\n' \
		> /etc/netplan/10-dhcp-all-interfaces.yaml
	: > "$SHIMLOG"
}
sandbox_result() {
	if [[ $SANDBOX_FAILS -eq 0 ]]; then
		exit 0
	fi
	echo "  sandbox had $SANDBOX_FAILS failed assertions"
	exit 1
}
EOF


# Extract the function-definition region of the script: from the state
# variables above check_abort to the start of the main execution block.
awk '/^# Durable, root-owned state/{flag=1} /^firstlogin_active=0$/{flag=0} flag' \
	"$SCRIPT" > "$LIB"
[[ -s "$LIB" ]] || { echo "FAIL - could not extract function region"; exit 1; }

sandbox_run() { # $1 = case snippet
	local out status
	out=$(SHIMDIR="$SHIM" SHIMLOG="$LOG" unshare -rm bash -c '
		. "$1"
		. "$2"
		. "$3"
		eval "$4"
		sandbox_result
	' sandbox "$PRELUDE" "${SANDBOX}/atomic-write.sh" "$LIB" "$1" 2>&1)
	status=$?
	printf '%s\n' "$out"
	return $status
}

report() { # $1 = case name, $2 = status
	if [[ "$2" == "0" ]]; then
		echo "ok   - $1"
	else
		echo "FAIL - $1"
		failures=$((failures + 1))
	fi
}

: > "$LOG"

# --- interrupt handling -----------------------------------------------------
out=$(sandbox_run '
	printf "PRESET_X=1\n" > /root/.not_logged_in_yet
	trap -p INT | grep -q "check_abort"
	assert_eq 0 "$?" "interrupt handler is installed on INT"
	( check_abort ) < /dev/null > /dev/null 2>&1
	st=$?
	assert_eq 130 "$st" "interrupt exits with distinct status"
	assert_file /root/.not_logged_in_yet "pending marker survives interrupt"
	sandbox_result
')
report "interrupt keeps marker and exits 130" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
out=$(sandbox_run '
	printf "PRESET_X=1\n" > /root/.not_logged_in_yet
	# A live candidate change, registered exactly as replace_netplan_file
	# and the Wi-Fi wizard register it while applying or probing.
	printf "candidate\n" > /etc/netplan/30-wifis-dhcp.yaml
	printf "previous\n" > /etc/netplan/30-wifis-dhcp.yaml.firstlogin-backup.42
	register_netplan_rollback "/etc/netplan/30-wifis-dhcp.yaml" "/etc/netplan/30-wifis-dhcp.yaml.firstlogin-backup.42" "" ""
	( check_abort ) < /dev/null > /dev/null 2>&1
	assert_eq 130 "$?" "interrupt exits with distinct status"
	assert_eq "previous" "$(cat /etc/netplan/30-wifis-dhcp.yaml)" "candidate rolled back to the backup"
	assert_no_file "/etc/netplan/30-wifis-dhcp.yaml.firstlogin-backup.42" "backup consumed by the restore"
	grep -q "netplan apply" "$SHIMLOG"
	assert_eq 0 "$?" "restored configuration reapplied"
	assert_file /root/.not_logged_in_yet "pending marker survives interrupt"
	# A candidate with no previous file is removed by the same handler.
	printf "candidate\n" > /etc/netplan/30-wifis-dhcp.yaml
	register_netplan_rollback "/etc/netplan/30-wifis-dhcp.yaml" "" "" ""
	( check_abort ) < /dev/null > /dev/null 2>&1
	assert_no_file "/etc/netplan/30-wifis-dhcp.yaml" "candidate without a previous file is removed"
	# A run that restored its own change (success or failed-attempt path)
	# clears the registration; an interrupt afterwards stays side-effect
	# free.
	clear_netplan_rollback
	: > "$SHIMLOG"
	( check_abort ) < /dev/null > /dev/null 2>&1
	assert_eq 130 "$?" "unregistered interrupt exits the same"
	assert_eq "" "$(cat "$SHIMLOG")" "unregistered interrupt touches nothing"
	sandbox_result
')
report "interrupt rolls back the active network change" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# A restore whose install reports failure must not consume the only copy
# of the working configuration: the restore is staged, so a failed sync
# leaves the backup in place even when the rename already happened.
out=$(sandbox_run '
	printf "candidate\n" > /etc/netplan/30-wifis-dhcp.yaml
	printf "previous\n" > /etc/netplan/30-wifis-dhcp.yaml.firstlogin-backup.42
	register_netplan_rollback "/etc/netplan/30-wifis-dhcp.yaml" "/etc/netplan/30-wifis-dhcp.yaml.firstlogin-backup.42" "" ""
	AW_ORIG=$(declare -f atomic_write | sed "1s/^.*$/aw_real()/")
	eval "$AW_ORIG"
	atomic_write() {
		local rc
		aw_real "$@"
		rc=$?
		# The rename succeeded; the durability step reports failure.
		if [[ "${2:-}" == "/etc/netplan/30-wifis-dhcp.yaml" ]]; then
			return 1
		fi
		return "$rc"
	}
	rollback_netplan_change
	assert_eq "previous" "$(cat /etc/netplan/30-wifis-dhcp.yaml)" "restore renamed the backup into place despite the reported failure"
	assert_file "/etc/netplan/30-wifis-dhcp.yaml.firstlogin-backup.42" "backup survives a restore that reported failure"
	grep -q "netplan apply" "$SHIMLOG"
	assert_eq 0 "$?" "restored configuration reapplied"
	sandbox_result
')
report "failed restore keeps the backup and the restored file" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- netmask conversion -----------------------------------------------------
out=$(sandbox_run '
	assert_eq "24" "$(mask2cidr 255.255.255.0)" "valid mask converts"
	assert_eq "0" "$(mask2cidr 0.0.0.0)" "all-zero mask converts"
	mask2cidr 255.255.253.0 > /dev/null 2>&1
	assert_eq 1 "$?" "non-contiguous mask fails"
	out=$(mask2cidr 255.255.253.0 2> /dev/null)
	assert_eq "" "$out" "no CIDR printed for bad mask"
	err=$(mask2cidr 255.255.253.0 2>&1 > /dev/null)
	assert_eq 1 "$([ -n "$err" ] && echo 1)" "diagnostic goes to stderr"
	mask2cidr "999.2.3.4" > /dev/null 2>&1
	assert_eq 1 "$?" "invalid octet fails"
	mask2cidr "not-a-mask" > /dev/null 2>&1
	assert_eq 1 "$?" "garbage input fails"
	assert_eq "16" "$(mask2cidr 255.255.0.0)" "trailing-zero mask converts"
	assert_eq "8" "$(mask2cidr 255.0.0.0)" "/8 mask converts"
	mask2cidr 255.0.255.0 > /dev/null 2>&1
	assert_eq 1 "$?" "interior-zero mask rejected"
	mask2cidr 0.255.0.0 > /dev/null 2>&1
	assert_eq 1 "$?" "bits after zero octet rejected"
	mask2cidr 255.128.128.0 > /dev/null 2>&1
	assert_eq 1 "$?" "bits set after a partial octet rejected"
	mask2cidr 128.255.0.0 > /dev/null 2>&1
	assert_eq 1 "$?" "full octet after a partial octet rejected"
	assert_eq "9" "$(mask2cidr 255.128.0.0)" "single partial octet converts"
	assert_eq "1" "$(mask2cidr 128.0.0.0)" "leading partial octet converts"
	sandbox_result
')
report "mask2cidr status and output handling" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- pending marker settle ---------------------------------------------------
out=$(sandbox_run '
	mark_timezone_locale_pending
	LOCALES=""
	TZDATA=""
	settle_timezone_locale_pending
	assert_file /var/lib/mpwrd/timezone-locale-pending "nothing configured keeps the marker"
	mark_timezone_locale_pending
	LOCALES=de_DE.UTF-8
	TZDATA=""
	settle_timezone_locale_pending
	assert_no_file /var/lib/mpwrd/timezone-locale-pending "configured locale clears the marker"
	mark_timezone_locale_pending
	LOCALES=""
	TIMEZONE_SET=1
	settle_timezone_locale_pending
	assert_no_file /var/lib/mpwrd/timezone-locale-pending "successful timezone set clears the marker"
	mark_timezone_locale_pending
	LOCALES=de_DE.UTF-8
	TIMEZONE_SET=0
	settle_timezone_locale_pending
	assert_file /var/lib/mpwrd/timezone-locale-pending "failed timezone set keeps the marker"
	LOCALES=""
	TZDATA=""
	TIMEZONE_SET=""
	settle_timezone_locale_pending
	assert_file /var/lib/mpwrd/timezone-locale-pending "defaults re-create the marker"
	sandbox_result
')
report "pending marker settles by what was configured" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	mark_timezone_locale_pending
	PRESET_TIMEZONE=Etc/UTC
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "timezone-only preset succeeds"
	assert_no_file /var/lib/mpwrd/timezone-locale-pending "marker cleared after timezone-only setup"
	grep -q "timedatectl set-timezone Etc/UTC" "$SHIMLOG"
	assert_eq 0 "$?" "timezone applied"
	grep -q "LANG=C.UTF-8" /etc/default/locale
	assert_eq 0 "$?" "default locale untouched"
	assert_eq "0" "$(grep -c "locale-gen" "$SHIMLOG")" "no locale generation requested"
	sandbox_result
')
report "timezone-only preset clears marker without touching locale" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
# Geolocation answers are routed per endpoint by the curl shim config:
# the ipinfo call yields an address, the ipwho.is call the case's JSON.
curlcfg="${SANDBOX}/curl-geo.cfg"
{
	printf 'case "$*" in\n'
	printf '\t*ipinfo.io*) printf "203.0.113.9\\n"; exit 0 ;;\n'
	printf '\t*ipwho.is*) printf "%%s\\n" "${IPWHO_JSON:-}"; exit 0 ;;\n'
	printf 'esac\nexit 1\n'
} > "$curlcfg"
out=$(CURL_CONFIG="$curlcfg" IPWHO_JSON='{"timezone":{"id":"Europe/Vienna"},"country":"Austria","country_code":"AT"}' SET_LANG_BASED_ON_LOCATION=y sandbox_run '
	mark_timezone_locale_pending
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "geolocation answer configures the run"
	grep -q "timedatectl set-timezone Europe/Vienna" "$SHIMLOG"
	assert_eq 0 "$?" "timezone id taken from the JSON object, not its braces"
	grep -q "locale-gen de_AT.UTF-8" "$SHIMLOG"
	assert_eq 0 "$?" "country code resolved to the matching locale"
	assert_no_file /var/lib/mpwrd/timezone-locale-pending "marker cleared after detection"
	sandbox_result
')
report "geolocation json supplies timezone id and country code" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(CURL_CONFIG="$curlcfg" IPWHO_JSON='{"success":false,"message":"Invalid IP"}' SET_LANG_BASED_ON_LOCATION=y sandbox_run '
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "unusable geolocation answer still skips cleanly"
	assert_file /var/lib/mpwrd/timezone-locale-pending "pending marker created on skip"
	assert_eq "0" "$(grep -c "timedatectl set-timezone" "$SHIMLOG")" "unusable answer never reaches timedatectl"
	sandbox_result
')
report "unusable geolocation answer keeps the skip path" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- YAML serialization -----------------------------------------------------
out=$(sandbox_run '
	DEVTYPE=wifis
	DEVICE_NAME=wlan0
	PRESET_NET_USE_STATIC=0
	PRESET_NET_WIFI_ENABLED=1
	PRESET_NET_WIFI_SSID="Lab,East \"q\"\\path"
	PRESET_NET_WIFI_KEY="p@ss\"word\\"
	yaml=$(createYAML)
	assert_eq 0 "$([[ -n "$yaml" ]] && echo 0)" "yaml produced"
	grep -F "\"Lab,East \\\"q\\\"\\\\path\":" > /dev/null <<< "$yaml"
	assert_eq 0 "$?" "ssid serialized with commas, quotes and backslashes intact"
	grep -F "password: \"p@ss\\\"word\\\\\"" > /dev/null <<< "$yaml"
	assert_eq 0 "$?" "passphrase serialized byte-exact"
	grep -q "\\bnetwork\\b" <<< "$yaml" && grep -q "dhcp4: yes" <<< "$yaml"
	assert_eq 0 "$?" "structure intact without escape expansion"
	grep -q "\\\\n" <<< "$yaml"
	assert_eq 1 "$?" "no literal backslash-n escapes left in output"
	sandbox_result
')
report "createYAML preserves preset bytes without echo -e" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- remote preset transport ------------------------------------------------
out=$(sandbox_run '
	fetch_preset_configuration "http://example.com/preset" > /dev/null 2>&1
	assert_eq 1 "$?" "plain http preset rejected"
	assert_no_file "/root/.not_logged_in_yet" "no preset written over http"
	cfg="${SANDBOXCFG:-}"
	fetch_preset_configuration "https://example.com/preset" > /dev/null 2>&1
	assert_eq 1 "$?" "https with failing transport rejected"
	assert_no_file "/root/.not_logged_in_yet" "no preset written on failed download"
	sandbox_result
')
report "preset fetch requires https and bounded transport" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

curlcfg="${SANDBOX}/curl-preset.cfg"
printf 'printf "PRESET_FETCHED=1\\r\\n"\nexit 0\n' > "$curlcfg"
out=$(CURL_CONFIG="$curlcfg" sandbox_run '
	fetch_preset_configuration "https://example.com/preset" > /dev/null 2>&1
	assert_eq 0 "$?" "https preset downloaded and installed"
	assert_file /root/.not_logged_in_yet "preset installed"
	grep -q "PRESET_FETCHED=1" /root/.not_logged_in_yet
	assert_eq 0 "$?" "content installed"
	grep -q $"\r" /root/.not_logged_in_yet
	assert_eq 1 "$?" "carriage returns normalized before install"
	assert_eq "600" "$(stat -c %a /root/.not_logged_in_yet)" "preset installed 0600"
	sandbox_result
')
report "preset fetch normalizes CRLF and installs 0600" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
# The curl shim records every argument, so the transport contract of both
# download helpers is pinned even though no real server is involved.
curlcfg="${SANDBOX}/curl-args.cfg"
printf 'printf "%%s\\n" "$@" >> "$CURL_ARGS_LOG"\nexit 1\n' > "$curlcfg"
argslog="${SANDBOX}/curl-args.log"
: > "$argslog"
out=$(CURL_CONFIG="$curlcfg" CURL_ARGS_LOG="$argslog" sandbox_run '
	mkdir -p /root/.ssh
	fetch_authorized_keys "https://example.com/keys" "/root/.ssh/authorized_keys" "root:root" > /dev/null 2>&1
	assert_eq 1 "$?" "failing key transport rejected"
	fetch_preset_configuration "https://example.com/preset" > /dev/null 2>&1
	assert_eq 1 "$?" "failing preset transport rejected"
	assert_eq "2" "$(grep -cx -- "--proto-redir" "$CURL_ARGS_LOG")" "both downloads pin redirects to https"
	assert_eq "2" "$(grep -cx "=https" "$CURL_ARGS_LOG")" "https is the only redirect protocol"
	assert_eq "2" "$(grep -cx -- "-o" "$CURL_ARGS_LOG")" "both downloads stage through a curl output file"
	assert_eq "2" "$(grep -cx -- "--disable" "$CURL_ARGS_LOG")" "both downloads ignore the curl default configuration"
	sandbox_result
')
report "downloads pin redirects to https and stage their output" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- authorized keys --------------------------------------------------------
# A real Ed25519 public key: the fixture survives ssh-keygen's parse, which
# the truncated blobs a token-only scan accepted would not.
key_fixture='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGweYJI7owxEvWU/jFJpxq3GHhggF5rtr8LPEpwVrry+ test@example'
out=$(sandbox_run '
	fetch_authorized_keys "http://example.com/keys" "/root/.ssh/authorized_keys" "root:root" > /dev/null 2>&1
	assert_eq 1 "$?" "plain http key URL rejected"
	assert_no_file "/root/.ssh/authorized_keys" "no keys written over http"
	assert_eq "" "$(cat "$SHIMLOG")" "rejected URL never reaches curl"
	mkdir -p /root/.ssh
	printf "%s preexisting\n" "${KEY_FIXTURE}" > /root/.ssh/authorized_keys
	fetch_authorized_keys "https://example.com/keys" "/root/.ssh/authorized_keys" "root:root" > /dev/null 2>&1
	assert_eq 1 "$?" "failing transport rejected"
	grep -q "^curl " "$SHIMLOG"
	assert_eq 0 "$?" "download attempted before the transport failed"
	grep -q "preexisting" /root/.ssh/authorized_keys
	assert_eq 0 "$?" "destination untouched on failed download"
	assert_eq "1" "$(wc -l < /root/.ssh/authorized_keys)" "destination kept exactly its old record"
	sandbox_result
')
report "key fetch requires https and bounded transport" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

for body in \
	'404: Not Found' \
	'<html><body>login</body></html>' \
	'' \
	'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI test@example' \
	'ssh-fake AAAAC3NzaC1lZDI1NTE5AAAAIGweYJI7owxEvWU/jFJpxq3GHhggF5rtr8LPEpwVrry+ test@example' \
	'ssh-ed25519 not!base64!' \
	'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGweYJI7owxEvWU/jFJpxq3GHhggF5rtr8LPEpwVrry+ test@example\nNOT-A-KEY' \
; do
	curlcfg="${SANDBOX}/curl-keys-bad.cfg"
	printf 'printf %%b "%s"\nexit 0\n' "$body" > "$curlcfg"
	out=$(CURL_CONFIG="$curlcfg" KEY_FIXTURE="$key_fixture" sandbox_run '
		mkdir -p /root/.ssh
		printf "%s preexisting\n" "${KEY_FIXTURE}" > /root/.ssh/authorized_keys
		fetch_authorized_keys "https://example.com/keys" "/root/.ssh/authorized_keys" "root:root" > /dev/null 2>&1
		assert_eq 1 "$?" "non-key body rejected"
		grep -q "^curl " "$SHIMLOG"
		assert_eq 0 "$?" "download ran before the body was rejected"
		assert_eq "1" "$(wc -l < /root/.ssh/authorized_keys)" "rejected body leaves one record"
		grep -q "preexisting" /root/.ssh/authorized_keys
		assert_eq 0 "$?" "rejected body never replaces keys"
		sandbox_result
	')
	report "key fetch rejects non-key body (${body:0:24})" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
done

curlcfg="${SANDBOX}/curl-keys-good.cfg"
printf 'printf "%%b" "# a comment\\n\\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGweYJI7owxEvWU/jFJpxq3GHhggF5rtr8LPEpwVrry+ test@example\\n\\n"\nexit 0\n' > "$curlcfg"
out=$(CURL_CONFIG="$curlcfg" sandbox_run '
	mkdir -p /root/.ssh
	fetch_authorized_keys "https://example.com/keys" "/root/.ssh/authorized_keys" "root:root" > /dev/null 2>&1
	assert_eq 0 "$?" "valid key body installed"
	grep -q "ssh-ed25519" /root/.ssh/authorized_keys
	assert_eq 0 "$?" "key content installed"
	assert_eq "600" "$(stat -c %a /root/.ssh/authorized_keys)" "keys installed 0600"
	assert_eq "root" "$(stat -c %U /root/.ssh/authorized_keys)" "keys owned by root"
	sandbox_result
')
report "key fetch validates and installs keys 0600" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- pending marker lifecycle ----------------------------------------------
out=$(sandbox_run '
	PUBLIC_IP=""
	set_timezone_and_locales < <(printf "\n") > /dev/null 2>&1
	assert_eq 0 "$?" "skip path returns success"
	assert_file /var/lib/mpwrd/timezone-locale-pending "pending marker created on skip"
	assert_eq "644" "$(stat -c %a /var/lib/mpwrd/timezone-locale-pending)" "pending marker 0644"
	assert_eq "root" "$(stat -c %U /var/lib/mpwrd/timezone-locale-pending)" "pending marker root-owned"
	assert_eq "755" "$(stat -c %a /var/lib/mpwrd)" "state dir 0755"
	sandbox_result
')
report "skipped timezone/locale setup creates pending marker" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	mark_timezone_locale_pending
	PRESET_LOCALE=de_DE.UTF-8
	PRESET_TIMEZONE=Etc/UTC
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "preset path succeeds without geolocation"
	assert_no_file /var/lib/mpwrd/timezone-locale-pending "pending marker cleared on success"
	grep -q "locale-gen de_DE.UTF-8" "$SHIMLOG"
	assert_eq 0 "$?" "locale generation requested"
	grep -q "timedatectl set-timezone Etc/UTC" "$SHIMLOG"
	assert_eq 0 "$?" "preset timezone applied"
	grep -q "LANG=de_DE.UTF-8" /etc/default/locale
	assert_eq 0 "$?" "default locale updated"
	grep -q "^de_DE.UTF-8 UTF-8" /etc/locale.gen
	assert_eq 0 "$?" "preset locale uncommented in locale.gen"
	grep -q "^# en_US.UTF-8 UTF-8" /etc/locale.gen
	assert_eq 0 "$?" "other entries stay commented"
	sandbox_result
')
report "explicit presets configure timezone/locale and clear marker" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# A compatibility symlink for the legacy locale path must survive the
# update: the canonical file it points at is the one that is edited.
out=$(sandbox_run '
	mark_timezone_locale_pending
	rm -f /etc/default/locale
	printf "LANG=C.UTF-8\n" > /etc/locale.conf
	ln -s /etc/locale.conf /etc/default/locale
	PRESET_LOCALE=de_DE.UTF-8
	PRESET_TIMEZONE=Etc/UTC
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "preset path succeeds with the symlinked locale file"
	[[ -L /etc/default/locale ]]
	assert_eq 0 "$?" "compatibility symlink is preserved"
	grep -q "LANG=de_DE.UTF-8" /etc/locale.conf
	assert_eq 0 "$?" "canonical locale file updated through the link"
	assert_no_file /var/lib/mpwrd/timezone-locale-pending "marker cleared on success"
	sandbox_result
')
report "locale setup updates the canonical file behind a compatibility symlink" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	mark_timezone_locale_pending
	export TIMEDATECTL_STATUS=1
	PRESET_LOCALE=de_DE.UTF-8
	PRESET_TIMEZONE=Etc/UTC
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "failed timezone set keeps the run best-effort"
	assert_file /var/lib/mpwrd/timezone-locale-pending "pending marker kept when the set failed"
	grep -q "timedatectl set-timezone Etc/UTC" "$SHIMLOG"
	assert_eq 0 "$?" "timezone set attempted"
	grep -q "^de_DE.UTF-8 UTF-8" /etc/locale.gen
	assert_eq 0 "$?" "locale work continues after the failed set"
	sandbox_result
')
report "failed timezone set keeps the pending marker" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	mark_timezone_locale_pending
	export LOCALEGEN_STATUS=1
	PRESET_LOCALE=de_DE.UTF-8
	set_timezone_and_locales < /dev/null > /dev/null 2>&1
	assert_eq 1 "$?" "locale generation failure fails the step"
	grep -q "LANG=C.UTF-8" /etc/default/locale
	assert_eq 0 "$?" "system default locale unchanged"
	assert_no_file "/home//.bashrc" "user startup files untouched"
	assert_file /var/lib/mpwrd/timezone-locale-pending "seeded marker kept for retry"
	sandbox_result
')
report "failed locale generation leaves setup retryable" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- preset network configuration -------------------------------------------
out=$(sandbox_run '
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=1\nPRESET_NET_USE_STATIC=1\nPRESET_NET_STATIC_IP=192.168.1.10\nPRESET_NET_STATIC_MASK=255.255.253.0\n"
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 1 "$?" "invalid netmask stops the network step"
	assert_no_file "/etc/netplan/30-ethernets-static.yaml" "no netplan file written"
	assert_file /etc/netplan/10-dhcp-all-interfaces.yaml "default dhcp config intact"
	assert_eq "" "$(cat "$SHIMLOG")" "netplan never invoked"
	sandbox_result
')
report "preset network stops on invalid netmask" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
out=$(sandbox_run '
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=0\nPRESET_NET_USE_STATIC=1\nPRESET_NET_STATIC_IP=192.168.1.10\n"
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 0 "$?" "static settings the preset does not apply do not stop setup"
	assert_file /etc/netplan/10-dhcp-all-interfaces.yaml "default dhcp config intact"
	assert_eq "" "$(cat "$SHIMLOG")" "netplan never invoked"
	sandbox_result
')
report "unused static preset values never stop the network step" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=1\nPRESET_NET_USE_STATIC=1\nPRESET_NET_STATIC_IP=192.168.1.10\nPRESET_NET_STATIC_MASK=255.255.255.0\nPRESET_NET_WIFI_ENABLED=1\nPRESET_NET_WIFI_SSID=lab\n"
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 1 "$?" "wifi preset without an adapter stops the step"
	assert_no_file "/etc/netplan/30-wifis-static.yaml" "no wifi netplan file written"
	assert_file /etc/netplan/10-dhcp-all-interfaces.yaml "default dhcp config intact"
	assert_eq "" "$(cat "$SHIMLOG")" "netplan never invoked"
	sandbox_result
')
report "preset network checks the selected adapter type" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(IP_LINK_OUTPUT='2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n    link/ether 02:00:00:00:00:00 brd ff:ff:ff:ff:ff:ff' sandbox_run '
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=1\nPRESET_NET_USE_STATIC=1\nPRESET_NET_STATIC_IP=192.168.1.10\nPRESET_NET_STATIC_MASK=255.255.255.0\nPRESET_NET_ETHERNET_ENABLED=1\n"
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 0 "$?" "ethernet preset succeeds"
	assert_file /etc/netplan/30-ethernets-static.yaml "replacement installed"
	assert_eq "600" "$(stat -c %a /etc/netplan/30-ethernets-static.yaml)" "netplan file 0600"
	grep -q "192.168.1.10/24" /etc/netplan/30-ethernets-static.yaml
	assert_eq 0 "$?" "static address uses converted CIDR"
	grep -Fx "netplan apply" "$SHIMLOG"
	assert_eq 0 "$?" "netplan apply invoked without --timeout"
	assert_no_file /etc/netplan/10-dhcp-all-interfaces.yaml "default dhcp removed after apply succeeded"
	sandbox_result
')
report "ethernet preset applies replacement before removing default" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(IP_LINK_OUTPUT='2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n    link/ether 02:00:00:00:00:00 brd ff:ff:ff:ff:ff:ff' sandbox_run '
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=1\nPRESET_NET_USE_STATIC=1\nPRESET_NET_STATIC_IP=192.168.1.10\nPRESET_NET_STATIC_MASK=255.255.255.0\nPRESET_NET_ETHERNET_ENABLED=1\n"
	# Fail only the first atomic_write (the candidate staging) and let the
	# rollback restores use the real one: a failed write must leave the
	# default DHCP file and its backup intact, with no candidate or
	# staging file left behind.
	AW_ORIG=$(declare -f atomic_write | sed "1s/^.*$/aw_real()/")
	eval "$AW_ORIG"
	touch /etc/netplan/.stage-fail
	atomic_write() {
		if [[ -f /etc/netplan/.stage-fail ]]; then
			rm -f /etc/netplan/.stage-fail
			return 1
		fi
		aw_real "$@"
	}
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 1 "$?" "failed staging fails the network step"
	assert_file /etc/netplan/10-dhcp-all-interfaces.yaml "default dhcp config intact after failed staging"
	assert_no_file "/etc/netplan/30-ethernets-static.yaml" "candidate absent after failed staging"
	assert_eq "" "$(find /etc/netplan -name "*.firstlogin-backup.*" -o -name "*.tmp.*")" "no backup or staging leftovers"
	assert_eq "1" "$(grep -c "netplan apply" "$SHIMLOG")" "restored configuration reapplied once"
	sandbox_result
')
report "failed staging keeps the default configuration intact" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(IP_LINK_OUTPUT='2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n    link/ether 02:00:00:00:00:00 brd ff:ff:ff:ff:ff:ff' sandbox_run '
	export NETPLAN_STATUS=1
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=1\nPRESET_NET_USE_STATIC=1\nPRESET_NET_STATIC_IP=192.168.1.10\nPRESET_NET_STATIC_MASK=255.255.255.0\nPRESET_NET_ETHERNET_ENABLED=1\n"
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 1 "$?" "failed netplan apply fails the step"
	assert_no_file "/etc/netplan/30-ethernets-static.yaml" "candidate removed after failed apply"
	assert_file /etc/netplan/10-dhcp-all-interfaces.yaml "default dhcp config restored"
	assert_eq "2" "$(grep -Fc "netplan apply" "$SHIMLOG")" "apply attempted, then restore reapplied"
	sandbox_result
')
report "failed apply restores the previous network configuration" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

curlcfg="${SANDBOX}/curl-empty.cfg"
printf 'exit 0\n' > "$curlcfg"
out=$(CURL_CONFIG="$curlcfg" IP_LINK_OUTPUT='2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n    link/ether 02:00:00:00:00:00 brd ff:ff:ff:ff:ff:ff' IW_DEV_OUTPUT='phy0\n\tInterface wlan0' sandbox_run '
	preset_net_setup "PRESET_NET_CHANGE_DEFAULTS=1\nPRESET_NET_USE_STATIC=0\nPRESET_NET_WIFI_ENABLED=1\nPRESET_NET_WIFI_SSID=Lab,East\nPRESET_NET_WIFI_KEY=s3cret\n"
	do_firstrun_automated_network_configuration > /dev/null 2>&1
	assert_eq 0 "$?" "wifi preset with adapter succeeds"
	assert_file /etc/netplan/30-wifis-dhcp.yaml "wifi netplan file written"
	grep -F "\"Lab,East\":" /etc/netplan/30-wifis-dhcp.yaml > /dev/null
	assert_eq 0 "$?" "ssid with comma serialized intact"
	assert_eq "600" "$(stat -c %a /etc/netplan/30-wifis-dhcp.yaml)" "wifi secrets staged 0600"
	sandbox_result
')
report "wifi preset stages secrets 0600 with quoted ssid" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- wifi wizard staging failures --------------------------------------------
# The geolocation endpoints answer per case: ipinfo stays empty so the
# wizard branch runs, and the run returns before geolocation is consulted.
wizardcfg="${SANDBOX}/curl-wizard.cfg"
{
	printf 'case "$*" in\n'
	printf '\t*ipinfo.io*) exit 0 ;;\n'
	printf '\t*ipwho.is*) exit 0 ;;\n'
	printf 'esac\nexit 1\n'
} > "$wizardcfg"
# Attempt 1 installs an unproven candidate whose empty password skips the
# link probes; attempt 2 fails to stage. The unproven candidate must not
# survive the early return: the previous configuration (or nothing) is
# restored and reapplied before the failure is reported.
out=$(CURL_CONFIG="$wizardcfg" IW_DEV_OUTPUT='phy0\n\tInterface wlan0' IW_SCAN_OUTPUT='SSID: Lab\nSSID: East' WIFI_MKTEMP_FAIL_AT=2 sandbox_run '
	set_timezone_and_locales < <(printf "y\n1\n\n1\n\n") > /dev/null 2>&1
	assert_eq 1 "$?" "staging failure on the second attempt fails the wizard"
	assert_no_file /etc/netplan/30-wifis-dhcp.yaml "unproven candidate removed on staging failure"
	assert_eq "2" "$(grep -Fc "netplan apply" "$SHIMLOG")" "install and restore each applied once"
	assert_eq "" "$(find /etc/netplan -name "*.tmp.*" -o -name "*.firstlogin-backup.*" -o -name "*.restore.*")" "no staging or backup leftovers"
	sandbox_result
')
report "wizard staging failure removes the unproven candidate" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# The same failure with a preset-installed file must put the preset's
# configuration back instead of leaving the unproven candidate live.
out=$(CURL_CONFIG="$wizardcfg" IW_DEV_OUTPUT='phy0\n\tInterface wlan0' IW_SCAN_OUTPUT='SSID: Lab\nSSID: East' WIFI_MKTEMP_FAIL_AT=2 sandbox_run '
	printf "preset-wifi\n" > /etc/netplan/30-wifis-dhcp.yaml
	set_timezone_and_locales < <(printf "y\n1\n\n1\n\n") > /dev/null 2>&1
	assert_eq 1 "$?" "staging failure fails the wizard with a previous file"
	assert_eq "preset-wifi" "$(cat /etc/netplan/30-wifis-dhcp.yaml)" "previous configuration restored"
	assert_eq "" "$(find /etc/netplan -name "*.tmp.*" -o -name "*.firstlogin-backup.*" -o -name "*.restore.*")" "no staging or backup leftovers"
	grep -q "netplan apply" "$SHIMLOG"
	assert_eq 0 "$?" "restored configuration reapplied"
	sandbox_result
')
report "wizard staging failure restores a preset wifi configuration" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"


# --- shell menu -------------------------------------------------------------
out=$(sandbox_run '
	set_shell < <(printf "3\n") > /dev/null 2>&1
	assert_eq 0 "$?" "set_shell succeeds"
	assert_eq "bash-static" "$USER_SHELL" "third displayed choice accepted"
	grep -q "chsh -s /bin/bash-static" "$SHIMLOG"

	assert_eq 0 "$?" "chsh received the selected shell path"
	sandbox_result
')
report "shell menu accepts every displayed choice" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
out=$(sandbox_run '
	set_shell < <(printf "1\n") > /dev/null 2>&1
	assert_eq 0 "$?" "set_shell succeeds"
	assert_eq "bash" "$USER_SHELL" "first displayed choice accepted"
	grep -Fx "chsh -s /bin/bash" "$SHIMLOG"
	assert_eq 0 "$?" "chsh received the full-match shell path"
	assert_eq "0" "$(grep -c "chsh -s /bin/bash-static" "$SHIMLOG")" "substring shell matches are never picked"
	sandbox_result
')
report "chsh receives the same shell path written for users" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- account recovery -------------------------------------------------------
out=$(sandbox_run '
	printf "root:x:0:0:root:/root:/bin/bash\noperator:x:1000:1000:operator:/home/operator:/bin/sh\n" > /etc/passwd
	: > /root/.not_logged_in_yet
	before=$(cat /etc/passwd)
	add_user < /dev/null > /dev/null 2>&1
	assert_eq 1 "$?" "unrecorded existing account rejected"
	assert_eq "$before" "$(cat /etc/passwd)" "passwd database untouched"
	assert_eq "" "$(cat "$SHIMLOG")" "no password or account changes"
	assert_no_file /var/lib/mpwrd/firstlogin-user "no recovery record written"
	sandbox_result
')
report "add_user rejects accounts it did not create" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	: > /root/.not_logged_in_yet
	add_user < <(printf "root\nbob\npw12345\npw12345\n") > /dev/null 2>&1
	assert_eq 0 "$?" "root is rejected then the next name proceeds"
	grep -q "^bob:x:1001:" /etc/passwd
	assert_eq 0 "$?" "following username created"
	grep -q "passwd bob" "$SHIMLOG"
	assert_eq 0 "$?" "password set for the new account"
	assert_eq "bob" "$(head -n 1 /var/lib/mpwrd/firstlogin-user)" "recovery record written"
	assert_file /home/bob/.profile "home populated from skel"
	sandbox_result
')
report "add_user rejects root and accepts a replacement name" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	: > /root/.not_logged_in_yet
	PRESET_USER_NAME=alice
	PRESET_USER_PASSWORD=pw12345
	PRESET_DEFAULT_REALNAME=Alice
	add_user < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "preset account creation succeeds"
	grep -q "^alice:x:1001:" /etc/passwd
	assert_eq 0 "$?" "account created"
	grep -q "passwd alice" "$SHIMLOG"
	assert_eq 0 "$?" "preset password applied"
	assert_eq "alice" "$(head -n 1 /var/lib/mpwrd/firstlogin-user)" "recovery record written"
	assert_eq "644" "$(stat -c %a /var/lib/mpwrd/firstlogin-user)" "recovery record installed 0644"
	assert_eq "" "$(find /var/lib/mpwrd -name "*.tmp.*")" "no staging file left beside the record"
	assert_file /home/alice/.profile "home created"
	sandbox_result
')
report "add_user preset run creates account and recovery record" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	printf "root:x:0:0:root:/root:/bin/bash\nbob:x:1001:1001:Bob,,,:/home/bob:/bin/bash\n" > /etc/passwd
	printf "root:x:0:\nbob:x:1001:\n" > /etc/group
	mkdir -p /var/lib/mpwrd
	printf "bob\n" > /var/lib/mpwrd/firstlogin-user
	mkdir -p /home/bob
	echo root-owned > /home/bob/leftover
	: > /root/.not_logged_in_yet
	PRESET_USER_NAME=bob
	PRESET_USER_PASSWORD=pw12345
	add_user < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "recorded account recovery succeeds"
	assert_file /home/bob/.profile "skeleton copy completed on resume"
	grep -q "chown -R bob:bob /home/bob" "$SHIMLOG"
	assert_eq 0 "$?" "recursive ownership repair invoked"
	grep -q "passwd bob" "$SHIMLOG"
	assert_eq 0 "$?" "password reset on resume"
	grep -q "^alice" /etc/passwd
	assert_eq 1 "$?" "no second account created"
	sandbox_result
')
report "add_user resumes recorded account and repairs home" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"
out=$(sandbox_run '
	printf "root:x:0:0:root:/root:/bin/bash\nbob:x:1001:1001:Bob,,,:/home/bob:/bin/bash\n" > /etc/passwd
	mkdir -p /var/lib/mpwrd
	printf "bob\n" > /var/lib/mpwrd/firstlogin-user
	mkdir -p /home/bob
	printf "custom\n" > /home/bob/.bashrc
	: > /root/.not_logged_in_yet
	# A single-map namespace owns every file as root and cannot chown, so
	# fake the user-owned home an interrupted useradd --create-home leaves
	# between creating the directory and copying the skeleton.
	stat() {
		if [[ "${2:-}" == "%U" && "${4:-}" == "/home/bob" ]]; then
			printf "bob\n"
		else
			command stat "$@"
		fi
	}
	PRESET_USER_NAME=bob
	PRESET_USER_PASSWORD=pw12345
	add_user < /dev/null > /dev/null 2>&1
	assert_eq 0 "$?" "owned-but-empty home recovery succeeds"
	assert_file /home/bob/.profile "missing skeleton entry copied"
	assert_eq "custom" "$(cat /home/bob/.bashrc)" "existing user file not clobbered"
	assert_eq "bob" "$(cat /var/lib/mpwrd/firstlogin-home-bob)" "completion record written"
	grep -q "passwd bob" "$SHIMLOG"
	assert_eq 0 "$?" "password reset on resume"
	sandbox_result
')
report "add_user completes an interrupted skeleton copy" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	: > /root/.not_logged_in_yet
	export USERADD_STATUS=1
	PRESET_USER_NAME=dave
	PRESET_USER_PASSWORD=pw12345
	PRESET_DEFAULT_REALNAME=Dave
	( add_user < /dev/null > /dev/null 2>&1 )
	assert_eq 1 "$?" "failing useradd stops setup"
	grep -q "^dave:x:1001:" /etc/passwd
	assert_eq 0 "$?" "account row exists after the partial failure"
	assert_eq "dave" "$(head -n 1 /var/lib/mpwrd/firstlogin-user)" "recovery record survives a partial useradd"
	sandbox_result
')
report "add_user keeps the recovery record when useradd fails after creating the account" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	: > /root/.not_logged_in_yet
	cp -p "$SHIMDIR/useradd" "$SHIMDIR/useradd.orig"
	cat > "$SHIMDIR/useradd" <<"SH"
#!/bin/sh
printf "useradd %s\n" "$*" >> "$SHIMLOG"
exit 1
SH
	chmod +x "$SHIMDIR/useradd"
	PRESET_USER_NAME=erin
	PRESET_USER_PASSWORD=pw12345
	PRESET_DEFAULT_REALNAME=Erin
	( add_user < /dev/null > /dev/null 2>&1 )
	assert_eq 1 "$?" "failing useradd stops setup"
	assert_no_file /var/lib/mpwrd/firstlogin-user "recovery record removed when no account exists"
	mv -f "$SHIMDIR/useradd.orig" "$SHIMDIR/useradd"
	sandbox_result
')
report "add_user drops the recovery record when useradd leaves no account" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	: > /root/.not_logged_in_yet
	export PASSWD_STATUS=1
	PRESET_USER_NAME=carol
	PRESET_USER_PASSWORD=pw12345
	# Subshell: the attempt-limit exit must end add_user, not this sandbox.
	( add_user < /dev/null > /dev/null 2>&1 )
	assert_eq 1 "$?" "failing preset password stops setup instead of looping"
	grep -q "^carol:x:1001:" /etc/passwd
	assert_eq 0 "$?" "account was created before the password failure"
	assert_eq "carol" "$(head -n 1 /var/lib/mpwrd/firstlogin-user)" "recovery record written for retry"
	assert_eq "3" "$(grep -c "^passwd carol" "$SHIMLOG")" "exactly three bounded attempts, then exit"
	sandbox_result
')
report "add_user preset password failure exits non-zero" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

out=$(sandbox_run '
	: > /root/.not_logged_in_yet
	# Subshell: the attempt-limit exit must end add_user, not this sandbox.
	( add_user < <(printf "bob\n\n\n\n\n\n\n\n\n") > /dev/null 2>&1 )
	assert_eq 1 "$?" "empty password attempts are bounded and exit non-zero"
	assert_eq "0" "$(grep -c "^passwd" "$SHIMLOG")" "empty entries never reach passwd"
	assert_no_file "/home/bob" "no account without a password"
	sandbox_result
')
report "add_user empty password attempts exhaust and exit" "$?" ; [[ -n "$out" ]] && printf '%s\n' "$out"

# --- summary ----------------------------------------------------------------
if [[ $failures -eq 0 ]]; then
	echo "PASS: all firstlogin resilience cases green"
else
	echo "FAIL: $failures case(s) failed"
fi
rm -rf "$SANDBOX"
exit $((failures > 0))
