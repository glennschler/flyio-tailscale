#!/usr/bin/env bash
set -euo pipefail

# Defaults to the app in your local fly.toml, or pass an app name as arg 1
# Defaults to keeping "iad" stopped, or pass a different region as arg 2
APP="${1:-$(grep -E '^[[:space:]]*app[[:space:]]*=' fly.toml | head -n1 | sed -E "s/.*=[[:space:]]*['\"]?([^'\"[:space:]]+).*/\1/")}"
STOP_REGION="${2:-iad}"

echo "Deploying $APP..."
fly deploy -a "$APP"

# Dynamically look up the machine ID for the target region
MACHINE_ID=$(fly machines list -a "$APP" --json | jq -r ".[] | select(.region==\"$STOP_REGION\") | .id" | head -n1)

if [ -n "$MACHINE_ID" ]; then
  echo "Setting restart=no and stopping $STOP_REGION ($MACHINE_ID)..."
  fly m update "$MACHINE_ID" --restart no -a "$APP" --yes
  fly m stop "$MACHINE_ID" -a "$APP"
else
  echo "No machine found in region '$STOP_REGION' for app '$APP'."
fi
