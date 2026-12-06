# Demo forwarded-header trust canary

These are opt-in Compose overlays for the staging Demo canary in [deploy #311](https://github.com/piwas-21/restaurant-app-deploy/issues/311). They change no default deployment inputs. The edge and backend keep their existing `deploy_rumi` attachments and default gateways. Only Caddy and `backend-demo` belong on the additional internal bridge. Caddy uses a reserved IPv4 address and reaches the backend through `sofra-ingress-demo-backend`, an alias scoped to that bridge. The backend still publishes no host ports.

## Preconditions

- Start with a planned staging window. Confirm the guarded backend image is deployed and reports the expected immutable revision. The strict policy must already pass its disposable framework and Compose checks.
- Select a non-overlapping IPv4 subnet after checking Docker networks and host routes. Plan a dynamic address pool that excludes Caddy's exact IPv4 address and the gateway. Use an IPv4-only Docker bridge named `sofra_ingress_demo` with `--internal`, the reviewed `--subnet` and `--ip-range`. Verify that the bridge has no pre-existing endpoints and attach only the two services in this canary. Pass the same `SOFRA_DEMO_INGRESS_CADDY_IP` to both overlay renderings. Compose 2.33.1 or later supports `gw_priority`.
- Reserve the existing deployment and Caddy lifecycle windows for the whole rehearsal. Hold competing Demo releases, tenant provision and teardown, and shared Caddy recreation. Change the selections only while those operations are held. Outside the rehearsal window the normal entry points reuse the saved Compose phases. Coordinate the real switch with [the owner of #313](https://github.com/piwas-21/restaurant-app-deploy/issues/313).
- Record the current Demo Caddy fragment, active config identity, and exact running backend and Caddy image IDs. Compare the mounted main Caddyfile to the expected on-box file before recreating Caddy so a pending main-file sync cannot enter this canary. Schedule the shared Caddy restart for staging and verify the existing public routes afterward. Confirm the effective automatic ASP.NET forwarding switch is disabled before strict activation.

## Persist the selected Compose phases

Choose these exact file lists in the staging host's local environments only when applying the corresponding rehearsal phase. Keep the existing environment entries. Set the same reserved address on the edge and in the Demo strict phase. Complete rollback before changing that address.

| Environment | Phase | `COMPOSE_FILE` |
|---|---|---|
| `/opt/rumi/deploy/.env` | Edge attached | `docker-compose.prod.yml:tenants/ingress-canary-demo/edge.yml` |
| `/opt/rumi/tenants/demo/.env` | Peer only | `docker-compose.yml:/opt/rumi/deploy/tenants/ingress-canary-demo/backend-peer.yml` |
| `/opt/rumi/tenants/demo/.env` | Strict | `docker-compose.yml:/opt/rumi/deploy/tenants/ingress-canary-demo/backend-peer.yml:/opt/rumi/deploy/tenants/ingress-canary-demo/backend-strict.yml` |

`deploy.sh` and `recreate-caddy.sh` use the same saved edge list and refuse to detach Caddy while the Demo route uses the dedicated upstream. Use `recreate-caddy.sh` for emergency Caddy recreation. The normal Demo Compose commands, including refresh and teardown, read the saved file list from the tenant directory. Keep the external bridge while either service uses it. A re-provision preserves the dedicated upstream after it has been explicitly switched and the effective Compose peer model still agrees. It refuses to recreate a strict Demo backend before the corresponding route switch, or a routed Demo backend when the saved phases no longer select both peers.

## Rehearse in this order

1. Save the Demo peer and staging edge file lists. Target only `backend-demo` from the Demo directory and use `recreate-caddy.sh` for Caddy. Keep the strict setting absent. Use the original local pinned images and leave service dependencies running. Read back the internal network, exact Caddy peer, backend alias and default routes. Confirm the old Demo route and legacy staging routes still serve normally.
2. With both peers attached and strict mode still off, use the guarded API-route command below. It changes only the Demo API upstream to `sofra-ingress-demo-backend:8080` while keeping the installed frontend selector and asset handling. Test through the real canonical host with ordinary read-only traffic. Confirm the direct Docker health check before enabling strict mode.
3. Save the Demo strict file list. Confirm the rendered environment supplies the exact reserved address and the old bridge remains attached, then recreate only the Demo backend with the approved backend digest. Confirm the public route preserves the client IP and HTTPS scheme and the direct health route still works. Use the existing disposable fixture for metadata refusal tests. Verify the staging Classic route and any affected Craft/managed route still behave normally within the approved rehearsal scope. A one-tenant result does not establish fleet readiness.

Rollback begins by restoring the saved Demo peer file list and recreating only its backend while Caddy still uses the dedicated alias. Use the guarded API-route command with the `default` target. Read back the original route and ordinary health, then remove the saved Compose selections and recreate the two affected services from their original manifests and images. Remove only the verified empty canary bridge. Keep the saved original fragment and all bridge attachments available until strict is disabled and the original route is verified.

## Switch the API upstream with the frontend selector installed

Run the plan and use its digest during the reserved staging window. Substitute
`default` for `peer` in both commands when rolling back the API route. The
backend must already be in the peer-only phase in both directions. Finish any
frontend handover first because it pins the incumbent backend container.

```bash
cd /opt/rumi/deploy
./switch-demo-ingress-route.sh --plan peer
./switch-demo-ingress-route.sh --apply peer <plan-digest>
```

The command takes the deploy, Demo writer and Caddy locks in order. It checks
the expected selector bytes, pinned running app identities, the joined private
bridge and the reserved Caddy address. From Caddy's network namespace it checks
that the dedicated alias resolves only to the backend's private peer and that
the route uses the reserved Caddy source. It uses both the mounted and on-disk
Caddy bases to validate the candidate, then reloads and verifies what serves.
A failed readback restores the exact earlier fragment and checks it is serving
again. The command does not change the Compose selections or restart containers.
Keep the staging frontend handover paused until the ingress rehearsal returns
to the default phase.

The saved phases retain the canary through routine deployments until the selections are removed.
The [Demo HSTS route-only command](../../DEPLOYMENT.md#refresh-only-the-managed-demo-caddy-route)
requires the legacy phase. Finish the canary rollback and detach Caddy before using that command.

## Verify the render offline

Render the unmodified edge and Demo files and the three overlay combinations using `docker compose config --format json` and a temporary env file containing dummy values. Render the Demo base by substituting the `demo` slug into `tenants/templates/docker-compose.tenant.yml.tpl`. Use a documentation-only IPv4 value for `SOFRA_DEMO_INGRESS_CADDY_IP` during this check. Compare the complete resolved projects. The edge overlay should add only the named bridge, Caddy's requested address and its original gateway preference. The peer overlay should add only the bridge, the Demo backend's alias and its original gateway preference. Adding strict should change exactly one backend environment setting. Test that Compose rejects a missing Caddy address and the strict file without the peer file. A successful render does not prove runtime address assignment or reachability.
