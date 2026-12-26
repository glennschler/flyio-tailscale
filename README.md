# flyio-tailscale

Deploy Tailscale exit nodes on Fly.io across three distinct regions (two active exit nodes plus a third **cold standby backup** kept stopped) with automated staggered 21-day image updates via GitHub Actions.

`fly.toml` intentionally omits `app =` and `primary_region =` so this repository works as a reusable template; `./deploy.sh` sets `primary_region` to the **first region** you choose when prompted.

## Available Regions

There are no default regions. `./deploy.sh` always prompts you to pick 3 distinct regions from:

| Region ID | Location |
| --- | --- |
| `fra` | Frankfurt, Germany |
| `iad` | Ashburn, Virginia (US) |
| `lhr` | London, United Kingdom |
| `nrt` | Tokyo, Japan |
| `sin` | Singapore, Singapore |
| `sjc` | San Jose, California (US) |

- **Region 1 (primary) & Region 2:** Run continuously as your active Tailscale exit nodes.
- **Region 3 (cold standby backup):** Provisioned and kept **stopped** with `restart=no`. Because it stays stopped, it does not serve traffic or restart on its own; you can start it manually whenever you need a failover exit node (for example, during an outage or maintenance in your active regions).

## Prerequisites

- [Fly.io CLI (`flyctl`)](https://fly.io/docs/hands-on/install-flyctl/) installed and authenticated (`fly auth login`)
- [GitHub CLI (`gh`)](https://cli.github.com/) installed and authenticated (`gh auth login`) — used to create your repo from this template and optionally configure GitHub Actions secrets/variables
- `jq` installed (`brew install jq` on macOS or `sudo apt install jq` on Ubuntu)
- Three Tailscale auth keys (`tskey-auth-...`) — one for each region you select

> Because `start.sh` uses `--state=mem:`, use **reusable/ephemeral** auth keys so nodes can re-register cleanly across restarts and rebuilds.

## Quick Start

### 1. Create a repo from the template and run `./deploy.sh`

```bash
gh repo create <new-repo-name> --template glennschler/flyio-tailscale --private --clone
cd <new-repo-name>
./deploy.sh
```

*(Use `--public` instead of `--private` if you prefer. If this repo isn't marked as a template yet, enable **Template repository** in GitHub Settings or run `gh repo edit glennschler/flyio-tailscale --template` once. This keeps your app's `origin`, secrets, variables, and `fly.toml` completely separate from the template repo.)*

`./deploy.sh` walks you through the setup:

1. **App name prefix** (always prompted) — appends a UTC datetimestamp (`<prefix>-YYYYMMDD-HHMMSS`) to form a new Fly.io app name on every deploy, and creates the app if it doesn't already exist.
2. **Three distinct regions** (always prompted, no defaults) — choose from the table above.
3. **Region-specific Tailscale auth keys** — prompts securely (Enter to skip each) and stages `TAILSCALE_AUTHKEY_<REGION>` for each selected region.
4. **Provision & deploy** — writes `app =` and `primary_region =` to `fly.toml`, deploys Region 1 (with `--ha=false` on new apps), clones a machine into Regions 2 and 3 if missing, and sets Region 3 (the cold standby backup) to `restart=no` and stops it.
5. **GitHub Actions setup (via `gh`)** — confirms the detected repository and offers to save `FLY_API_TOKEN`, `FLY_REGIONS`, `FLY_FIRST_UPDATE_DATE` (tomorrow UTC), and `FLY_APP_NAME`, prompting before overwriting any existing secret or differing variable.

Re-running `./deploy.sh` prompts for a prefix and 3 regions again, creating a new `<prefix>-YYYYMMDD-HHMMSS` app (you can also pass a specific region code as `./deploy.sh <region>` to override which region gets stopped).

### 2. Approve exit nodes in Tailscale

In the [Tailscale Admin Console](https://login.tailscale.com/admin/machines), find each node (`fly-<region>-YYYYMMDD-HHMMSS`, reusing the Fly.io app's UTC timestamp so all 3 machines match, or falling back to container boot time if the app name has no timestamp) and enable **Use as exit node** under **Edit route settings**.

*(To approve the cold standby backup node, temporarily start it with `fly m start <BACKUP_MACHINE_ID> -a <APP>`, approve it, then stop it again with `./deploy.sh`.)*

## Automated Staggered 21-Day Updates (GitHub Actions)

The workflow [.github/workflows/staggered-update.yml](.github/workflows/staggered-update.yml) runs daily at `04:00 UTC` (and supports manual runs via `workflow_dispatch`). It rebuilds/updates only one region per week on a 21-day cycle relative to `FLY_FIRST_UPDATE_DATE` (set by `./deploy.sh` to tomorrow UTC on initial setup) so `alpine:latest` and `tailscale:stable` stay fresh without restarting all nodes at once:

| Days since `FLY_FIRST_UPDATE_DATE` (`% 21`) | Region | Behavior |
| --- | --- | --- |
| `0` | Region 1 (active) | Rebuilds and restarts (starts tomorrow UTC, then every 21 days) |
| `7` | Region 2 (active) | Rebuilds and restarts (+7 days) |
| `14` | Region 3 (cold standby backup) | Rebuilds and updates (+14 days; passes `--skip-start --restart no` when stopped) |

*(If `FLY_FIRST_UPDATE_DATE` is not set, the workflow falls back to fixed `epoch_days % 21` slots `3`, `10`, and `17`.)*

### Setup

If the [GitHub CLI (`gh`)](https://cli.github.com/) is installed and authenticated (`gh auth login`), `./deploy.sh` offers to configure `FLY_API_TOKEN`, `FLY_REGIONS`, `FLY_FIRST_UPDATE_DATE`, and `FLY_APP_NAME` automatically after deploying a new app—confirming the detected repository first and prompting before overwriting any existing secret or differing variable.

To set them manually instead:

1. Create a Fly.io deploy token for your app:

   ```bash
   fly tokens create deploy -a <APP>
   ```

2. Add it in **GitHub Settings → Secrets and variables → Actions → Secrets**:
   - **`FLY_API_TOKEN`** — the deploy token above (the only required secret)

3. Add the repository variables under **Variables**:
   - **`FLY_REGIONS`** — comma-separated list of your 3 distinct regions in order `<REGION_1>,<REGION_2>,<REGION_3>` (no default; must be chosen from the table above)
   - **`FLY_FIRST_UPDATE_DATE`** *(optional, recommended)* — UTC start date (`YYYY-MM-DD`, e.g. tomorrow) for Region 1's first update; Regions 2 and 3 follow at `+7` and `+14` days

4. *(Optional)* Add under **Variables** if you keep `app =` out of `fly.toml` in Git:
   - **`FLY_APP_NAME`** — your Fly.io app name

   The staggered workflow resolves `APP_NAME` in this order:
   1. `app =` in `fly.toml` (ignoring blank values and `CHANGE_ME`)
   2. Repository variable `FLY_APP_NAME`
   3. Fallback `tailscale-01`

### Notes on `fly-deploy.yml`

[.github/workflows/fly-deploy.yml](.github/workflows/fly-deploy.yml) deploys to all regions on pushes to `main` (and manual runs) using only `FLY_API_TOKEN`. It runs `flyctl deploy` without `-a`, so `app =` must be set in `fly.toml` if you use that workflow.

## Reusing as a Template

If you clone this repository for another app and want to keep `fly.toml` unpinned in Git, do not commit the `app =` / `primary_region =` changes written by `./deploy.sh` (and set `FLY_APP_NAME` and `FLY_REGIONS` in GitHub Actions Variables instead).
