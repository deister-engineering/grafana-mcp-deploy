#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this installer as root on a Proxmox VE host." >&2
  exit 1
fi

for command_name in pct pveam pvesh pvesm whiptail ip python3 curl sha256sum tar grep od tr; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    echo "Required command not found: ${command_name}" >&2
    exit 1
  fi
done

if [[ ! -t 0 || ! -t 1 ]]; then
  echo "Run this installer from an interactive terminal." >&2
  exit 1
fi

cancel() {
  echo "Cancelled. No container was created."
  exit 0
}

ask_input() {
  local title="$1"
  local prompt="$2"
  local default="$3"

  if ! REPLY=$(whiptail --title "$title" --inputbox "$prompt" 10 76 "$default" 3>&1 1>&2 2>&3); then
    cancel
  fi
}

ask_secret() {
  local title="$1"
  local prompt="$2"

  if ! REPLY=$(whiptail --title "$title" --passwordbox "$prompt" 10 76 3>&1 1>&2 2>&3); then
    cancel
  fi
}

ask_menu() {
  local title="$1"
  local prompt="$2"
  shift 2

  if ! REPLY=$(whiptail --title "$title" --menu "$prompt" 18 76 10 "$@" 3>&1 1>&2 2>&3); then
    cancel
  fi
}

ask_number() {
  local title="$1"
  local prompt="$2"
  local default="$3"
  local minimum="$4"
  local maximum="$5"

  while true; do
    ask_input "$title" "$prompt" "$default"
    if [[ "$REPLY" =~ ^[0-9]+$ ]] && (( 10#$REPLY >= minimum && 10#$REPLY <= maximum )); then
      return
    fi
    whiptail --title "Invalid value" --msgbox "Enter a whole number from ${minimum} to ${maximum}." 8 68
  done
}

valid_ipv4() {
  local address="$1"
  local -a octets
  local octet

  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS='.' read -r -a octets <<< "$address"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

is_public_ssh_key_file() {
  local path="$1"

  [[ -f "$path" && -r "$path" && -s "$path" ]] || return 1
  if grep -q 'PRIVATE KEY-----' "$path"; then
    return 1
  fi
  grep -Eq '(^|[[:space:]])(ssh-[[:alnum:]@._+-]+|ecdsa-sha2-[[:alnum:]@._+-]+|sk-[[:alnum:]@._+-]+)[[:space:]]+[A-Za-z0-9+/]+={0,2}([[:space:]]|$)' "$path"
}

valid_allowed_hosts() {
  local hosts="${1//[[:space:]]/}"
  local host port
  local -a entries

  [[ -n "$hosts" && "$hosts" != *"*"* ]] || return 1
  IFS=',' read -r -a entries <<< "$hosts"
  for host in "${entries[@]}"; do
    [[ "$host" =~ ^(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)(:([0-9]{1,5}))?$ ]] || return 1
    port="${BASH_REMATCH[4]:-}"
    if [[ -n "$port" ]] && (( 10#$port < 1 || 10#$port > 65535 )); then
      return 1
    fi
  done
}

valid_grafana_url() {
  python3 - "$1" <<'PY'
import sys
from urllib.parse import urlsplit

value = sys.argv[1]
if any(char.isspace() or char in "\"'\\$`" for char in value):
    raise SystemExit(1)
try:
    parsed = urlsplit(value)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise SystemExit(1)
    if parsed.username or parsed.password or parsed.query or parsed.fragment:
        raise SystemExit(1)
    parsed.port
except ValueError:
    raise SystemExit(1)
PY
}

next_ctid=$(pvesh get /cluster/nextid)
if [[ ! "$next_ctid" =~ ^[0-9]+$ ]]; then
  echo "Could not get a valid next container ID from Proxmox." >&2
  exit 1
fi

ask_input "Container ID" "Enter an unused Proxmox container ID (100-999999999)." "$next_ctid"
while [[ ! "$REPLY" =~ ^[0-9]+$ ]] || (( 10#$REPLY < 100 || 10#$REPLY > 999999999 )) || pct config "$REPLY" >/dev/null 2>&1 || [[ -e "/var/lib/lxc/${REPLY}" || -L "/var/lib/lxc/${REPLY}" ]]; do
  whiptail --title "Invalid container ID" --msgbox "Choose an unused container ID from 100 to 999999999 with no existing Proxmox config or leftover /var/lib/lxc path." 8 76
  ask_input "Container ID" "Enter an unused Proxmox container ID (100-999999999)." "$next_ctid"
done
CTID="$REPLY"

ask_input "Hostname" "Enter the container hostname (letters, numbers, and hyphens)." "grafana-mcp"
while [[ ! "$REPLY" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; do
  whiptail --title "Invalid hostname" --msgbox "Use 1-63 letters, numbers, or hyphens; the first and last characters must be letters or numbers." 8 72
  ask_input "Hostname" "Enter the container hostname." "grafana-mcp"
done
CT_HOSTNAME="$REPLY"

ask_number "CPU cores" "Number of CPU cores for the container." "1" 1 8192
CORES="$REPLY"
ask_number "Memory" "Memory for the container in MiB." "512" 256 1048576
MEMORY_MB="$REPLY"
ask_number "Swap" "Swap for the container in MiB (0 disables swap)." "256" 0 1048576
SWAP_MB="$REPLY"
ask_number "Root disk" "Root disk size in GiB." "8" 2 1048576
DISK_GB="$REPLY"

mapfile -t rootfs_storages < <(pvesm status --content rootdir | awk 'NR > 1 && $3 == "active" { print $1 }')
if (( ${#rootfs_storages[@]} == 0 )); then
  echo "No active Proxmox storage supports container root disks." >&2
  exit 1
fi
storage_menu=()
for storage in "${rootfs_storages[@]}"; do
  storage_menu+=("$storage" "Container disk storage")
done
ask_menu "Root disk storage" "Choose storage for the LXC root disk." "${storage_menu[@]}"
STORAGE="$REPLY"

mapfile -t template_storages < <(pvesm status --content vztmpl | awk 'NR > 1 && $3 == "active" { print $1 }')
if (( ${#template_storages[@]} == 0 )); then
  echo "No active Proxmox storage supports container templates." >&2
  exit 1
fi
template_menu=()
for storage in "${template_storages[@]}"; do
  template_menu+=("$storage" "Container template storage")
done
ask_menu "Template storage" "Choose storage for the Debian LXC template." "${template_menu[@]}"
TEMPLATE_STORAGE="$REPLY"

TEMPLATE=$(pveam available --section system | awk '$2 ~ /^debian-(12|13)-standard_/ { print $2 }' | sort -V | tail -n 1)
if [[ -z "$TEMPLATE" ]]; then
  echo "No Debian 12 or 13 standard template is available in the Proxmox catalog." >&2
  exit 1
fi

mapfile -t bridges < <(ip -o link show | awk -F': ' '$2 ~ /^vmbr[0-9]+/ { sub(/@.*/, "", $2); print $2 }')
if (( ${#bridges[@]} == 0 )); then
  echo "No vmbr* network bridge was found on this Proxmox host." >&2
  exit 1
fi
network_json=$(pvesh get "/nodes/$(hostname -s)/network" --output-format json)
bridge_comments=$(python3 -c '
import json
import sys

for interface in json.load(sys.stdin):
    name = interface.get("iface")
    if name:
        comment = " ".join(str(interface.get("comments") or "").split())
        print(f"{name}\t{comment}")
' <<< "$network_json")
declare -A interface_comments=()
while IFS=$'\t' read -r interface comment; do
  [[ -n "$interface" ]] && interface_comments["$interface"]="$comment"
done <<< "$bridge_comments"
bridge_menu=()
for bridge in "${bridges[@]}"; do
  comment="${interface_comments[$bridge]:-No Proxmox comment set}"
  if (( ${#comment} > 100 )); then
    comment="${comment:0:97}..."
  fi
  bridge_menu+=("$bridge" "$comment")
done
ask_menu "Network bridge" "Choose a bridge. Descriptions come from the Proxmox interface comments." "${bridge_menu[@]}"
BRIDGE="$REPLY"

ask_menu "Container IPv4" "Choose how the container receives its IPv4 address." \
  "dhcp" "Get an address from DHCP" \
  "static" "Configure a static address"
if [[ "$REPLY" == "dhcp" ]]; then
  IP_CONFIG="ip=dhcp"
  MCP_HOST_DEFAULT="grafana-mcp.lan"
else
  while true; do
    ask_input "Static IPv4 address" "Enter the container address in CIDR notation (for example 192.168.1.20/24)." "192.168.1.20/24"
    if [[ "$REPLY" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3})/([0-9]{1,2})$ ]]; then
      candidate_address="${BASH_REMATCH[1]}"
      candidate_prefix="${BASH_REMATCH[3]}"
      if valid_ipv4 "$candidate_address" && (( 10#$candidate_prefix <= 32 )); then
        STATIC_ADDRESS="$candidate_address"
        STATIC_PREFIX="$candidate_prefix"
        break
      fi
    fi
    whiptail --title "Invalid IPv4 address" --msgbox "Enter a valid IPv4 address and prefix from 0 to 32, such as 192.168.1.20/24." 8 72
  done

  while true; do
    ask_input "IPv4 gateway" "Enter the IPv4 gateway for this network." "192.168.1.1"
    if valid_ipv4 "$REPLY"; then
      STATIC_GATEWAY="$REPLY"
      break
    fi
    whiptail --title "Invalid gateway" --msgbox "Enter a valid IPv4 gateway address." 8 64
  done
  IP_CONFIG="ip=${STATIC_ADDRESS}/${STATIC_PREFIX},gw=${STATIC_GATEWAY}"
  MCP_HOST_DEFAULT="$STATIC_ADDRESS"
fi

while true; do
  ask_input "DNS server (optional)" "Enter an IPv4 DNS server, or leave blank to use the Proxmox host setting." ""
  DNS_SERVER="$REPLY"
  if [[ -z "$DNS_SERVER" ]] || valid_ipv4 "$DNS_SERVER"; then
    break
  fi
  whiptail --title "Invalid DNS server" --msgbox "Enter a valid IPv4 DNS server or leave the field blank." 8 64
done

SSH_PUBLIC_KEYS_FILE=""
if whiptail --title "SSH public keys" --defaultno --yesno \
  "Would you like to install SSH public key(s) in the new container? This uses a public-key file on the Proxmox host; private keys are not needed." \
  10 72; then
  while true; do
    ask_input "SSH public-key file" "Enter the absolute path to a public-key file (one OpenSSH key per line, for example /root/.ssh/id_ed25519.pub)." ""
    if [[ "$REPLY" == /* ]] && is_public_ssh_key_file "$REPLY"; then
      SSH_PUBLIC_KEYS_FILE="$REPLY"
      break
    fi
    whiptail --title "Invalid public-key file" --msgbox "Choose a readable, non-empty OpenSSH public-key file. Do not select a private key." 8 72
  done
  SSH_ACCESS="Public key(s) from ${SSH_PUBLIC_KEYS_FILE}"
else
  ssh_prompt_status=$?
  if (( ssh_prompt_status != 1 )); then
    cancel
  fi
  SSH_ACCESS="Not configured"
fi

ask_number "MCP port" "TCP port for the streamable HTTP listener." "8000" 1024 65535
MCP_PORT="$REPLY"

whiptail --title "Allowed MCP Host values" --msgbox \
  "These are the HTTP Host values accepted by this MCP server, not your Grafana address.\n\nDirect example: 192.168.1.50:${MCP_PORT} for http://192.168.1.50:${MCP_PORT}/mcp\n\nReverse-proxy example: mcp.example.com if the proxy sends Host: mcp.example.com to this server. Enter the exact Host value the MCP server receives; use commas for multiple values.\n\nThe DHCP default is only an example. Use a reserved IP or DNS name that clients can reach, or replace it with the actual address." \
  16 78

while true; do
  ask_input "Allowed MCP Host values" \
    "Enter the exact Host value this MCP server receives (not the Grafana host). Example: 192.168.1.50:${MCP_PORT} or mcp.example.com; comma-separate multiple values." \
    "${MCP_HOST_DEFAULT}:${MCP_PORT}"
  MCP_ALLOWED_HOSTS="${REPLY//[[:space:]]/}"
  if valid_allowed_hosts "$MCP_ALLOWED_HOSTS"; then
    break
  fi
  whiptail --title "Invalid Host values" --msgbox "Enter the Host header value(s) for this MCP server: hostnames or bracketed IPv6 addresses, optionally with ports, separated by commas. Wildcards are not allowed." 9 76
done

while true; do
  ask_input "Grafana URL" "Enter the base URL of your Grafana instance (Grafana 9 or later)." "https://grafana.example.com"
  GRAFANA_URL="$REPLY"
  if valid_grafana_url "$GRAFANA_URL"; then
    break
  fi
  whiptail --title "Invalid Grafana URL" --msgbox "Use an http:// or https:// Grafana base URL without credentials, query, or fragment." 9 72
done

while true; do
  ask_secret "Grafana service-account token" "Paste a Grafana service-account token. It is stored in a root-protected file, not in the service command line."
  if [[ -n "$REPLY" && "$REPLY" != *$'\n'* && "$REPLY" != *$'\r'* ]]; then
    GRAFANA_TOKEN="$REPLY"
    break
  fi
  whiptail --title "Token required" --msgbox "Enter a non-empty, single-line Grafana service-account token." 8 68
done

ENABLE_WRITE="no"
if whiptail --title "Grafana write tools" --defaultno --yesno \
  "Enable tools that can create, update, or delete Grafana resources?\n\nChoose No for read-only access. The Grafana service account must also have suitable RBAC permissions." \
  12 76; then
  ENABLE_WRITE="yes"
else
  prompt_status=$?
  if (( prompt_status != 1 )); then
    cancel
  fi
fi

if [[ "$ENABLE_WRITE" == "yes" ]]; then
  WRITE_SUMMARY="Enabled"
else
  WRITE_SUMMARY="Disabled (read-only)"
fi

whiptail --title "Confirm deployment" --yesno \
  "Create an unprivileged Debian LXC for Grafana MCP?\n\nContainer ID: ${CTID}\nHostname: ${CT_HOSTNAME}\nCPU / memory / swap: ${CORES} / ${MEMORY_MB} MiB / ${SWAP_MB} MiB\nRoot disk: ${DISK_GB} GiB on ${STORAGE}\nTemplate: ${TEMPLATE} on ${TEMPLATE_STORAGE}\nBridge: ${BRIDGE}\nIPv4: ${IP_CONFIG#ip=}\nSSH keys: ${SSH_ACCESS}\nMCP transport: streamable HTTP on port ${MCP_PORT}\nAllowed Host values: ${MCP_ALLOWED_HOSTS}\nGrafana: ${GRAFANA_URL}\nWrite tools: ${WRITE_SUMMARY}\n\nThe MCP listener uses HTTP. Put it behind HTTPS or keep it on a trusted private network." \
  24 78 || cancel

case "$(uname -m)" in
  x86_64) MCP_ASSET="linux.x64.grafana.tar.gz" ;;
  aarch64 | arm64) MCP_ASSET="linux.arm64.grafana.tar.gz" ;;
  *)
    echo "Unsupported Proxmox host architecture: $(uname -m). Grafana MCP publishes x64 and arm64 Linux binaries." >&2
    exit 1
    ;;
esac

RELEASE_JSON=$(curl -fsSL --retry 3 --connect-timeout 10 \
  https://api.github.com/repos/grafana/mcp-grafana/releases/latest)
RELEASE_FIELDS=$(printf '%s' "$RELEASE_JSON" | python3 -c '
import json
import re
import sys
from urllib.parse import urlparse

asset_name = sys.argv[1]
release = json.load(sys.stdin)
tag = release.get("tag_name", "")
if release.get("draft") or release.get("prerelease") or not re.fullmatch(r"v[0-9][A-Za-z0-9.+-]*", tag):
    raise SystemExit("GitHub did not return a stable Grafana MCP release")
asset = next((item for item in release.get("assets", []) if item.get("name") == asset_name), None)
if asset is None:
    raise SystemExit(f"Release {tag} has no {asset_name} asset")
url = asset.get("browser_download_url", "")
parsed = urlparse(url)
expected_path = f"/grafana/mcp-grafana/releases/download/{tag}/{asset_name}"
if parsed.scheme != "https" or parsed.netloc != "github.com" or parsed.path != expected_path:
    raise SystemExit("Release asset URL did not match the official Grafana MCP release path")
digest = asset.get("digest", "")
if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest):
    raise SystemExit("GitHub release metadata did not include a valid SHA-256 digest")
print(f"{tag}\t{url}\t{digest[7:]}")
' "$MCP_ASSET")
IFS=$'\t' read -r MCP_VERSION MCP_DOWNLOAD_URL MCP_SHA256 <<< "$RELEASE_FIELDS"
if [[ -z "$MCP_VERSION" || -z "$MCP_DOWNLOAD_URL" || ! "$MCP_SHA256" =~ ^[a-fA-F0-9]{64}$ ]]; then
  echo "Could not resolve a verified Grafana MCP release asset." >&2
  exit 1
fi

TMP_DIR=$(mktemp -d)
STAGED_IN_CONTAINER="no"
cleanup() {
  local exit_status=$?

  if [[ "$STAGED_IN_CONTAINER" == "yes" ]] && ! pct exec "$CTID" -- \
    rm -f /root/mcp-grafana-binary /root/grafana-token /root/mcp-grafana.env /root/mcp-grafana-setup.sh >/dev/null 2>&1; then
    echo "Warning: could not remove staged files from LXC ${CTID}; check its /root directory." >&2
  fi
  rm -rf -- "$TMP_DIR"
  return "$exit_status"
}
trap cleanup EXIT
MCP_ARCHIVE="${TMP_DIR}/${MCP_ASSET}"
MCP_EXTRACT_DIR="${TMP_DIR}/extract"
mkdir -p "$MCP_EXTRACT_DIR"
echo "Downloading Grafana MCP ${MCP_VERSION} for $(uname -m)..."
curl -fsSL --retry 3 --connect-timeout 10 --max-time 300 "$MCP_DOWNLOAD_URL" -o "$MCP_ARCHIVE"
if ! printf '%s  %s\n' "$MCP_SHA256" "$MCP_ARCHIVE" | sha256sum --check --status; then
  echo "Grafana MCP release checksum verification failed." >&2
  exit 1
fi
tar -xzf "$MCP_ARCHIVE" -C "$MCP_EXTRACT_DIR"
MCP_BINARY=$(find "$MCP_EXTRACT_DIR" -type f -name mcp-grafana -print -quit)
if [[ -z "$MCP_BINARY" ]]; then
  echo "The verified release archive did not contain the mcp-grafana binary." >&2
  exit 1
fi

if ! pveam list "$TEMPLATE_STORAGE" | awk -v template="$TEMPLATE" '{ name=$1; sub(/^.*\//, "", name); if (name == template) found=1 } END { exit !found }'; then
  echo "Downloading ${TEMPLATE} to ${TEMPLATE_STORAGE}..."
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi

HOST_UMASK=$(umask)
umask 077
GRAFANA_TOKEN_FILE="${TMP_DIR}/grafana-token"
MCP_ENV_FILE="${TMP_DIR}/mcp-grafana.env"
SETUP_SCRIPT="${TMP_DIR}/mcp-grafana-setup.sh"
MCP_SERVER_TOKEN=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
if [[ ! "$MCP_SERVER_TOKEN" =~ ^[a-f0-9]{64}$ ]]; then
  echo "Could not generate an MCP client authentication token." >&2
  exit 1
fi
printf '%s' "$GRAFANA_TOKEN" > "$GRAFANA_TOKEN_FILE"
unset GRAFANA_TOKEN
{
  printf 'GRAFANA_URL="%s"\n' "$GRAFANA_URL"
  printf 'GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE=/etc/mcp-grafana/grafana-token\n'
  printf 'MCP_GRAFANA_SERVER_TOKEN=%s\n' "$MCP_SERVER_TOKEN"
} > "$MCP_ENV_FILE"
chmod 0600 "$GRAFANA_TOKEN_FILE" "$MCP_ENV_FILE"
umask "$HOST_UMASK"

cat > "$SETUP_SCRIPT" <<'LXC_SETUP'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

cleanup_staged_secrets() {
  rm -f -- /root/mcp-grafana-binary /root/grafana-token /root/mcp-grafana.env /root/mcp-grafana-setup.sh
}
trap cleanup_staged_secrets EXIT

apt-get update
apt-get install -y ca-certificates
getent group mcp-grafana >/dev/null || groupadd --system mcp-grafana
id -u mcp-grafana >/dev/null 2>&1 || useradd --system --gid mcp-grafana --home-dir /var/lib/mcp-grafana --create-home --shell /usr/sbin/nologin mcp-grafana
install -d -o root -g mcp-grafana -m 0750 /etc/mcp-grafana
install -d -o mcp-grafana -g mcp-grafana -m 0750 /var/lib/mcp-grafana
install -o mcp-grafana -g mcp-grafana -m 0400 /root/grafana-token /etc/mcp-grafana/grafana-token
install -o root -g root -m 0600 /root/mcp-grafana.env /etc/mcp-grafana/mcp-grafana.env
install -o root -g root -m 0755 /root/mcp-grafana-binary /usr/local/bin/mcp-grafana

if [[ "$ENABLE_WRITE" == "yes" ]]; then
  write_flag=""
else
  write_flag="--disable-write"
fi

cat > /etc/systemd/system/mcp-grafana.service <<UNIT
[Unit]
Description=Grafana MCP server
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=mcp-grafana
Group=mcp-grafana
WorkingDirectory=/var/lib/mcp-grafana
Environment=HOME=/var/lib/mcp-grafana
EnvironmentFile=/etc/mcp-grafana/mcp-grafana.env
ExecStart=/usr/local/bin/mcp-grafana --transport streamable-http --address=0.0.0.0:${MCP_PORT} --allowed-hosts=${MCP_ALLOWED_HOSTS},localhost:${MCP_PORT},127.0.0.1:${MCP_PORT},[::1]:${MCP_PORT} ${write_flag}
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ReadWritePaths=/var/lib/mcp-grafana

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now mcp-grafana.service
systemctl is-active --quiet mcp-grafana.service
LXC_SETUP

net_config="name=eth0,bridge=${BRIDGE},${IP_CONFIG}"
create_args=(
  --hostname "$CT_HOSTNAME"
  --cores "$CORES"
  --memory "$MEMORY_MB"
  --swap "$SWAP_MB"
  --rootfs "${STORAGE}:${DISK_GB}"
  --net0 "$net_config"
  --unprivileged 1
  --onboot 1
  --description "Grafana MCP server"
)
if [[ -n "$DNS_SERVER" ]]; then
  create_args+=(--nameserver "$DNS_SERVER")
fi
if [[ -n "$SSH_PUBLIC_KEYS_FILE" ]]; then
  create_args+=(--ssh-public-keys "$SSH_PUBLIC_KEYS_FILE")
fi

echo "Creating LXC ${CTID}..."
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" "${create_args[@]}"
pct start "$CTID"

ready=0
for _ in {1..60}; do
  if pct exec "$CTID" -- test -e /etc/debian_version >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
if (( ready == 0 )); then
  echo "Container ${CTID} did not become ready. It was created and left intact for troubleshooting." >&2
  exit 1
fi

STAGED_IN_CONTAINER="yes"
pct push "$CTID" "$MCP_BINARY" /root/mcp-grafana-binary
pct push "$CTID" "$GRAFANA_TOKEN_FILE" /root/grafana-token
pct push "$CTID" "$MCP_ENV_FILE" /root/mcp-grafana.env
pct push "$CTID" "$SETUP_SCRIPT" /root/mcp-grafana-setup.sh
pct exec "$CTID" -- env \
  MCP_PORT="$MCP_PORT" \
  MCP_ALLOWED_HOSTS="$MCP_ALLOWED_HOSTS" \
  ENABLE_WRITE="$ENABLE_WRITE" \
  bash /root/mcp-grafana-setup.sh
STAGED_IN_CONTAINER="no"

echo
echo "Grafana MCP ${MCP_VERSION} is running in LXC ${CTID}."
echo "MCP endpoint path: /mcp (streamable HTTP, listener port ${MCP_PORT})"
echo "Allowed Host values: ${MCP_ALLOWED_HOSTS}"
echo "Write tools: ${WRITE_SUMMARY}"
echo "MCP client authentication header:"
echo "Authorization: Bearer ${MCP_SERVER_TOKEN}"
echo
echo "Store the bearer token securely. The Grafana service-account token is root-protected in the container."
echo "Use HTTPS through a trusted reverse proxy, or keep this HTTP listener on a trusted private network."
echo "Container address: pct exec ${CTID} -- hostname -I"
echo "Service status: pct exec ${CTID} -- systemctl status mcp-grafana"
