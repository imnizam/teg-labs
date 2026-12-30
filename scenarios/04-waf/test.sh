#!/usr/bin/env bash
# Scenario 04 - Web Application Firewall (TEG): automated checks.
#  A. waf.api-gateway.demo       Gateway eg-waf, TEG ExtendedSecurityPolicy (Gateway level)
#  B. waf-route.api-gateway.demo shared Gateway eg, composer coraza-waf filter (route level)
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
A=waf.api-gateway.demo
B=waf-route.api-gateway.demo
WAF_GW=$(gw eg-waf)
[[ -n "${WAF_GW}" ]] || { echo "Gateway platform/eg-waf has no address; apply the platform build (kubectl apply -k scenarios/00-quickstart)" >&2; exit 1; }
wait_dns "${WAF_GW}" || exit 1   # a new NLB's DNS name takes a few minutes to appear
# Requests for host A go to the eg-waf Gateway (shown as $GW in the commands below too).
a() { on_gw "${WAF_GW}" "$@"; }

step "0. TEG WAF policy, its generated Envoy patch, and the composer module"
why "TEG's own policy kind, attached to the whole Gateway eg-waf"
run kubectl -n platform get extendedsecuritypolicy waf -o jsonpath='{"target: "}{.spec.targetRefs[0].kind}{"/"}{.spec.targetRefs[0].name}{"  Accepted="}{.status.conditions[?(@.type=="Accepted")].status}{" ("}{.status.conditions[?(@.type=="Accepted")].message}{")"}'
check "ExtendedSecurityPolicy accepted" True "$(kubectl -n platform get extendedsecuritypolicy waf -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}')"
why "teg-envoy-gateway turns it into an EnvoyPatchPolicy that Envoy Gateway applies"
run kubectl -n platform get envoypatchpolicy
check "generated EnvoyPatchPolicy exists" yes "$(kubectl -n platform get envoypatchpolicy eg-waf-esp-waf.teg.tetrate.io >/dev/null 2>&1 && echo yes || echo no)"
require_module composer
why "Route-level policy accepted?"
run kubectl -n waf-demo get envoyextensionpolicy waf-route -o jsonpath='{.spec.dynamicModule[0].name}{" / "}{.spec.dynamicModule[0].filterName}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "A1. Gateway-level WAF: normal traffic passes"
why "Harmless GET with a query parameter"
check "GET /products?id=42" 200 "$(a code $A '/products?id=42')"
why "Harmless JSON POST"
check "POST JSON body" 200 "$(a code $A /orders -X POST -H 'Content-Type: application/json' -d '{"item":"book","qty":1}')"

step "A2. Gateway-level WAF: OWASP CRS blocks common attacks"
note "what a blocked client receives:"
why "Classic SQL injection: see what the client gets"
a resp $A "/products?id=1'%20OR%20'1'%3D'1"
why "SQL injection in the query string"
check "SQL injection in query"     403 "$(a code $A "/products?id=1'%20OR%20'1'%3D'1")"
why "Script tag in the query string (XSS), the TEG docs' example"
check "XSS in query"               403 "$(a code $A '/get?arg=%3Cscript%3Ealert(0)%3C%2Fscript%3E')"
why "../ path traversal in a parameter"
check "path traversal"             403 "$(a code $A '/download?file=..%2F..%2F..%2Fetc%2Fpasswd')"
why "Shell command chained onto a parameter"
check "remote command injection"   403 "$(a code $A '/ping?host=127.0.0.1%3Bcat%20%2Fetc%2Fpasswd')"
why "User agent of the sqlmap attack tool"
check "scanner user agent"         403 "$(a code $A / -A 'sqlmap/1.7')"
why "SQL injection in a form body"
check "SQL injection in form body" 403 "$(a code $A /login -X POST -d "user=admin'--&pass=x")"
why "/admin is blocked by the platform's rule 100001"
check "/admin blocked by platform rule 100001" 403 "$(a code $A /admin/users)"
note "Coraza log in the eg-waf Envoy: which rules matched (count, rule id, message):"
why "Read the WAF's decisions from the Envoy log"
cmd kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg-waf -c envoy --since=1m "| grep 'Coraza: Warning' | grep -o '[id ...] [msg ...]'"
sleep 2
kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg-waf -c envoy --since=2m --tail=-1 2>/dev/null \
  | grep -oE '\[id \\?"[0-9]+\\?"\].*\[msg \\?"[^"\\]*' | sed -E 's/\[id \\?"([0-9]+)\\?"\].*\[msg \\?"/\1  /' \
  | grep -vE '^(949110|949111|980170) ' | sort | uniq -c | sort -rn | out 10
WARN=$(kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg-waf -c envoy --since=2m --tail=-1 2>/dev/null | grep -c 'Coraza: Warning' || true)
check "Envoy logged 'Coraza: Warning' lines" yes "$([[ ${WARN:-0} -gt 0 ]] && echo yes || echo no)"

step "B. Route-level WAF (composer coraza-waf) on the shared Gateway"
why "Harmless request"
check "GET /products?id=42" 200 "$(code $B '/products?id=42')"
why "Same SQL injection, blocked by the route's own CRS"
check "SQL injection in query" 403 "$(code $B "/products?id=1'%20OR%20'1'%3D'1")"
why "The app team's own rule 100002: no ?debug parameter"
check "?debug blocked by app rule 100002" 403 "$(code $B '/products?debug=true')"
why "/admin is allowed here: rule 100001 is the eg-waf platform's, not this route's"
check "/admin passes on the route-level WAF" 200 "$(code $B /admin/users)"

step "C. The WAF applies only where it is attached"
why "Same attack on a host of the shared Gateway without a WAF"
check "same SQLi on tls.api-gateway.demo (no WAF)" 200 "$(code tls.api-gateway.demo "/products?id=1'%20OR%20'1'%3D'1")"

summary
