#!/bin/sh
set -eu

TAILSCALE_STATE_DIR="/var/lib/tailscale"
TAILSCALE_SOCKET="/var/run/tailscale/tailscaled.sock"

: "${FLY_REGION:?FLY_REGION is not set}"
REGION_UPPER=$(printf '%s' "${FLY_REGION}" | tr '[:lower:]' '[:upper:]')
case "${REGION_UPPER}" in
  [A-Z][A-Z][A-Z]) ;;
  *) echo "Invalid FLY_REGION: ${FLY_REGION}" >&2; exit 1 ;;
esac
AUTHKEY_VAR="TAILSCALE_AUTHKEY_${REGION_UPPER}"
eval "TAILSCALE_AUTHKEY=\${${AUTHKEY_VAR}:-}"
: "${TAILSCALE_AUTHKEY:?Missing ${AUTHKEY_VAR} secret for region ${FLY_REGION}}"

TS_HOSTNAME="${TS_HOSTNAME:-fly-${FLY_REGION}-$(date -u +%Y%m%d-%H%M%S)}"

mkdir -p "${TAILSCALE_STATE_DIR}" /var/run/tailscale

sysctl -w net.ipv4.ip_forward=1
sysctl -w net.ipv6.conf.all.forwarding=1

/app/tailscaled \
  --state=mem: \
  --socket="${TAILSCALE_SOCKET}" &
tailscaled_pid=$!

cleanup() {
  if kill -0 "${tailscaled_pid}" 2>/dev/null; then
    kill -TERM "${tailscaled_pid}"
  fi
  wait "${tailscaled_pid}" || true
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

attempt=0
until [ -S "${TAILSCALE_SOCKET}" ]; do
  if ! kill -0 "${tailscaled_pid}" 2>/dev/null; then
    echo "tailscaled exited before its control socket became ready" >&2
    exit 1
  fi

  attempt=$((attempt + 1))
  if [ "${attempt}" -ge 30 ]; then
    echo "Timed out waiting for tailscaled to become ready" >&2
    exit 1
  fi
  sleep 1
done

/app/tailscale --socket="${TAILSCALE_SOCKET}" up \
  --auth-key="${TAILSCALE_AUTHKEY}" \
  --hostname="${TS_HOSTNAME}" \
  --advertise-exit-node \
  --accept-dns=false

wait "${tailscaled_pid}"
