#!/usr/bin/env bash
# Reproducible single-stream TTFB & throughput benchmark for HTTP/SOCKS5 proxies.
# Usage:
#   bash scripts/benchmark.sh [proxy_url] [bytes]
# Example:
#   bash scripts/benchmark.sh http://127.0.0.1:7890 10000000

set -euo pipefail

PROXY_URL="${1:-}"
BYTES="${2:-10000000}"
MAX_TIME="${3:-15}"
TEST_URL="https://speed.cloudflare.com/__down?bytes=${BYTES}"

CURL_ARGS=(-sS -o /dev/null --max-time "${MAX_TIME}")
if [[ -n "${PROXY_URL}" ]]; then
  CURL_ARGS+=(-x "${PROXY_URL}")
  echo "Benchmarking via proxy: ${PROXY_URL} (${BYTES} bytes, timeout ${MAX_TIME}s)"
else
  echo "Benchmarking via system/TUN default route (${BYTES} bytes, timeout ${MAX_TIME}s)"
fi

OUT=$(curl "${CURL_ARGS[@]}" \
  -w "http=%{http_code} ttfb=%{time_starttransfer}s total=%{time_total}s size=%{size_download}B speed_bps=%{speed_download}" \
  "${TEST_URL}" || true)

echo "Raw: ${OUT}"
python3 - <<PYEOF
out = """${OUT}"""
parts = dict(item.split("=", 1) for item in out.split() if "=" in item)
spd = float(parts.get("speed_bps", 0))
print(f"Summary: HTTP={parts.get('http')} | TTFB={parts.get('ttfb')} | Throughput={spd/1024/1024:.2f} MB/s ({spd*8/1e6:.2f} Mbps)")
PYEOF
