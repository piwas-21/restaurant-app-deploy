#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -r -- "$fixture"' EXIT
cd "$fixture"
mkdir -p bin caddy-tenants tenants/templates tenant
cp "$repo"/{caddy-lifecycle,ingress-canary-compose,tenant-caddy-route,refresh-demo-caddy-route}.sh .
cp "$repo/tenants/templates/site.caddy.tpl" tenants/templates/
cat > tenants/registry.yml <<'YAML'
tenants:
  demo:
    box: staging
    status: active
    managed: scripts
    compose_project: tenant-demo
    domain: demo.example.invalid
YAML
printf '# mounted-base\nimport /etc/caddy/tenants/*.caddy\n' > mounted.Caddyfile
printf '# cold-base\nimport /etc/caddy/tenants/*.caddy\n' > Caddyfile.staging
printf 'sibling.example.invalid\n' > caddy-tenants/sibling.caddy

cat > bin/docker <<'PY'
#!/usr/bin/env python3
import json
from pathlib import Path
import sys

command = sys.argv[1:]
container_id = "a" * 64
image_id = "sha256:" + "b" * 64
image = "caddy:2-alpine"
setting = "fixture-box-only-value"
paths = {"/etc/caddy/Caddyfile": "Caddyfile.staging", "/etc/caddy/tenants": "caddy-tenants"}
mounts = {key: str(Path(value).resolve()) for key, value in paths.items()}
compose = ["compose", "-f", "docker-compose.prod.yml"]
exec_prefix = compose + ["exec", "-T", "caddy"]
if command == compose + ["config", "--format", "json", "caddy"]:
    environment = {"CONFIG": setting, "CADDY_ADMIN": "localhost:2019", "STAGING_APP_ALIAS": "alias.example.invalid"}
    print(json.dumps({"services": {"caddy": {"image": image, "environment": environment, "volumes": [
        {"type": "bind", "target": target, "source": source} for target, source in mounts.items()
    ]}}}))
elif command == compose + ["ps", "--status", "running", "-q", "caddy"]:
    print(container_id)
elif command == ["inspect", container_id]:
    runtime_setting = "changed" if Path("environment-drift").exists() else setting
    args = ["run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
    if Path("entrypoint-drift").exists():
        args.append("--resume")
    print(json.dumps([{"Id": container_id, "Image": image_id, "State": {"Running": True},
                       "Path": "caddy", "Args": args,
                       "Config": {"Image": image, "Env": [f"CONFIG={runtime_setting}"]}, "Mounts": [
                           {"Type": "bind", "Destination": target, "Source": source}
                           for target, source in mounts.items()
                       ]}]))
elif command == ["image", "inspect", "--format", "{{.Id}}", image]:
    print(image_id)
elif command == exec_prefix + ["cat", "/etc/caddy/Caddyfile"]:
    sys.stdout.write(Path("mounted.Caddyfile").read_text())
elif command[:len(exec_prefix) + 1] == exec_prefix + ["sh"]:
    selector = command[-1]
    path = Path(selector.replace("/etc/caddy/tenants/", "caddy-tenants/").removesuffix("/*.caddy"))
    assert Path(path / "sibling.caddy").read_bytes() == Path("caddy-tenants/sibling.caddy").read_bytes()
    with Path("calls").open("a") as log:
        log.write("mounted\n")
elif command == exec_prefix + ["env", "CADDY_ADMIN=localhost:2019", "STAGING_APP_ALIAS=alias.example.invalid",
                               "caddy", "validate", "--config", "-", "--adapter", "caddyfile"]:
    base, selector = sys.stdin.read().splitlines()
    assert base == "# cold-base", "rejected cold base"
    path = Path(selector.replace("import /etc/caddy/tenants/", "caddy-tenants/").removesuffix("/*.caddy"))
    assert Path(path / "sibling.caddy").read_bytes() == Path("caddy-tenants/sibling.caddy").read_bytes()
    assert Path(path / "demo.caddy").is_file()
    with Path("calls").open("a") as log:
        log.write("cold\n")
    if Path("change-sibling").exists():
        Path("caddy-tenants/sibling.caddy").write_text("changed.example.invalid\n")
    if Path("change-shadow").exists():
        Path(path / "demo.caddy").write_text("unexpected.example.invalid\n")
elif command == exec_prefix + ["caddy", "reload", "--config", "/etc/caddy/Caddyfile"]:
    Path("active.caddy").write_bytes(Path("caddy-tenants/demo.caddy").read_bytes())
    with Path("calls").open("a") as log:
        log.write("reload\n")
else:
    print("Unexpected Docker command in route-only test", file=sys.stderr)
    sys.exit(2)
PY
chmod +x bin/docker
export PATH="$fixture/bin:$PATH"
unset COMPOSE_FILE

# The host entry point separately checks the actual staging-only marker and lock.
# Exercise its worker with the real lifecycle lock on a disposable directory.
# shellcheck source=refresh-demo-caddy-route.sh
source ./refresh-demo-caddy-route.sh
tenant_dir="$fixture/tenant"
if [[ $(uname) == Darwin ]]; then
  stat() {
    local format='%Lp:%u:%g'
    if [[ "$2" == %a:%u ]]; then format='%Lp:%u'; fi
    command stat -f "$format" "${@: -1}"
  }
fi
render_tenant_caddy_route expected demo demo.example.invalid active backend-demo
sed '/Strict-Transport-Security/d' expected > original
cp original "$route"
cp original active.caddy
chmod 664 "$route"
: > calls

plan() {
  local action=$1 output
  output=$(with_caddy_lifecycle_lock refresh_demo_route_locked "$action" false) || return 1
  [[ "$output" == "Demo route $action plan digest "* ]] || return 1
  printf '%s\n' "${output##* }"
}
apply() {
  local action=$1 digest=$2
  with_caddy_lifecycle_lock refresh_demo_route_locked "$action" true "$digest"
}
refuse() {
  if "$@" > refusal 2>&1; then
    echo 'Expected route maintenance to fail' >&2
    return 1
  fi
  ! grep -Fq 'fixture-box-only-value' refusal
}

# Scope and unrelated-route drift both fail before a validation or write.
digest=$(plan apply)
[[ ! -s calls && ! -e "$backup" ]]
printf 'extra.example.invalid\n' >> "$route"
refuse plan apply
cp original "$route"
touch environment-drift
refuse plan apply
rm environment-drift
touch entrypoint-drift
refuse plan apply
rm entrypoint-drift
mkdir caddy-tenants/.demo.stopped
: > caddy-tenants/.demo.stopped/activating
refuse plan apply
rm -r caddy-tenants/.demo.stopped
printf 'unrelated.example.invalid\n' >> caddy-tenants/sibling.caddy
refuse apply apply "$digest"
[[ ! -s calls && ! -e "$backup" ]]
cp Caddyfile.staging good-base
printf 'import /etc/caddy/outside.caddy\n' >> Caddyfile.staging
refuse plan apply
cp good-base Caddyfile.staging

# Refuse invalid cold configuration after successful mounted-base validation.
sed 's/cold-base/invalid-cold-base/' good-base > Caddyfile.staging
digest=$(plan apply)
refuse apply apply "$digest"
[[ $(cat calls) == mounted && ! -e "$backup" ]]
cmp "$route" original
cp good-base Caddyfile.staging

# A route change during validation invalidates the plan before publication.
: > calls
touch change-sibling
digest=$(plan apply)
refuse apply apply "$digest"
rm change-sibling
[[ $(cat calls) == $'mounted\ncold' && ! -e "$backup" ]]
cmp "$route" original

: > calls
touch change-shadow
digest=$(plan apply)
refuse apply apply "$digest"
rm change-shadow
[[ $(cat calls) == $'mounted\ncold' && ! -e "$backup" ]]
cmp "$route" original

: > calls
mkdir -m 700 -- "$rollback_dir"
digest=$(plan apply)
apply apply "$digest"
[[ $(cat calls) == $'mounted\ncold\nreload' ]]
cmp "$route" expected
cmp active.caddy expected
cmp "$backup" original
[[ $(stat -c '%a:%u:%g' "$route") == "$(stat -c '%a:%u:%g' "$backup")" ]]
[[ $(cat caddy-tenants/sibling.caddy) == changed.example.invalid ]]
refuse apply apply "$digest"

: > calls
digest=$(plan rollback)
chmod 600 "$backup"
refuse apply rollback "$digest"
chmod 664 "$backup"
apply rollback "$digest"
[[ $(cat calls) == $'mounted\ncold\nreload' ]]
cmp "$route" original
cmp active.caddy original
printf 'Demo Caddy route-only controls passed\n'
