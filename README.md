# flyio-tailscale

Deploy Tailscale exit nodes on Fly.io across three regions (`fra`, `lhr`, and `iad`, with `iad` kept stopped as a warm standby) with automated staggered 21-day image updates via GitHub Actions.

`fly.toml` intentionally omits `app =` so this repository can be used as a reusable template.

## Prerequisites

- [Fly.io CLI (`flyctl`)](https://fly.io/docs/hands-on/install-flyctl/) installed and authenticated (`fly auth login`)
- `jq` installed (`brew install jq` on macOS or `sudo apt install jq` on Ubuntu)
- Three Tailscale auth keys (`tskey-auth-...`) — one for each region (`fra`, `lhr`, and `iad`)

> Because `start.sh` uses `--state=mem:`, use **ephemeral/reusable** tailscale auth keys (or ensure each region's key stays valid across restarts/rebuilds).

## Quick Start (New App + 3 Region Machines)

### 1. Clone the repository

```bash
git clone <your-repo-url>
cd <repo-folder>
```

### 2. Create the Fly.io app and stage the region secrets

Pick a globally unique Fly.io app name (replace `<APP>` below):

```bash
fly apps create <APP>

fly secrets set --stage -a <APP> \
  TAILSCALE_AUTHKEY_FRA="tskey-auth-..." \
  TAILSCALE_AUTHKEY_LHR="tskey-auth-..." \
  TAILSCALE_AUTHKEY_IAD="tskey-auth-..."
```

> `start.sh` only accepts the three region-specific secrets above (`TAILSCALE_AUTHKEY_FRA`, `TAILSCALE_AUTHKEY_LHR`, and `TAILSCALE_AUTHKEY_IAD`) and exits immediately if `FLY_REGION` is not one of `fra`, `lhr`, or `iad` or if that region's secret is missing.

### 3. Deploy the first machine (`fra`) and clone into `lhr` and `iad`

Save `app = "<APP>"` at the top of `fly.toml` (or let `./deploy.sh` prompt you and write it automatically). To deploy a single machine in the primary region (`fra`) without creating an extra HA machine:

```bash
fly deploy --ha=false -a <APP>
```

Check the machine ID created in `fra`:

```bash
fly machines list -a <APP>
```

Clone that machine into `lhr` and `iad`:

```bash
fly machine clone <FRA_MACHINE_ID> --region lhr -a <APP>
fly machine clone <FRA_MACHINE_ID> --region iad -a <APP>
```

Confirm you now have one machine in each of `fra`, `lhr`, and `iad`:

```bash
fly machines list -a <APP>
```

### 4. Set `iad` to `restart=no` and stop it

Run `./deploy.sh` to deploy updates and keep `iad` stopped with `restart=no` automatically (or pass another region name as the first argument):

```bash
./deploy.sh
```

> **Note:** If you run `./deploy.sh` on a brand-new app before Step 2, it will create the app, prompt for `TS_AUTHKEY` (press **Enter to skip** since `start.sh` uses the three `TAILSCALE_AUTHKEY_<REGION>` secrets above), write `app = "<APP>"` to `fly.toml`, deploy, and stop `iad` if present.

To stop `iad` manually instead:

```bash
fly m update <IAD_MACHINE_ID> --restart no -a <APP> --yes
fly m stop <IAD_MACHINE_ID> -a <APP>
```

### 5. Approve exit nodes in Tailscale

In the [Tailscale Admin Console](https://login.tailscale.com/admin/machines), find each node (`fly-fra-YYYYMMDD-HHMMSS`, `fly-lhr-YYYYMMDD-HHMMSS`, and `fly-iad-YYYYMMDD-HHMMSS` in UTC unless `TS_HOSTNAME` is overridden) and enable **Use as exit node** under **Edit route settings**.

*(To approve `fly-iad-...`, temporarily start it with `fly m start <IAD_MACHINE_ID> -a <APP>`, approve it, then stop it again with `./deploy.sh`.)*

## Automated Staggered 21-Day Updates (GitHub Actions)

The workflow [.github/workflows/staggered-update.yml](.github/workflows/staggered-update.yml) runs daily at `04:00 UTC` (and supports manual runs via `workflow_dispatch`). It checks the Unix epoch day modulo `21` and rebuilds/updates only one region per week so `alpine:latest` and `tailscale:stable` stay fresh without restarting all nodes at once:

| Slot (`epoch_days % 21`) | Region | Behavior |
| --- | --- | --- |
| `3` | `fra` | Rebuilds and restarts `fra` (e.g. `2026-12-27`, then every 21 days) |
| `10` | `lhr` | Rebuilds and restarts `lhr` (+7 days) |
| `17` | `iad` | Rebuilds and updates `iad` (+7 days; passes `--skip-start --restart no` when stopped) |

### Setup

1. Create a Fly.io deploy token for your app:

   ```bash
   fly tokens create deploy -a <APP>
   ```

2. Add it in **GitHub Settings → Secrets and variables → Actions → Secrets**:
   - **`FLY_API_TOKEN`** — the deploy token above (the only required secret)

3. *(Optional)* If you keep `app =` out of `fly.toml` in Git, add a repository variable under **Variables**:
   - **`FLY_APP_NAME`** — your Fly.io app name

   The staggered workflow resolves the app name in this order:
   1. `app =` in `fly.toml` (ignoring blank values and `CHANGE_ME`)
   2. Repository variable `FLY_APP_NAME`
   3. Fallback `tailscale-01`

### Notes on `fly-deploy.yml`

[.github/workflows/fly-deploy.yml](.github/workflows/fly-deploy.yml) deploys to all regions on pushes to `main` (and manual runs) using only `FLY_API_TOKEN`. It runs `flyctl deploy` without `-a`, so `app =` must be set in `fly.toml` if you use that workflow.

## Reusing as a Template

If you clone this repository for another app and want to keep `fly.toml` unpinned in Git, do not commit the `app = "<APP>"` line written by `./deploy.sh` (and set `FLY_APP_NAME` in GitHub Actions Variables instead).
