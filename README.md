# RUMI and Sofra deployment

This repository manages the Docker Compose stacks on the production and staging
Netcup boxes. Caddy terminates HTTPS and routes requests to the frontend, backend,
and local uploads. PostgreSQL and Redis run on each box.

The legacy RUMI stack serves [www.rumirestaurant.ch](https://www.rumirestaurant.ch).
The separate app staging stack serves [staging.fooderist.com](https://staging.fooderist.com).
The [tenant registry](tenants/registry.yml) records the host and management path
for each additional tenant.

## Operator runbooks

- [Deployment, topology and box setup](DEPLOYMENT.md#topology)
- [Release and verify an app](DEPLOYMENT.md#normal-deployment-automatic)
- [Roll back to a known-good image](DEPLOYMENT.md#rollback) or use the
  [pinned-image fallback if Actions is unavailable](DEPLOYMENT.md#emergency-manual-deploy-cissh-from-actions-unavailable)
- [Backups, restore and rehearsal coverage](DEPLOYMENT.md#backups--restore)
- [Credential rotation](docs/runbooks/rotate-secrets.md)

The infra release syncs files to `/opt/rumi/deploy` on both boxes. App releases
pull CI-built images from GHCR through their own workflows. See
[updating infrastructure files](DEPLOYMENT.md#updating-infra-files-compose--caddyfile--deploysh)
for the steps that apply Compose and Caddy changes after a sync.
