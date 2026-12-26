#!/usr/bin/env bash
set -euo pipefail

# Optional arg 1: region whose machine should be kept stopped (defaults to "iad")
STOP_REGION="${1:-iad}"
NEW_APP=false
APP=""

if [ -f fly.toml ]; then
  APP=$(grep -E '^[[:space:]]*app[[:space:]]*=' fly.toml | head -n1 | sed -E "s/.*=[[:space:]]*['\"]?([^'\"[:space:]]*).*/\1/" || true)
fi

if [ -z "$APP" ] || [ "$APP" = "CHANGE_ME" ]; then
  read -r -p "Enter Fly.io app name: " APP
  APP=$(printf '%s' "$APP" | tr -d '[:space:]')
  if [ -z "$APP" ]; then
    echo "Error: App name cannot be empty." >&2
    exit 1
  fi

  if fly apps list --json | jq -e --arg app "$APP" 'any(.[]; .Name == $app)' >/dev/null 2>&1; then
    echo "Fly.io app '$APP' already exists; skipping creation."
  else
    echo "Creating Fly.io app '$APP'..."
    fly apps create "$APP"
    NEW_APP=true
  fi

  if [ "$NEW_APP" = "true" ]; then
    read -r -s -p "Enter TS_AUTHKEY for $APP (press Enter to skip): " TS_AUTHKEY
    echo
    if [ -n "$TS_AUTHKEY" ]; then
      echo "Staging TS_AUTHKEY secret on $APP..."
      fly secrets set TS_AUTHKEY="$TS_AUTHKEY" --stage -a "$APP"
    else
      echo "Skipping TS_AUTHKEY secret setup."
    fi
  fi

  # Save app = "$APP" at line 1 of fly.toml (portable across macOS BSD sed and GNU sed)
  if [ -f fly.toml ]; then
    if grep -qE '^[[:space:]]*app[[:space:]]*=' fly.toml; then
      sed -i.bak -E "/^[[:space:]]*app[[:space:]]*=/d" fly.toml && rm -f fly.toml.bak
    fi
    sed -i.bak -e "1i\\
app = \"$APP\"
" fly.toml && rm -f fly.toml.bak
  else
    printf 'app = "%s"\n' "$APP" > fly.toml
  fi
fi

echo "Deploying $APP..."
fly deploy -a "$APP"

# Dynamically look up the machine ID for the target region
MACHINE_ID=$(fly machines list -a "$APP" --json | jq -r --arg region "$STOP_REGION" '.[] | select(.region == $region) | .id' | head -n1)

if [ -n "$MACHINE_ID" ]; then
  echo "Setting restart=no and stopping $STOP_REGION ($MACHINE_ID)..."
  fly m update "$MACHINE_ID" --restart no -a "$APP" --yes
  fly m stop "$MACHINE_ID" -a "$APP"
else
  echo "No machine found in region '$STOP_REGION' for app '$APP'."
fi

if [ "$NEW_APP" = "true" ]; then
  echo ""
  echo "================================================================"
  echo "New Fly.io app '$APP' created and deployed!"
  echo ""
  echo "Create a deploy token for GitHub Actions:"
  echo "  fly tokens create deploy -a $APP"
  echo ""
  echo "Save it in GitHub Settings → Secrets and variables → Actions:"
  echo "  Secret:   FLY_API_TOKEN"
  echo "  Variable: FLY_APP_NAME=$APP  (optional if keeping 'app =' out of fly.toml)"
  echo "================================================================"
fi
