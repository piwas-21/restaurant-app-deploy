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
cat > caddy-tenants/sibling.caddy <<'CADDY'
(sibling_redirect) {
  redir https://sibling.example.invalid{uri} 308
}
a.example.invalid {
  import sibling_redirect
}
b.example.invalid {
  import sibling_redirect
}
CADDY
cp caddy-tenants/sibling.caddy expected-sibling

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
portal_key = "DEV_PORTAL_AUTH_HASH"
mounted_portal_hash = "$2a$12$" + "A" * 53
cold_portal_hash = "$2a$12$" + "B" * 53 if Path("cold-auth-drift").exists() else mounted_portal_hash
paths = {"/etc/caddy/Caddyfile": "Caddyfile.staging", "/etc/caddy/tenants": "caddy-tenants"}
mounts = {key: str(Path(value).resolve()) for key, value in paths.items()}
compose = ["compose", "-f", "docker-compose.prod.yml"]
exec_prefix = compose + ["exec", "-T", "caddy"]
if command == compose + ["config", "--format", "json", "caddy"]:
    environment = {"CONFIG": setting, "CADDY_ADMIN": "localhost:2019", "STAGING_APP_ALIAS": "alias.example.invalid",
                   portal_key: cold_portal_hash.replace("$", "$$")}
    if Path("raw-auth-model").exists():
        environment[portal_key] = cold_portal_hash
    if Path("model-auth-drift").exists():
        environment[portal_key] = "$$2a$12$$" + "A" * 53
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
                       "Config": {"Image": image, "Env": [f"CONFIG={runtime_setting}", f"{portal_key}={mounted_portal_hash}"]}, "Mounts": [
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
    assert all(mounted_portal_hash not in arg and portal_key not in arg for arg in command)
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
    local requested_format=$2 format='%Lp:%u:%g'
    if [[ "$requested_format" == %a:%u ]]; then format='%Lp:%u'; fi
    command stat -f "$format" "${@: -1}"
  }
fi
render_tenant_caddy_route expected demo demo.example.invalid active backend-demo
sed '/Strict-Transport-Security/d' expected > with-marker
sed '/# __PREVIEW_GUARD__$/d' with-marker > original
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
  ! grep -Eq 'fixture-box-only-value|[$]2a[$]' refusal
}

# Scope and unrelated-route drift both fail before a validation or write.
digest=$(plan apply)
[[ ! -s calls && ! -e "$backup" ]]
cp with-marker "$route"
[[ $(plan apply) != "$digest" ]]
cp original "$route"
touch raw-auth-model
[[ $(plan apply) == "$digest" ]]
rm raw-auth-model
touch cold-auth-drift
refuse apply apply "$digest"
rm cold-auth-drift
touch model-auth-drift
refuse plan apply
rm model-auth-drift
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
printf 'import ./outside.caddy\n' >> caddy-tenants/sibling.caddy
refuse plan apply
cp expected-sibling caddy-tenants/sibling.caddy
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
cmp caddy-tenants/sibling.caddy <(printf 'changed.example.invalid\n')
cp expected-sibling caddy-tenants/sibling.caddy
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
cmp caddy-tenants/sibling.caddy expected-sibling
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
