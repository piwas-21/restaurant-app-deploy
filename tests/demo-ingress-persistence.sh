#!/usr/bin/env bash
# Render the real manifests without a Docker daemon or box credentials.
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d /tmp/rd-comp.XXXXXXXX)
trap 'rm -r -- "$fixture"' EXIT
deploy="$fixture/deploy"
tenant_dir="$fixture/demo"
overlay=tenants/ingress-canary-demo
peer="docker-compose.yml:$deploy/$overlay/backend-peer.yml"
strict="$peer:$deploy/$overlay/backend-strict.yml"
edge="docker-compose.prod.yml:$overlay/edge.yml"
reserved_ip=192.0.2.23
mkdir -p "$deploy/$overlay" "$deploy/caddy-tenants" "$deploy/tenants/templates" "$tenant_dir" "$fixture/bin"
cp "$repo/docker-compose.prod.yml" "$repo/ingress-canary-compose.sh" \
  "$repo/caddy-lifecycle.sh" "$repo/recreate-caddy.sh" "$repo/tenant-caddy-route.sh" "$deploy/"
cp "$repo/$overlay/"*.yml "$deploy/$overlay/"
cp "$repo/tenants/templates/"{site,preview-guard}.caddy.tpl "$deploy/tenants/templates/"
sed 's/__SLUG__/demo/g' "$repo/tenants/templates/docker-compose.tenant.yml.tpl" > "$tenant_dir/docker-compose.yml"

unset DOCKER_CONTEXT COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE COMPOSE_PATH_SEPARATOR
export DOCKER_HOST="unix://$fixture/absent.sock"
export TEST_DOCKER TEST_CALLS
TEST_DOCKER=$(command -v docker)
TEST_CALLS="$fixture/recreate.args"
cat > "$fixture/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == compose && " $* " == *' config '* ]]; then
  exec "$TEST_DOCKER" "$@"
fi
if [[ "$1" == compose && " $* " == *' up -d --no-deps --pull never --force-recreate caddy ' ]]; then
  status=0
  flock -n -E 99 caddy-tenants true || status=$?
  [[ "$status" == 99 ]]
  printf '%s\n' "$*" > "$TEST_CALLS"
  exit 0
fi
echo 'Unexpected Docker command in offline fixture' >&2
exit 2
DOCKER
chmod +x "$fixture/bin/docker"
export PATH="$fixture/bin:$PATH"

cat > "$fixture/edge.env" <<'ENV'
BOX_ROLE=staging
POSTGRES_DB=fixture
POSTGRES_USER=fixture
POSTGRES_PASSWORD=fixture
ENV
cat > "$fixture/demo.env" <<'ENV'
FRONTEND_TAG=fixture
TENANT_CURRENCY=CHF
TENANT_DB=fixture
TENANT_DB_ROLE=fixture
TENANT_DB_PASSWORD=fixture
TENANT_DOMAIN=example.invalid
TENANT_LANGUAGES=en
TENANT_MODULES=orders
ENV

edge_phase() {
  local compose_file=$1 ingress_ip=${2:-}
  cp "$fixture/edge.env" .env
  if [[ -n "$compose_file" ]]; then printf 'COMPOSE_FILE="%s"\n' "$compose_file" >> .env; fi
  if [[ -n "$ingress_ip" ]]; then printf 'SOFRA_DEMO_INGRESS_CADDY_IP=%s\n' "$ingress_ip" >> .env; fi
}
demo_phase() {
  local compose_file=$1 ingress_ip=${2:-}
  cp "$fixture/demo.env" "$tenant_dir/.env"
  if [[ -n "$compose_file" ]]; then printf 'COMPOSE_FILE=%s\n' "$compose_file" >> "$tenant_dir/.env"; fi
  if [[ -n "$ingress_ip" ]]; then
    printf 'SOFRA_DEMO_INGRESS_CADDY_IP=%s\n' "$ingress_ip" >> "$tenant_dir/.env"
  fi
}
refuse() {
  local expected=$1
  shift
  if "$@" > "$fixture/refusal.out" 2> "$fixture/refusal.err"; then
    echo "Expected refusal from $1" >&2
    return 1
  fi
  [[ ! -s "$fixture/refusal.out" ]]
  grep -Fq "$expected" "$fixture/refusal.err"
}

cd "$deploy"
# shellcheck source=ingress-canary-compose.sh
source ./ingress-canary-compose.sh
route=caddy-tenants/demo.caddy
edge_phase ''
demo_phase ''
select_edge_compose
[[ "${EDGE_COMPOSE[*]}" == 'docker compose -f docker-compose.prod.yml' ]]
"${EDGE_COMPOSE[@]}" config --format json > "$fixture/edge.default.json" 2>/dev/null
docker compose -f docker-compose.prod.yml config --format json > "$fixture/edge.expected.json" 2>/dev/null
cmp "$fixture/edge.default.json" "$fixture/edge.expected.json"
(cd "$tenant_dir" && docker compose config --format json) > "$fixture/demo.default.json" 2>/dev/null
[[ $(demo_ingress_api_upstream other absent "$route") == backend-other ]]
[[ $(demo_ingress_api_upstream demo "$tenant_dir" "$route") == backend-demo ]]
bash ./recreate-caddy.sh
grep -Fxq 'compose -f docker-compose.prod.yml up -d --no-deps --pull never --force-recreate caddy' "$TEST_CALLS"

# Exercise the exact route renderer without running provisioning or a Caddy daemon.
# shellcheck source=tenant-caddy-route.sh
source ./tenant-caddy-route.sh
upstream=$(demo_ingress_api_upstream demo "$tenant_dir" "$route")
render_tenant_caddy_route "$fixture/demo.legacy.caddy" demo example.invalid active "$upstream"
sed -e 's|__SLUG__|demo|g' -e 's|__DOMAIN__|example.invalid|g' \
  tenants/templates/site.caddy.tpl > "$fixture/demo.expected.caddy"
cmp "$fixture/demo.legacy.caddy" "$fixture/demo.expected.caddy"
render_tenant_caddy_route "$fixture/demo.preview.caddy" demo example.invalid preview "$upstream" alias.example.invalid
grep -Fxq $'\theader X-Robots-Tag "noindex, nofollow"' "$fixture/demo.preview.caddy"
grep -Fxq 'alias.example.invalid {' "$fixture/demo.preview.caddy"
grep -Fxq $'\tredir https://example.invalid{uri} 308' "$fixture/demo.preview.caddy"
cp "$fixture/demo.legacy.caddy" "$route"

edge_phase "$edge" "$reserved_ip"
demo_phase "$peer"
select_edge_compose
[[ "${EDGE_COMPOSE[*]}" == "docker compose -f docker-compose.prod.yml -f $overlay/edge.yml" ]]
"${EDGE_COMPOSE[@]}" config --format json > "$fixture/edge.peer.json" 2>/dev/null
(cd "$tenant_dir" && docker compose config --format json) > "$fixture/demo.peer.json" 2>/dev/null
[[ $(demo_ingress_api_upstream demo "$tenant_dir" "$route") == backend-demo ]]
bash ./recreate-caddy.sh
grep -Fxq "compose -f docker-compose.prod.yml -f $overlay/edge.yml up -d --no-deps --pull never --force-recreate caddy" "$TEST_CALLS"

demo_phase "$strict" "$reserved_ip"
refuse 'before enabling strict ingress' demo_ingress_api_upstream demo "$tenant_dir" "$route"
sed 's/reverse_proxy backend-demo:8080 {/reverse_proxy sofra-ingress-demo-backend:8080 {/' \
  "$fixture/demo.legacy.caddy" > "$route"
upstream=$(demo_ingress_api_upstream demo "$tenant_dir" "$route")
render_tenant_caddy_route "$fixture/demo.routed.caddy" demo example.invalid active "$upstream"
cmp "$fixture/demo.routed.caddy" "$route"

sed 's/__SLUG__/demo/g' "$repo/tenants/templates/docker-compose.tenant.yml.tpl" > "$tenant_dir/replacement.yml"
mv "$tenant_dir/replacement.yml" "$tenant_dir/docker-compose.yml"
[[ $(demo_ingress_api_upstream demo "$tenant_dir" "$route") == sofra-ingress-demo-backend ]]
(cd "$tenant_dir" && docker compose config --format json) > "$fixture/demo.strict.json" 2>/dev/null
python3 - "$fixture" "$reserved_ip" <<'PY'
import json
from pathlib import Path
import sys

root, address = Path(sys.argv[1]), sys.argv[2]


def config(name):
    return json.loads((root / (name + '.json')).read_text())


def remove_canary_bridge(project):
    network = project['networks'].pop('demo_ingress')
    assert network.pop('ipam', {}) == {}
    assert network == {'name': 'sofra_ingress_demo', 'external': True}


def restore_gateway_model(attachments, original_attachments):
    assert original_attachments['rumi'] in (None, {})
    assert attachments['rumi'] == {'gw_priority': 1}
    attachments['rumi'] = original_attachments['rumi']


edge = config('edge.peer')
original_edge = config('edge.default')
remove_canary_bridge(edge)
attachments = edge['services']['caddy']['networks']
assert attachments.pop('demo_ingress') == {'ipv4_address': address}
restore_gateway_model(attachments, original_edge['services']['caddy']['networks'])
assert edge == original_edge

strict = config('demo.strict')
backend = strict['services']['backend-demo']
assert backend['environment'].pop('ForwardedHeaders__TrustedIngressIp') == address
assert strict == config('demo.peer')
original_demo = config('demo.default')
remove_canary_bridge(strict)
assert backend['networks'].pop('demo_ingress') == {'aliases': ['sofra-ingress-demo-backend']}
restore_gateway_model(backend['networks'], original_demo['services']['backend-demo']['networks'])
assert not backend.get('ports')
assert strict == original_demo
PY

demo_phase "$strict" 192.0.2.24
refuse 'does not retain the approved ingress peer and trust phase' demo_ingress_api_upstream demo "$tenant_dir" "$route"
demo_phase "docker-compose.yml:$deploy/$overlay/backend-strict.yml" "$reserved_ip"
refuse 'exact Demo managed peer phase' demo_ingress_api_upstream demo "$tenant_dir" "$route"
demo_phase ''
refuse 'exact Demo managed peer phase' demo_ingress_api_upstream demo "$tenant_dir" "$route"
demo_phase "$peer"
edge_phase ''
rm "$TEST_CALLS"
refuse 'existing Demo ingress route requires its staging edge overlay' bash ./recreate-caddy.sh
[[ ! -e "$TEST_CALLS" ]]
refuse 'existing Demo ingress route requires its staging edge overlay' demo_ingress_api_upstream demo "$tenant_dir" "$route"
edge_phase "$edge"
refuse 'requires its reserved Caddy address' select_edge_compose
edge_phase "$edge" "$reserved_ip"
printf 'BOX_ROLE=prod\n' >> .env
refuse 'exact Demo edge overlay on the staging box' select_edge_compose

cp "$fixture/demo.legacy.caddy" "$route"
edge_phase ''
demo_phase ''
select_edge_compose
"${EDGE_COMPOSE[@]}" config --format json > "$fixture/edge.rollback.json" 2>/dev/null
cmp "$fixture/edge.rollback.json" "$fixture/edge.default.json"
(cd "$tenant_dir" && docker compose config --format json) > "$fixture/demo.rollback.json" 2>/dev/null
cmp "$fixture/demo.rollback.json" "$fixture/demo.default.json"

echo 'Demo ingress persistence tests passed'
