#!/usr/bin/env bash
# Source beside refresh-demo-caddy-route.sh. This render is only for the existing Demo site.
readonly demo_selector_template=tenants/templates/demo-frontend-selector.caddy.inc

render_demo_selector_route() {
  local output=$1 upstream=${2:-backend-demo}
  case "$upstream" in
    backend-demo|sofra-ingress-demo-backend) ;;
    *) return 1 ;;
  esac
  canonical_demo_route /dev/stdout "$upstream" | awk -v fragment="$demo_selector_template" '
    $0 == "\thandle /api/frontend/version {" { version = 1 }
    $0 == "\t\treverse_proxy frontend-demo:3000" && version {
      print "\t\treverse_proxy @demoCandidate frontend-demo-b:3000"
      version = 0
      versions++
    }
    $0 == "\thandle {" {
      while ((result = getline line < fragment) > 0) print line
      if (result < 0) exit 1
      close(fragment)
      app++
    }
    { print }
    END { if (versions != 1 || app != 1) exit 1 }
  ' > "$output"
}
