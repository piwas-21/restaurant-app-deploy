#!/usr/bin/env bash
# Regenerate only the existing staging Demo fragment from the managed template.
set -euo pipefail
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cd "$(dirname "${BASH_SOURCE[0]}")"
fi

# shellcheck source=caddy-lifecycle.sh
source ./caddy-lifecycle.sh
# shellcheck source=ingress-canary-compose.sh
source ./ingress-canary-compose.sh
# shellcheck source=tenant-caddy-route.sh
source ./tenant-caddy-route.sh

route=caddy-tenants/demo.caddy
cold_base=Caddyfile.staging
rollback_dir=caddy-tenants/.demo-hsts-rollback
backup="$rollback_dir/previous"
registry=tenants/registry.yml
site_template=tenants/templates/site.caddy.tpl
tenant_dir=/opt/rumi/tenants/demo

stop() { printf 'ERROR: %s\n' "$1" >&2; return 1; }

read_demo_domain() {
  python3 - "$registry" <<'PY'
import re
import sys
import yaml

with open(sys.argv[1]) as source:
    demo = yaml.safe_load(source)["tenants"]["demo"]
if (demo["box"], demo["managed"], demo["status"]) != ("staging", "scripts", "active"):
    raise SystemExit(1)
if demo["compose_project"] != "tenant-demo" or demo.get("domain_aliases"):
    raise SystemExit(1)
domain = demo["domain"]
if not re.fullmatch(r"[a-z0-9]+(?:[.-][a-z0-9]+)+", domain):
    raise SystemExit(1)
print(domain)
PY
}

# Check the Compose cold-start environment and actual running container without
# emitting either. The two public settings added since the mounted release
# are passed explicitly when validating the cold base with the running binary.
read_caddy_runtime() {
  local expected id running image
  expected=$(docker compose -f docker-compose.prod.yml config --format json caddy) || return 1
  id=$(docker compose -f docker-compose.prod.yml ps --status running -q caddy) || return 1
  [[ "$id" =~ ^[a-f0-9]{64}$ ]] || return 1
  running=$(docker inspect "$id") || return 1
  image=$(docker image inspect --format '{{.Id}}' caddy:2-alpine) || return 1
  printf '%s\0%s' "$expected" "$running" | python3 -c '
import json
from pathlib import Path
import re
import sys

expected, running = map(json.loads, sys.stdin.read().split("\0"))
service = expected["services"]["caddy"]
(container,) = running
expected_env = service["environment"]
running_env = dict(entry.split("=", 1) for entry in container["Config"]["Env"])
explicit_cold_settings = {"CADDY_ADMIN", "STAGING_APP_ALIAS"}
if any(running_env.get(key) != value for key, value in expected_env.items() if key not in explicit_cold_settings):
    raise SystemExit(1)
alias = expected_env.get("STAGING_APP_ALIAS", "")
if alias and not re.fullmatch(r"[a-z0-9]+(?:[.-][a-z0-9]+)+", alias):
    raise SystemExit(1)
if expected_env.get("CADDY_ADMIN") != "localhost:2019" or running_env.get("CADDY_ADMIN") not in (None, "localhost:2019"):
    raise SystemExit(1)
if not container["State"]["Running"] or container["Image"] != sys.argv[1]:
    raise SystemExit(1)
if service["image"] != "caddy:2-alpine" or container["Config"]["Image"] != service["image"]:
    raise SystemExit(1)
if service.get("entrypoint") is not None or service.get("command") is not None:
    raise SystemExit(1)
if Path(container["Path"]).name != "caddy" or container["Args"] != ["run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]:
    raise SystemExit(1)
expected_mounts = {m["target"]: m["source"] for m in service["volumes"] if m["type"] == "bind"}
running_mounts = {m["Destination"]: m["Source"] for m in container["Mounts"] if m["Type"] == "bind"}
for host, target in (("Caddyfile.staging", "/etc/caddy/Caddyfile"), ("caddy-tenants", "/etc/caddy/tenants")):
    if expected_mounts[target] != str(Path.cwd() / host) or running_mounts[target] != expected_mounts[target]:
        raise SystemExit(1)
print(container["Id"] + "\t" + alias)
' "$image"
}

canonical_demo_route() {
  local output=$1
  render_tenant_caddy_route "$output" demo "$demo_domain" active "$demo_upstream"
}

without_demo_hsts() {
  local policy='^[[:space:]]*header [?]Strict-Transport-Security "max-age=[0-9]+; includeSubDomains; preload"$'
  awk -v policy="$policy" '$0 ~ policy { count++; next } { print } END { if (count != 1) exit 1 }'
}

require_only_managed_caddy_import() {
  awk '
    $1 == "import" || $1 == "\"import\"" {
      if ($2 != "/etc/caddy/tenants/*.caddy" || NF != 2) unexpected = 1
      count++
    }
    END { if (unexpected || count != 1) exit 1 }
  '
}

# Fingerprint all live imports, both bases, canonical inputs and the verified
# running Caddy identity. Ignore Caddy's private shadow directories.
read_route_snapshot() {
  local fragment runtime
  runtime=$(read_caddy_runtime 2>/dev/null) || return 1
  caddy_exec cat /etc/caddy/Caddyfile 2>/dev/null | require_only_managed_caddy_import || return 1
  require_only_managed_caddy_import < "$cold_base" || return 1
  {
    printf '%s\n' "$runtime"
    caddy_exec cat /etc/caddy/Caddyfile 2>/dev/null | sha256sum || return 1
    sha256sum "$cold_base" "$registry" "$site_template" || return 1
    for fragment in caddy-tenants/*.caddy; do
      [[ -f "$fragment" && ! -L "$fragment" ]] || return 1
      awk '$1 == "import" || $1 == "\"import\"" { nested = 1 } END { exit nested }' "$fragment" || return 1
      stat -c '%a:%u:%g' "$fragment" && sha256sum "$fragment" || return 1
    done
  } | sha256sum
}

require_demo_rollback_directory() {
  [[ -d "$rollback_dir" && ! -L "$rollback_dir" ]] &&
    [[ $(stat -c '%a:%u' "$rollback_dir") == "700:$(id -u)" ]]
}

require_demo_route_backup() {
  require_demo_rollback_directory && [[ -f "$backup" && ! -L "$backup" ]]
}

save_demo_route_backup() {
  local previous=$1 temporary
  if [[ ! -e "$rollback_dir" && ! -L "$rollback_dir" ]]; then
    mkdir -m 700 -- "$rollback_dir" || return 1
  fi
  require_demo_rollback_directory || return 1
  if [[ -e "$backup" || -L "$backup" ]]; then
    require_demo_route_backup && cmp -s "$previous" "$backup" &&
      [[ $(stat -c '%a:%u:%g' "$previous") == "$(stat -c '%a:%u:%g' "$backup")" ]]
    return
  fi
  temporary=$(mktemp "$rollback_dir/.previous.XXXXXXXX") || return 1
  cp -p -- "$previous" "$temporary" && mv -- "$temporary" "$backup"
}

verify_demo_delta() {
  if [[ "$operation" == rollback ]]; then
    require_demo_route_backup || return 1
    canonical_demo_route /dev/stdout | cmp -s "$route" - || return 1
    canonical_demo_route /dev/stdout | without_demo_hsts | cmp -s "$backup" -
  else
    canonical_demo_route /dev/stdout | without_demo_hsts | cmp -s "$route" -
  fi
}

render_demo_candidate() {
  local output=$1
  if [[ "$operation" == rollback ]]; then
    cp -p -- "$backup" "$output"
  else
    cp -p -- "$route" "$output" && canonical_demo_route "$output"
  fi
}

verify_demo_shadow() {
  local pending=$1 live fragment source_route seen=0
  local fragments=("$pending/routes/"*.caddy)
  for live in caddy-tenants/*.caddy; do
    fragment="$pending/routes/${live##*/}"
    [[ -f "$fragment" && ! -L "$fragment" ]] || return 1
    source_route=$live
    if [[ "$live" == "$route" ]]; then source_route="$pending/replacement"; fi
    cmp -s "$source_route" "$fragment" || return 1
    ((seen += 1))
  done
  [[ "$seen" == "${#fragments[@]}" ]]
}

check_demo_cold_base() {
  local pending=$1 current_snapshot runtime cold_alias current_domain
  runtime=$(read_caddy_runtime 2>/dev/null) || return 1
  cold_alias=${runtime#*$'\t'}
  local shadow_import="/etc/caddy/tenants/${pending##*/}/routes/*.caddy"
  awk -v candidate_import="$shadow_import" '
    /^[[:space:]]*import[[:space:]]+\/etc\/caddy\/tenants\/\*\.caddy[[:space:]]*$/ {
      print "import " candidate_import; matched++; next
    }
    { print }
    END { if (matched != 1) exit 1 }
  ' "$cold_base" | caddy_exec env CADDY_ADMIN=localhost:2019 "STAGING_APP_ALIAS=$cold_alias" \
    caddy validate --config - --adapter caddyfile || return 1
  current_snapshot=$(read_route_snapshot) || return 1
  current_domain=$(read_demo_domain 2>/dev/null) || return 1
  [[ "$current_snapshot" == "$snapshot" && "$current_domain" == "$demo_domain" ]] &&
    ! compose_file_is_set "$tenant_dir/.env" || return 1
  verify_demo_shadow "$pending" && verify_demo_delta || return 1
  if [[ "$operation" == rollback ]]; then
    cmp -s "$backup" "$pending/replacement" &&
      [[ $(stat -c '%a:%u:%g' "$backup") == "$(stat -c '%a:%u:%g' "$pending/replacement")" ]] || return 1
  else
    canonical_demo_route /dev/stdout | cmp -s "$pending/replacement" - || return 1
    save_demo_route_backup "$pending/previous" || return 1
  fi
}

refresh_demo_route_locked() {
  local operation=$1 execute=$2 expected=${3:-} demo_domain demo_upstream snapshot candidate_digest plan_digest
  require_clear_caddy_activation || return 1
  [[ -f "$route" && ! -L "$route" && -f "$cold_base" && ! -L "$cold_base" ]] || stop 'expected regular Demo route and staging Caddy base' || return 1
  demo_domain=$(read_demo_domain 2>/dev/null) || stop 'Demo registry entry is outside route maintenance scope' || return 1
  demo_upstream=$(demo_ingress_api_upstream demo "$tenant_dir" "$route" 2>/dev/null) || return 1
  [[ "$demo_upstream" == backend-demo ]] && ! compose_file_is_set "$tenant_dir/.env" || stop 'Demo ingress is outside route maintenance scope' || return 1
  snapshot=$(read_route_snapshot) || stop 'could not verify both Caddy bases and current imports' || return 1
  verify_demo_delta || stop 'canonical Demo render is outside the HSTS-only scope' || return 1
  if [[ "$operation" == rollback ]]; then
    candidate_digest=$(stat -c '%a:%u:%g' "$backup" && sha256sum < "$backup") || return 1
  else
    candidate_digest=$(canonical_demo_route /dev/stdout | sha256sum) || return 1
  fi
  plan_digest=$(printf '%s\n' "$operation" "$snapshot" "$candidate_digest" | sha256sum) || return 1
  plan_digest=${plan_digest%% *}
  if [[ "$execute" == false ]]; then
    printf 'Demo route %s plan digest %s\n' "$operation" "$plan_digest"
    return 0
  fi
  [[ "$expected" == "$plan_digest" ]] || stop 'Demo route plan digest changed; rerun the plan' || return 1
  update_tenant_caddy_route demo render_demo_candidate check_demo_cold_base >/dev/null 2>&1 ||
    stop 'Caddy validation or transaction failed; inspect for an interrupted activation' || return 1
  printf 'Demo route %s succeeded with a Caddy reload\n' "$operation"
}

main() {
  local operation execute=false expected=''
  case "${1:-}:$#" in
    --plan:1) operation=apply ;;
    --plan-rollback:1) operation=rollback ;;
    --apply:2|--rollback:2) operation=${1#--}; execute=true; expected=$2 ;;
    *) stop 'usage ./refresh-demo-caddy-route.sh --plan|--plan-rollback|--apply DIGEST|--rollback DIGEST'; return 2 ;;
  esac
  if "$execute" && [[ ! "$expected" =~ ^[a-f0-9]{64}$ ]]; then
    stop 'expected a lower-case SHA-256 plan digest'; return 2
  fi
  [[ -f .env && -f "$tenant_dir/.provisioned" && ! -L "$tenant_dir/.provisioned" ]] &&
    [[ $(grep '^BOX_ROLE=' .env) == BOX_ROLE=staging ]] ||
    stop 'requires an already provisioned Demo on staging' || return 1
  [[ -f /tmp/rumi-deploy.lock && ! -L /tmp/rumi-deploy.lock ]] ||
    stop 'expected the existing deploy lock' || return 1
  (
    flock -w 30 8 || { stop 'could not acquire the deploy lock'; return 1; }
    with_caddy_lifecycle_lock refresh_demo_route_locked "$operation" "$execute" "$expected"
  ) 8< /tmp/rumi-deploy.lock
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
