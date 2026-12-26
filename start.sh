#!/bin/sh
set -eu

TAILSCALE_STATE_DIR="/var/lib/tailscale"
TAILSCALE_SOCKET="/var/run/tailscale/tailscaled.sock"

TAILSCALE_AUTHKEY=""
case "${FLY_REGION:-}" in
  fra) TAILSCALE_AUTHKEY="${TAILSCALE_AUTHKEY_FRA:-}" ;;
  lhr) TAILSCALE_AUTHKEY="${TAILSCALE_AUTHKEY_LHR:-}" ;;
  iad) TAILSCALE_AUTHKEY="${TAILSCALE_AUTHKEY_IAD:-}" ;;
esac
: "${TAILSCALE_AUTHKEY:?Unsupported region ${FLY_REGION:-unknown} or missing TAILSCALE_AUTHKEY_<REGION> secret (expected fra, lhr, or iad)}"

TS_HOSTNAME="${TS_HOSTNAME:-fly-${FLY_REGION:-exit}-$(date -u +%Y%m%d-%H%M%S)}"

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
