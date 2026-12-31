#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source <(sed '$d' debian13-server-setup.sh)

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ "$(normalize_action swap)" == "swap" ]] || fail "normalize swap"
[[ "$(normalize_action LOGS)" == "logging" ]] || fail "normalize alias"
[[ "$(normalize_action incus)" == "incus" ]] || fail "normalize incus"
if (ACTION="does-not-exist"; validate_action) >/dev/null 2>&1; then fail "unknown action accepted"; fi
if (ACTION=swap; NO_SWAP=1; validate_action) >/dev/null 2>&1; then fail "swap + no-swap accepted"; fi
if (ACTION=incus; INCUS_ARG=0; validate_action) >/dev/null 2>&1; then fail "incus + no-incus accepted"; fi
if (ACTION=firewall; MANAGE_FIREWALL=0; validate_action) >/dev/null 2>&1; then fail "firewall + no-firewall accepted"; fi
if (ACTION=fail2ban; FAIL2BAN=0; validate_action) >/dev/null 2>&1; then fail "fail2ban + no-fail2ban accepted"; fi
if (ACTION=swap; BASE_ONLY=1; validate_action) >/dev/null 2>&1; then fail "swap + base-only accepted"; fi

# Every single action must dispatch only to its own handler.
called=""
ensure_action_packages() { :; }
load_state() { :; }
configure_swap() { called="swap"; }
install_incus() { called="incus"; }
install_base_packages() { called="packages"; }
prompt_hostname() { called="hostname"; }
configure_terminal_prompt() { called="prompt"; }
configure_swappiness() { called="swappiness"; }
configure_sysctl_tuning() { called="tuning"; }
configure_auto_updates() { called="auto-updates"; }
configure_ntp() { called="ntp"; }
configure_logging() { called="logging"; }
prompt_log_size() { :; }
configure_fail2ban() { called="fail2ban:$*"; }
configure_locale_and_timezone() { called="locale"; }
check_firewall_owner() { :; }
init_firewall_allowlist() { :; }
ssh_ports() { echo 22; }
apply_firewall() { called="firewall:$*"; }

SSH_PORTS=3248
for action in swap incus packages hostname prompt swappiness tuning auto-updates ntp logging fail2ban locale; do
  called=""
  run_single_action "$action"
  case "$called" in
    "$action"|"$action":*) ;;
    *) fail "action $action dispatched to '$called'" ;;
  esac
done

called=""
run_single_action firewall
[[ "$called" == "firewall:22" ]] || fail "firewall args: $called"

# A single action must not turn on full setup flags.
BASE_SETUP=1 SSH_HARDENING=1
run_single_action swap
[[ "$BASE_SETUP" == "1" ]] || fail "swap should keep base flag for configure_swap"
echo OK
