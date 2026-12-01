#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config.env}"

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

HOST_NAME="${HOST_NAME:-pve-node-01}"
CT_ID="${CT_ID:?Set CT_ID in config.env (target NGINX LXC container ID)}"
TMP_FILE="${TMP_FILE:-/tmp/rex-proxmox.json}"
DEST_FILE="${DEST_FILE:-/var/www/pi-dashboard/rex-proxmox.json}"
NOW=$(date +%T)

# 1. Host CPU % (0.5s sample over /proc/stat)
read -r _ u1 n1 s1 i1 io1 irq1 sirq1 _ < /proc/stat
sleep 0.5
read -r _ u2 n2 s2 i2 io2 irq2 sirq2 _ < /proc/stat
idle1=$((i1 + io1))
idle2=$((i2 + io2))
non1=$((u1 + n1 + s1 + irq1 + sirq1))
non2=$((u2 + n2 + s2 + irq2 + sirq2))
total1=$((idle1 + non1))
total2=$((idle2 + non2))
diff_total=$((total2 - total1))
diff_idle=$((idle2 - idle1))
if [ "$diff_total" -gt 0 ]; then
  CPU_PCT=$(awk -v t="$diff_total" -v i="$diff_idle" 'BEGIN { printf "%.1f", ((t - i) / t) * 100 }')
else
  CPU_PCT="0.0"
fi

# 2. Host RAM % from /proc/meminfo
RAM_PCT=$(awk '
  /^MemTotal:/ { total = $2 }
  /^MemAvailable:/ { avail = $2 }
  END {
    if (total > 0 && avail >= 0) printf "%.1f", ((total - avail) / total) * 100;
    else print "0.0";
  }
' /proc/meminfo)

# Helper: pull unique bridge names (e.g. vmbr0,vmbr1) from a guest config
get_bridges() {
  local cfg="$1"
  echo "$cfg" | grep -oE 'bridge=[A-Za-z0-9_.-]+' | cut -d= -f2 | paste -sd ',' - || true
}

# Helper: compute "cpu_pct ram_pct" from Proxmox status key=value lines
calc_metrics_from_kv() {
  local kv="$1"
  awk -F': ' '
    $1 == "cpu"    { cpu = $2 + 0 }
    $1 == "mem"    { mem = $2 + 0 }
    $1 == "maxmem" { maxmem = $2 + 0 }
    END {
      cpu_pct = (cpu > 0) ? (cpu * 100) : 0;
      ram_pct = (maxmem > 0 && mem > 0) ? ((mem / maxmem) * 100) : 0;
      printf "%.1f %.1f\n", cpu_pct, ram_pct;
    }
  ' <<< "$kv"
}

get_vm_metrics() {
  local vmid="$1"
  local status="$2"
  if [[ "$status" != "running" ]]; then
    echo "0.0 0.0"
    return
  fi

  local kv=""
  if command -v pvesh >/dev/null 2>&1; then
    kv=$(pvesh get "/nodes/localhost/qemu/$vmid/status/current" --output-format yaml 2>/dev/null || true)
  fi
  if [[ -z "$kv" ]]; then
    kv=$(qm status "$vmid" --verbose 2>/dev/null || true)
  fi

  local out
  out=$(calc_metrics_from_kv "$kv" || true)
  [[ -n "$out" ]] && echo "$out" || echo "0.0 0.0"
}

get_lxc_metrics() {
  local vmid="$1"
  local status="$2"
  if [[ "$status" != "running" ]]; then
    echo "0.0 0.0"
    return
  fi

  local kv=""
  if command -v pvesh >/dev/null 2>&1; then
    kv=$(pvesh get "/nodes/localhost/lxc/$vmid/status/current" --output-format yaml 2>/dev/null || true)
  fi
  if [[ -z "$kv" ]]; then
    kv=$(pct status "$vmid" --verbose 2>/dev/null || true)
  fi

  local out
  out=$(calc_metrics_from_kv "$kv" || true)
  [[ -n "$out" ]] && echo "$out" || echo "0.0 0.0"
}

# Helper: optional fallback IP map loaded from config.env (e.g. VM_FALLBACK_IPS="101=192.168.1.10")
get_vm_ip() {
  local vmid="$1"
  local entry
  for entry in ${VM_FALLBACK_IPS:-}; do
    if [[ "${entry%%=*}" == "$vmid" ]]; then
      echo "${entry#*=}"
      return
    fi
  done
  echo ""
}

# Helper: try QEMU guest agent first for running VMs, then fall back to get_vm_ip
resolve_vm_ip() {
  local vmid="$1"
  local status="$2"
  local agent_ip=""

  if [[ "$status" == "running" ]]; then
    agent_ip=$(qm guest cmd "$vmid" network-get-interfaces 2>/dev/null \
      | grep -oE '"ip-address": *"[^"]+"' \
      | cut -d'"' -f4 \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
      | grep -vE '^127\.' \
      | head -n1 || true)
  fi

  if [[ -n "$agent_ip" ]]; then
    echo "$agent_ip"
  else
    get_vm_ip "$vmid"
  fi
}

items=()

# 3. Collect VMs
while read -r vmid name status mem bootdisk pid; do
  [[ "$vmid" == "VMID" || -z "$vmid" ]] && continue
  cfg=$(qm config "$vmid" 2>/dev/null || true)
  bridges=$(get_bridges "$cfg")
  ip=$(resolve_vm_ip "$vmid" "$status")
  read -r g_cpu g_ram <<< "$(get_vm_metrics "$vmid" "$status")"

  items+=("  {\"id\": $vmid, \"name\": \"$name\", \"type\": \"vm\", \"status\": \"$status\", \"bridges\": \"$bridges\", \"ip\": \"$ip\", \"cpu_pct\": \"$g_cpu\", \"ram_pct\": \"$g_ram\"}")
done < <(qm list)

# 4. Collect LXC containers
while read -r line; do
  vmid=$(awk '{print $1}' <<< "$line")
  [[ "$vmid" == "VMID" || -z "$vmid" ]] && continue
  status=$(awk '{print $2}' <<< "$line")
  name=$(awk '{print $NF}' <<< "$line")

  cfg=$(pct config "$vmid" 2>/dev/null || true)
  bridges=$(get_bridges "$cfg")
  ip=""

  if [[ "$status" == "running" ]]; then
    ip=$(pct exec "$vmid" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
  fi

  # Fallback to configured static IP in LXC config (e.g. ip=192.168.1.50/24)
  if [[ -z "$ip" ]]; then
    ip=$(echo "$cfg" | grep -oE 'ip=[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | cut -d= -f2 || true)
  fi

  read -r g_cpu g_ram <<< "$(get_lxc_metrics "$vmid" "$status")"

  items+=("  {\"id\": $vmid, \"name\": \"$name\", \"type\": \"lxc\", \"status\": \"$status\", \"bridges\": \"$bridges\", \"ip\": \"$ip\", \"cpu_pct\": \"$g_cpu\", \"ram_pct\": \"$g_ram\"}")
done < <(pct list)

# Join items with commas cleanly
IFS=$',\n'
GUESTS_BLOCK="${items[*]}"
unset IFS

cat <<JSON > "$TMP_FILE"
{
  "host": "$HOST_NAME",
  "updated": "$NOW",
  "cpu_pct": "$CPU_PCT",
  "ram_pct": "$RAM_PCT",
  "guests": [
$GUESTS_BLOCK
  ]
}
JSON

pct push "$CT_ID" "$TMP_FILE" "$DEST_FILE" --perms 0644
rm -f "$TMP_FILE"
