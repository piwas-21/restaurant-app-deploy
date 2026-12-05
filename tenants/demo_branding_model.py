"""Fail-closed Compose and branding target checks for the staging Demo writer."""

from copy import deepcopy
import re
from runpy import run_path
from urllib.parse import urlsplit

from render_tenant_compose import PlanRefused, regular_file, require_staging_scope, resolved_compose


BACKEND = "backend-demo"


def intended_branding(deploy, runtime_url):
    if not runtime_url:
        raise PlanRefused("An explicit staging runtime branding URL is required.")
    renderer = run_path(str(deploy / "tenants/render-runtime-branding.py"))
    configured = re.findall(r"^[ \t]*(?:export[ \t]+)?SOFRA_STAGING_DOMAIN[ \t]*=([^\r\n]*)$",
                            (deploy / ".env").read_text(), re.MULTILINE)
    if len(configured) != 1:
        raise PlanRefused("Configure exactly one staging Sofra domain before using this command.")
    staging_host = configured[0].strip()
    if len(staging_host) > 1 and staging_host[0] == staging_host[-1] and staging_host[0] in "\"'":
        staging_host = staging_host[1:-1]
    staging_host = staging_host.lower()
    resolve_url = renderer["resolve_runtime_url"]
    try:
        intended_url = resolve_url(runtime_url, deploy)
        default_host = urlsplit(resolve_url(None, deploy)).hostname
    except ValueError as error:
        raise PlanRefused("The runtime branding URL does not match the supported HTTPS API prefix.") from error
    if urlsplit(intended_url).hostname != staging_host or staging_host == default_host:
        raise PlanRefused("The runtime branding URL must target the configured staging Sofra domain.")
    return intended_url, tuple(f"Partner__{key}" for key in renderer["RUNTIME_KEYS"])


def checked_model(deploy, directory, expected=None):
    if directory.name != "demo":
        raise PlanRefused("Expected the canonical Demo directory.")
    require_staging_scope(deploy, directory)
    regular_file(directory / "docker-compose.yml")
    model = resolved_compose(directory)
    if expected is not None and model != expected:
        raise PlanRefused("The effective Demo Compose model changed from its verified configuration.")
    return model


def verify_branding_delta(before, after, runtime_url, keys):
    expected = deepcopy(before)
    existing = expected["services"][BACKEND]["environment"]
    actual = after["services"][BACKEND]["environment"]
    if not isinstance(existing, dict) or not isinstance(actual, dict):
        raise PlanRefused("The effective Demo backend environment is not a mapping.")
    if (actual.get("Partner__TenantSlug") != "demo" or actual.get("Partner__RuntimeUrl") != runtime_url
            or any(not isinstance(actual.get(key), str) or not actual[key] for key in keys)):
        raise PlanRefused("The effective Demo branding settings differ from the requested staging settings.")
    existing.update({key: actual[key] for key in keys})
    if expected != after:
        raise PlanRefused("The effective Demo Compose model changed outside the allowed branding keys.")
