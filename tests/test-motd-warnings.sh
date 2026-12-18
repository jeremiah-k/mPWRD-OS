#!/bin/bash

# Deterministic checks for the timezone/locale warning block of
# overlay/fs/etc/update-motd.d/97-mpwrd-warnings. Each case builds a
# throwaway sysroot and runs the real script against it via
# MPWRD_SYSROOT, so no host state is read as a fixture or modified.

set -u

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/overlay/fs/etc/update-motd.d/97-mpwrd-warnings"
MARKER="var/lib/mpwrd/timezone-locale-pending"
WARN="Timezone/locale not configured!"
failures=0

bash -n "$SCRIPT" || exit 1

# run_case <name> <timezone content> <locale file content>
#          <seed marker yes|no> <expect warning yes|no> <expect marker yes|no>
run_case() {
  local name="$1" tz="$2" locale="$3" seed="$4" want_warn="$5" want_marker="$6"
  local sysroot out got_warn got_marker
  sysroot="$(mktemp -d)"
  mkdir -p "${sysroot}/etc/default" "${sysroot}/var/lib/mpwrd"
  [ -n "$tz" ] && printf '%s\n' "$tz" > "${sysroot}/etc/timezone"
  [ -n "$locale" ] && printf '%s\n' "$locale" > "${sysroot}/etc/default/locale"
  [ "$seed" = "yes" ] && : > "${sysroot}/${MARKER}"

  out="$(MPWRD_SYSROOT="$sysroot" bash "$SCRIPT")"

  case "$out" in
    *"$WARN"*) got_warn=yes ;;
    *) got_warn=no ;;
  esac
  [ -e "${sysroot}/${MARKER}" ] && got_marker=yes || got_marker=no

  if [ "$got_warn" = "$want_warn" ] && [ "$got_marker" = "$want_marker" ]; then
    echo "ok   - $name"
    if [ "$want_warn" = "yes" ]; then
      local needle
      for needle in "armbian-config" "timedatectl set-timezone"; do
        case "$out" in
          *"$needle"*) ;;
          *) echo "FAIL - $name: warning lost '$needle'"
             failures=$((failures + 1)) ;;
        esac
      done
    fi
  else
    echo "FAIL - $name (warn=$got_warn want=$want_warn, marker=$got_marker want=$want_marker)"
    failures=$((failures + 1))
  fi
  rm -rf "$sysroot"
}

# No marker: silent even with untouched defaults, and nothing written.
run_case "no marker keeps defaults silent" \
  "Etc/UTC" "LANG=C.UTF-8" no no no

# Marker plus defaults: warn, keep the marker, retain the how-to lines.
run_case "pending defaults warn" \
  "Etc/UTC" 'LANG="C.UTF-8"' yes yes yes
run_case "pending defaults warn, unquoted LANG=C" \
  "Etc/UTC" "LANG=C" yes yes yes

# Stock images: the build ships the host timezone and en_US.UTF-8, so
# the marker must survive the first render on exactly that state.
run_case "pending shipped defaults warn" \
  "America/Chicago" 'LANG="en_US.UTF-8"' yes yes yes
run_case "pending shipped defaults warn, unquoted" \
  "Etc/UTC" "LANG=en_US.UTF-8" yes yes yes

# Marker with a configured locale: clear the marker, silent. Timezone
# changes alone keep the warning until the marker is dismissed.
run_case "configured locale clears marker" \
  "Etc/UTC" "LANG=de_DE.UTF-8" yes no no
run_case "timezone-only config keeps warning" \
  "Europe/Berlin" "LANG=en_US.UTF-8" yes yes yes

# A missing or unusable locale file cannot establish successful setup.
run_case "missing locale preserves pending marker" \
  "Etc/UTC" "" yes yes yes
run_case "invalid LANG preserves pending marker" \
  "Etc/UTC" 'LANG="broken' yes yes yes
run_case "ambiguous LANG preserves pending marker" \
  "Etc/UTC" $'LANG=C.UTF-8\nLANG=de_DE.UTF-8' yes yes yes

if [ "$failures" -eq 0 ]; then
  echo "all cases passed"
  exit 0
fi
echo "$failures case(s) failed"
exit 1
