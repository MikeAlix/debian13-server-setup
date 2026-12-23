#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source <(sed -n '/^normalize_port_list() {/,/^}/p; /^check_firewall_owner() {/,/^}/p' debian13-server-setup.sh |
  sed 's@/run/debian13-nftables-settings.lock@/dev/null@')
die() { exit 1; }
flock() { return 0; }
nft() { [[ "$active" == 1 ]]; }
NFT_CONFIG=$(mktemp)
trap 'rm -f "$NFT_CONFIG"' EXIT
MANAGE_FIREWALL=1 DRY_RUN=0 active=0
check_firewall_owner
active=1
if (check_firewall_owner); then exit 1; fi
active=0
echo '# Managed by debian13-nftables-settings.sh' > "$NFT_CONFIG"
if (check_firewall_owner); then exit 1; fi
MANAGE_FIREWALL=0 check_firewall_owner
[[ $(normalize_port_list $'443,022 22\n80') == '22 80 443' ]]
if (normalize_port_list '22,65536'); then exit 1; fi
echo OK
