#!/usr/bin/env bash
# Regenerate only the existing staging Demo fragment from the managed template.
set -euo pipefail
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cd "$(dirname "${BASH_SOURCE[0]}")"
fi

# shellcheck source=caddy-lifecycle.sh
source ./caddy-lifecycle.sh
# shellcheck source=demo-writer-lock.sh
source ./demo-writer-lock.sh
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
readonly route_stat_format='%a:%u:%g'

stop() { printf 'ERROR: %s\n' "$1" >&2; return 1; }

require_default_demo_ingress() {
  if compose_file_is_set "$tenant_dir/.env" || ! select_edge_compose >/dev/null 2>&1 ||
     [[ -n "$DEMO_INGRESS_EDGE_IP" ]]; then
    stop 'Demo ingress is outside route maintenance scope'
    return 1
  fi
}

with_demo_route_locks() (
  acquire_demo_writer_lock || return "$?"
  require_demo_route_without_selector || return 1
  with_caddy_lifecycle_lock "$@"
)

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

# Inspect both effective inputs without returning protected values to Bash.
read_caddy_runtime() {
  python3 - "${1:-default}" <<'PY_RUNTIME'
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys


COMPOSE = ["docker", "compose", "-f", "docker-compose.prod.yml"]
PORTAL_HASH = "DEV_PORTAL_AUTH_HASH"
COLD_SETTINGS = ("CADDY_ADMIN", "STAGING_APP_ALIAS", PORTAL_HASH)
BCRYPT = re.compile(r"\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}")
HOST = re.compile(r"[a-z0-9-]+(?:\.[a-z0-9-]+)+")


def docker_output(command):
    return subprocess.run(command, capture_output=True, check=True, text=True).stdout


def read_runtime():
    service = json.loads(docker_output([*COMPOSE, "config", "--format", "json", "caddy"]))["services"]["caddy"]
    container_id = docker_output([*COMPOSE, "ps", "--status", "running", "-q", "caddy"]).strip()
    if not re.fullmatch(r"[a-f0-9]{64}", container_id):
        raise ValueError
    (container,) = json.loads(docker_output(["docker", "inspect", container_id]))
    image = docker_output(["docker", "image", "inspect", "--format", "{{.Id}}", service["image"]]).strip()
    if not container["State"]["Running"] or container["Id"] != container_id or container["Image"] != image:
        raise ValueError
    if service["image"] != "caddy:2-alpine" or container["Config"]["Image"] != service["image"]:
        raise ValueError
    if service.get("entrypoint") is not None or service.get("command") is not None:
        raise ValueError
    if Path(container["Path"]).name != "caddy" or container["Args"] != [
        "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"
    ]:
        raise ValueError
    expects_peer = sys.argv[1] == "peer"
    if ("sofra_ingress_demo" in container["NetworkSettings"]["Networks"]) != expects_peer:
        raise ValueError
    verify_mounts(service, container)
    expected_env = service["environment"]
    running_env = dict(entry.split("=", 1) for entry in container["Config"]["Env"])
    alias = verify_environment(expected_env, running_env)
    identity = [container_id, running_env[PORTAL_HASH], alias]
    fingerprint = hashlib.sha256(json.dumps(identity).encode()).hexdigest()
    return fingerprint + "\t" + alias


def verify_mounts(service, container):
    expected = {mount["target"]: mount["source"] for mount in service["volumes"] if mount["type"] == "bind"}
    running = {mount["Destination"]: mount["Source"] for mount in container["Mounts"] if mount["Type"] == "bind"}
    for host, guest in (("Caddyfile.staging", "/etc/caddy/Caddyfile"), ("caddy-tenants", "/etc/caddy/tenants")):
        if expected[guest] != str(Path.cwd() / host) or running[guest] != expected[guest]:
            raise ValueError


def verify_environment(expected, running):
    if any(running.get(key) != value for key, value in expected.items() if key not in COLD_SETTINGS):
        raise ValueError
    if expected.get("CADDY_ADMIN") != "localhost:2019" or running.get("CADDY_ADMIN") not in (None, "localhost:2019"):
        raise ValueError
    alias = expected.get("STAGING_APP_ALIAS", "")
    if alias and not HOST.fullmatch(alias):
        raise ValueError
    mounted_hash = running[PORTAL_HASH]
    if not BCRYPT.fullmatch(mounted_hash):
        raise ValueError
    # Compose JSON can escape literal dollars for re-ingesting the model.
    # The portal hash must have the same effective value for both bases.
    if expected[PORTAL_HASH] not in (mounted_hash, mounted_hash.replace("$", "$$")):
        raise ValueError
    return alias


try:
    print(read_runtime())
except (KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
    sys.exit(1)
PY_RUNTIME
}

canonical_demo_route() {
  local output=$1 upstream=${2:-backend-demo}
  render_tenant_caddy_route "$output" demo "$demo_domain" active "$upstream"
}

without_demo_hsts() {
  local strip_marker=$1
  local policy='^[[:space:]]*header [?]Strict-Transport-Security "max-age=[0-9]+; includeSubDomains; preload"$'
  awk -v policy="$policy" -v strip_marker="$strip_marker" '
    $0 ~ policy { hsts++; next }
    strip_marker == "true" && $0 == "\t# __PREVIEW_GUARD__" { marker++; next }
    { print }
    END { if (hsts != 1 || (strip_marker == "true" && marker != 1)) exit 1 }
  '
}

is_demo_hsts_predecessor() {
  local previous=$1
  canonical_demo_route /dev/stdout | without_demo_hsts false | cmp -s "$previous" - && return 0
  canonical_demo_route /dev/stdout | without_demo_hsts true | cmp -s "$previous" -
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

# Allow a bare reference to a snippet that this same file has already defined.
# External files, cross-file references and imports within snippets fail closed.
require_local_caddy_snippets() {
  local fragment=$1
  awk '
    /^\([a-zA-Z0-9_][a-zA-Z0-9_-]*\)[[:space:]]+\{[[:space:]]*$/ {
      if (defining) unexpected = 1
      defining = substr($1, 2, length($1) - 2)
      next
    }
    /^}[[:space:]]*$/ && defining {
      if (defining in snippets) unexpected = 1
      snippets[defining] = 1
      defining = ""
      next
    }
    $1 == "import" || $1 == "\"import\"" {
      if (defining || $1 != "import" || NF != 2 || !($2 in snippets)) unexpected = 1
    }
    END { if (unexpected || defining) exit 1 }
  ' "$fragment"
}

# Fingerprint all live imports, both bases, canonical inputs and the verified
# running Caddy identity. Ignore Caddy's private shadow directories.
read_route_snapshot() {
  local runtime_fingerprint=$1 fragment
  caddy_exec cat /etc/caddy/Caddyfile 2>/dev/null | require_only_managed_caddy_import || return 1
  require_only_managed_caddy_import < "$cold_base" || return 1
  {
    printf '%s\n' "$runtime_fingerprint"
    caddy_exec cat /etc/caddy/Caddyfile 2>/dev/null | sha256sum || return 1
    sha256sum "$cold_base" "$registry" "$site_template" || return 1
    for fragment in caddy-tenants/*.caddy; do
      [[ -f "$fragment" && ! -L "$fragment" ]] || return 1
      require_local_caddy_snippets "$fragment" || return 1
      stat -c "$route_stat_format" "$fragment" && sha256sum "$fragment" || return 1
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
      [[ $(stat -c "$route_stat_format" "$previous") == "$(stat -c "$route_stat_format" "$backup")" ]]
    return
  fi
  temporary=$(mktemp "$rollback_dir/.previous.XXXXXXXX") || return 1
  cp -p -- "$previous" "$temporary" && mv -- "$temporary" "$backup"
}

verify_demo_delta() {
  if [[ "$operation" == rollback ]]; then
    require_demo_route_backup || return 1
    canonical_demo_route /dev/stdout | cmp -s "$route" - || return 1
    is_demo_hsts_predecessor "$backup"
  else
    is_demo_hsts_predecessor "$route"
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

validate_demo_shadow_and_snapshot() {
  local pending=$1 phase=${2:-default} current_snapshot current_runtime current_domain cold_alias
  [[ "$phase" == default || "$phase" == peer ]] || return 1
  current_runtime=$(read_caddy_runtime "$phase") || return 1
  [[ "$current_runtime" == "$runtime_fingerprint" ]] || return 1
  cold_alias=${current_runtime#*$'\t'}
  local shadow_import="/etc/caddy/tenants/${pending##*/}/routes/*.caddy"
  awk -v candidate_import="$shadow_import" '
    /^[[:space:]]*import[[:space:]]+\/etc\/caddy\/tenants\/\*\.caddy[[:space:]]*$/ {
      print "import " candidate_import; matched++; next
    }
    { print }
    END { if (matched != 1) exit 1 }
  ' "$cold_base" | caddy_exec env CADDY_ADMIN=localhost:2019 "STAGING_APP_ALIAS=$cold_alias" \
    caddy validate --config - --adapter caddyfile || return 1
  current_runtime=$(read_caddy_runtime "$phase") || return 1
  current_snapshot=$(read_route_snapshot "$current_runtime") || return 1
  current_domain=$(read_demo_domain 2>/dev/null) || return 1
  [[ "$current_snapshot" == "$snapshot" && "$current_domain" == "$demo_domain" ]] || return 1
  if [[ "$phase" == default ]]; then
    require_default_demo_ingress || return 1
  fi
  verify_demo_shadow "$pending"
}

check_demo_cold_base() {
  local pending=$1
  validate_demo_shadow_and_snapshot "$pending" && verify_demo_delta || return 1
  if [[ "$operation" == rollback ]]; then
    cmp -s "$backup" "$pending/replacement" &&
      [[ $(stat -c "$route_stat_format" "$backup") == "$(stat -c "$route_stat_format" "$pending/replacement")" ]] || return 1
  else
    canonical_demo_route /dev/stdout | cmp -s "$pending/replacement" - || return 1
    save_demo_route_backup "$pending/previous" || return 1
  fi
}

refresh_demo_route_locked() {
  local operation=$1 execute=$2 expected=${3:-} demo_domain
  local runtime_fingerprint snapshot candidate_digest plan_digest
  require_clear_caddy_activation || return 1
  [[ -f "$route" && ! -L "$route" && -f "$cold_base" && ! -L "$cold_base" ]] || stop 'expected regular Demo route and staging Caddy base' || return 1
  demo_domain=$(read_demo_domain 2>/dev/null) || stop 'Demo registry entry is outside route maintenance scope' || return 1
  require_default_demo_ingress || return 1
  runtime_fingerprint=$(read_caddy_runtime) ||
    stop 'could not verify the mounted and cold Caddy runtime settings' || return 1
  snapshot=$(read_route_snapshot "$runtime_fingerprint") || stop 'could not verify both Caddy bases and current imports' || return 1
  verify_demo_delta || stop 'canonical Demo render is outside the HSTS-only scope' || return 1
  if [[ "$operation" == rollback ]]; then
    candidate_digest=$(stat -c "$route_stat_format" "$backup" && sha256sum < "$backup") || return 1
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
    with_demo_route_locks refresh_demo_route_locked "$operation" "$execute" "$expected"
  ) 8< /tmp/rumi-deploy.lock
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
