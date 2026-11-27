#!/usr/bin/env bash
# Production-ready Linux sysctl tuning for QUIC / TUIC v5 / Hysteria 2 proxy servers.
# Usage:
#   bash scripts/sysctl-quic-tuning.sh --dry-run
#   sudo bash scripts/sysctl-quic-tuning.sh --buffer-mb 64

set -euo pipefail

BUFFER_MB=64
DRY_RUN=0
CONF_PATH="/etc/sysctl.d/99-quic-proxy-tuning.conf"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --buffer-mb)
      BUFFER_MB="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--buffer-mb 32|64] [--dry-run]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

BUFFER_BYTES=$((BUFFER_MB * 1024 * 1024))

CONTENT=$(cat <<EOF
# Managed by tuic-hysteria2-deep-dive/scripts/sysctl-quic-tuning.sh
# High-BDP TCP/UDP tuning for QUIC (TUIC v5 / Hysteria 2) & BBR

net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

net.core.rmem_max = ${BUFFER_BYTES}
net.core.wmem_max = ${BUFFER_BYTES}
net.core.rmem_default = 262144
net.core.wmem_default = 262144

net.ipv4.tcp_rmem = 4096 131072 ${BUFFER_BYTES}
net.ipv4.tcp_wmem = 4096 131072 ${BUFFER_BYTES}
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
EOF
)

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "=== DRY RUN: would write to ${CONF_PATH} ==="
  echo "${CONTENT}"
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: please run as root (or with sudo), or pass --dry-run." >&2
  exit 1
fi

if [[ -f "${CONF_PATH}" ]]; then
  cp -a "${CONF_PATH}" "${CONF_PATH}.bak-$(date +%Y%m%d%H%M%S)"
fi

printf '%s\n' "${CONTENT}" > "${CONF_PATH}"
sysctl -p "${CONF_PATH}"

echo "=== Verification ==="
sysctl net.ipv4.tcp_congestion_control \
       net.core.default_qdisc \
       net.core.rmem_max \
       net.core.wmem_max \
       net.ipv4.tcp_slow_start_after_idle \
       net.ipv4.tcp_mtu_probing

echo "Done. Restart your sing-box / hysteria / tuic service so listening UDP sockets adopt the new buffer limits."
