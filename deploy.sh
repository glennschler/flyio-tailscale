#!/usr/bin/env bash
set -euo pipefail

# Optional arg 1: override which region is kept stopped as the cold standby backup (defaults to Region 3)
STOP_REGION_ARG="${1:-}"
NEW_APP=false
APP=""
R1=""
R2=""
R3=""

is_allowed_region() {
  case "$1" in
    fra|iad|lhr|nrt|sin|sjc) return 0 ;;
    *) return 1 ;;
  esac
}

prompt_app_prefix() {
  local raw=""
  local prefix=""
  while true; do
    read -r -p "Enter Fly.io app name prefix: " raw
    prefix=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    while [ "${prefix%-}" != "$prefix" ]; do
      prefix="${prefix%-}"
    done
    if [ -z "$prefix" ]; then
      echo "Error: App name prefix cannot be empty." >&2
      continue
    fi
    case "$prefix" in
      -*|*[!a-z0-9-]*)
        echo "Error: App name prefix must contain only lowercase letters, numbers, and hyphens, and start with a letter or number." >&2
        continue
        ;;
    esac
    # Fly.io app names follow DNS label rules (max 63 chars); "-YYYYMMDD-HHMMSS" is 16 chars
    if [ "${#prefix}" -gt 47 ]; then
      echo "Error: App name prefix must be 47 characters or fewer (16 characters are reserved for -YYYYMMDD-HHMMSS)." >&2
      continue
    fi
    printf '%s' "$prefix"
    return 0
  done
}

prompt_region() {
  local label="$1"
  local val=""
  while true; do
    read -r -p "$label: " val
    val=$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    if [ -n "$val" ] && is_allowed_region "$val"; then
      printf '%s' "$val"
      return 0
    fi
    echo "Invalid region. Enter one of: fra, iad, lhr, nrt, sin, sjc." >&2
  done
}

set_fly_toml_value() {
  local app_name="$1"
  local primary_region="$2"
  if [ -f fly.toml ]; then
    if grep -qE '^[[:space:]]*app[[:space:]]*=' fly.toml; then
      sed -i.bak -E "/^[[:space:]]*app[[:space:]]*=/d" fly.toml && rm -f fly.toml.bak
    fi
    sed -i.bak -e "1i\\
app = \"$app_name\"
" fly.toml && rm -f fly.toml.bak
    if grep -qE '^[[:space:]]*primary_region[[:space:]]*=' fly.toml; then
      sed -i.bak -E "s/^[[:space:]]*primary_region[[:space:]]*=.*/primary_region = '$primary_region'/" fly.toml && rm -f fly.toml.bak
    else
      sed -i.bak -e "2i\\
primary_region = '$primary_region'
" fly.toml && rm -f fly.toml.bak
    fi
  else
    printf 'app = "%s"\nprimary_region = '\''%s'\''\n' "$app_name" "$primary_region" > fly.toml
  fi
}

APP_PREFIX=$(prompt_app_prefix)
TIMESTAMP=$(date -u +%Y%m%d-%H%M%S)
APP="${APP_PREFIX}-${TIMESTAMP}"
echo "App name for this deploy: $APP"

echo ""
echo "Available Fly.io regions:"
echo "  fra  Frankfurt, Germany"
echo "  iad  Ashburn, Virginia (US)"
echo "  lhr  London, United Kingdom"
echo "  nrt  Tokyo, Japan"
echo "  sin  Singapore, Singapore"
echo "  sjc  San Jose, California (US)"
echo ""
echo "Choose 3 distinct regions (no defaults):"
echo "  - Region 1 & Region 2 run continuously as active exit nodes."
echo "  - Region 3 is the cold standby backup (kept stopped with restart=no)."
echo ""

while true; do
  R1=$(prompt_region "Region 1 (primary, active)")
  R2=$(prompt_region "Region 2 (active)")
  R3=$(prompt_region "Region 3 (cold standby backup, kept stopped)")
  if [ "$R1" != "$R2" ] && [ "$R1" != "$R3" ] && [ "$R2" != "$R3" ]; then
    break
  fi
  echo "Error: All 3 regions must be distinct. Please try again." >&2
done
echo ""

if fly apps list --json | jq -e --arg app "$APP" 'any(.[]; .Name == $app)' >/dev/null 2>&1; then
  echo "Fly.io app '$APP' already exists; skipping creation."
else
  echo "Creating Fly.io app '$APP'..."
  fly apps create "$APP"
  NEW_APP=true
fi

# Prompt for each region's Tailscale auth key (hidden input, Enter to skip)
SECRET_ARGS=()
for REGION in "$R1" "$R2" "$R3"; do
  REGION_UPPER=$(printf '%s' "$REGION" | tr '[:lower:]' '[:upper:]')
  VAR_NAME="TAILSCALE_AUTHKEY_${REGION_UPPER}"
  read -r -s -p "Enter ${VAR_NAME} for ${APP} (press Enter to skip): " KEY_VAL
  echo
  if [ -n "$KEY_VAL" ]; then
    SECRET_ARGS+=("${VAR_NAME}=${KEY_VAL}")
  fi
done

if [ "${#SECRET_ARGS[@]}" -gt 0 ]; then
  echo "Staging Tailscale auth key secret(s) on ${APP}..."
  fly secrets set "${SECRET_ARGS[@]}" --stage -a "$APP"
else
  echo "Skipping Tailscale auth key secret setup."
fi

# Save app = "$APP" and primary_region = '$R1' in fly.toml (portable across macOS BSD sed and GNU sed)
set_fly_toml_value "$APP" "$R1"

if [ "$NEW_APP" = "true" ]; then
  echo "Deploying primary region '$R1' for '$APP'..."
  fly deploy --ha=false -a "$APP"
else
  echo "Deploying '$APP'..."
  fly deploy -a "$APP"
fi

PRIMARY_MACHINE_ID=$(fly machines list -a "$APP" --json | jq -r --arg region "$R1" '[.[] | select(.region == $region)][0].id // empty')
if [ -z "$PRIMARY_MACHINE_ID" ]; then
  echo "Error: No machine found in primary region '$R1' to clone." >&2
  exit 1
fi

for REGION in "$R2" "$R3"; do
  EXISTING_ID=$(fly machines list -a "$APP" --json | jq -r --arg region "$REGION" '[.[] | select(.region == $region)][0].id // empty')
  if [ -z "$EXISTING_ID" ]; then
    echo "Cloning machine $PRIMARY_MACHINE_ID into region '$REGION'..."
    fly machine clone "$PRIMARY_MACHINE_ID" --region "$REGION" -a "$APP"
  else
    echo "Machine $EXISTING_ID already exists in region '$REGION'; skipping clone."
  fi
done

STOP_REGION="${STOP_REGION_ARG:-$R3}"
MACHINE_ID=$(fly machines list -a "$APP" --json | jq -r --arg region "$STOP_REGION" '[.[] | select(.region == $region)][0].id // empty')

if [ -n "$MACHINE_ID" ]; then
  echo "Setting restart=no and stopping cold standby backup $STOP_REGION ($MACHINE_ID)..."
  fly m update "$MACHINE_ID" --restart no -a "$APP" --yes
  fly m stop "$MACHINE_ID" -a "$APP"
else
  echo "No machine found in region '$STOP_REGION' for app '$APP'."
fi

confirm_yes_no() {
  local prompt="$1"
  local reply=""
  read -r -p "$prompt [y/N]: " reply
  case "$reply" in
    [yY]|[yY][eE][sS]) return 0 ;;
    *) return 1 ;;
  esac
}

get_tomorrow_utc_date() {
  local tomorrow_epoch=$(( $(date -u +%s) + 86400 ))
  if date -u -r "$tomorrow_epoch" +%Y-%m-%d >/dev/null 2>&1; then
    date -u -r "$tomorrow_epoch" +%Y-%m-%d
  else
    date -u -d "@$tomorrow_epoch" +%Y-%m-%d
  fi
}

print_manual_github_instructions() {
  local first_update_date=""
  first_update_date=$(get_tomorrow_utc_date)
  echo ""
  echo "Create a deploy token for GitHub Actions:"
  echo "  fly tokens create deploy -a $APP"
  echo ""
  echo "Save in GitHub Settings → Secrets and variables → Actions:"
  echo "  Secret:   FLY_API_TOKEN"
  echo "  Variable: FLY_REGIONS=$R1,$R2,$R3"
  echo "  Variable: FLY_FIRST_UPDATE_DATE=$first_update_date  (starts 21-day rotation tomorrow UTC)"
  echo "  Variable: FLY_APP_NAME=$APP  (optional if keeping 'app =' out of fly.toml)"
}

set_gh_variable() {
  local repo="$1"
  local name="$2"
  local new_val="$3"
  local existing_vars_json="$4"
  local exists=""
  local current_val=""

  exists=$(printf '%s' "$existing_vars_json" | jq -r --arg n "$name" 'any(.[]; .name == $n)')
  if [ "$exists" = "true" ]; then
    current_val=$(printf '%s' "$existing_vars_json" | jq -r --arg n "$name" '(.[] | select(.name == $n) | .value) // ""')
    if [ "$current_val" = "$new_val" ]; then
      echo "Variable '$name' on '$repo' is already '$new_val'; skipping."
      return 0
    fi
    echo "Warning: Variable '$name' already exists on '$repo' (current: '$current_val', new: '$new_val')."
    if ! confirm_yes_no "Overwrite variable '$name' with '$new_val'?"; then
      echo "Skipping variable '$name'."
      return 0
    fi
  fi

  if gh variable set "$name" --body "$new_val" -R "$repo"; then
    echo "Saved GitHub Actions variable '$name=$new_val' on '$repo'."
  else
    echo "Warning: Failed to set variable '$name' on '$repo'." >&2
  fi
}

configure_github_actions() {
  if ! command -v gh >/dev/null 2>&1; then
    echo "GitHub CLI ('gh') not found; skipping automatic GitHub Actions setup."
    print_manual_github_instructions
    return 0
  fi

  if ! gh auth status >/dev/null 2>&1; then
    echo "GitHub CLI ('gh') is not authenticated (run 'gh auth login'); skipping automatic GitHub Actions setup."
    print_manual_github_instructions
    return 0
  fi

  local gh_repo=""
  gh_repo=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null || true)
  if [ -z "$gh_repo" ]; then
    echo "Could not detect a GitHub repository for this directory; skipping automatic GitHub Actions setup."
    print_manual_github_instructions
    return 0
  fi

  echo ""
  echo "Detected GitHub repository: $gh_repo"
  if ! confirm_yes_no "Configure GitHub Actions secret & variables on '$gh_repo'?"; then
    echo "Skipping GitHub Actions configuration."
    print_manual_github_instructions
    return 0
  fi

  local existing_secrets_json=""
  if existing_secrets_json=$(gh secret list -a actions --json name -R "$gh_repo" 2>/dev/null); then
    local token_exists=""
    local should_set_token=true
    token_exists=$(printf '%s' "$existing_secrets_json" | jq -r 'any(.[]; .name == "FLY_API_TOKEN")')
    if [ "$token_exists" = "true" ]; then
      echo "Warning: Secret 'FLY_API_TOKEN' already exists on '$gh_repo' (it may belong to a previous app)."
      if ! confirm_yes_no "Overwrite secret 'FLY_API_TOKEN' with a new deploy token for '$APP'?"; then
        echo "Skipping secret 'FLY_API_TOKEN'."
        should_set_token=false
      fi
    fi

    if [ "$should_set_token" = "true" ]; then
      local fly_token=""
      if fly_token=$(fly tokens create deploy -a "$APP") && [ -n "$fly_token" ]; then
        if printf '%s' "$fly_token" | gh secret set FLY_API_TOKEN -a actions -R "$gh_repo"; then
          echo "Saved GitHub Actions secret 'FLY_API_TOKEN' on '$gh_repo'."
        else
          echo "Warning: Failed to save secret 'FLY_API_TOKEN' on '$gh_repo'." >&2
        fi
      else
        echo "Warning: Failed to create deploy token for '$APP'; 'FLY_API_TOKEN' was not modified." >&2
      fi
      unset fly_token
    fi
  else
    echo "Warning: Could not list Actions secrets on '$gh_repo'; skipping 'FLY_API_TOKEN'." >&2
    echo "  Manual command: fly tokens create deploy -a $APP | gh secret set FLY_API_TOKEN -a actions -R $gh_repo"
  fi

  local first_update_date=""
  first_update_date=$(get_tomorrow_utc_date)
  local existing_vars_json=""
  if existing_vars_json=$(gh variable list --json name,value -R "$gh_repo" 2>/dev/null); then
    set_gh_variable "$gh_repo" "FLY_REGIONS" "$R1,$R2,$R3" "$existing_vars_json"
    set_gh_variable "$gh_repo" "FLY_FIRST_UPDATE_DATE" "$first_update_date" "$existing_vars_json"
    set_gh_variable "$gh_repo" "FLY_APP_NAME" "$APP" "$existing_vars_json"
  else
    echo "Warning: Could not list Actions variables on '$gh_repo'; skipping GitHub Actions variables." >&2
    echo "  Manual commands:"
    echo "    gh variable set FLY_REGIONS --body \"$R1,$R2,$R3\" -R $gh_repo"
    echo "    gh variable set FLY_FIRST_UPDATE_DATE --body \"$first_update_date\" -R $gh_repo"
    echo "    gh variable set FLY_APP_NAME --body \"$APP\" -R $gh_repo"
  fi
}

if [ "$NEW_APP" = "true" ]; then
  echo ""
  echo "================================================================"
  echo "New Fly.io app '$APP' created and deployed!"
  echo "  Active regions:        $R1, $R2"
  echo "  Cold standby backup:   $R3 (stopped, restart=no)"
  configure_github_actions
  echo "================================================================"
fi
