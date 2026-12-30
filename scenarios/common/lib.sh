#!/usr/bin/env bash
# Shared helpers for the scenario test scripts. Source it: . ../common/lib.sh
#
#   GATEWAY_HOST  address of the shared Gateway platform/eg (auto-detected)
#   CA_CERT       demo CA that signed *.api-gateway.demo (from scenarios/00-quickstart/certs.sh)
#
# DNS for *.api-gateway.demo is not needed: requests are sent to the Gateway's
# load balancer with curl --connect-to, keeping the right SNI and Host header.

SCENARIOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # .../scenarios
REPO_ROOT="$(cd "${SCENARIOS_DIR}/.." && pwd)"                       # paths are displayed relative to this
GATEWAY_HOST="${GATEWAY_HOST:-$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')}"
CA_CERT="${CA_CERT:-${SCENARIOS_DIR}/00-quickstart/certs/ca.crt}"
[[ -n "${GATEWAY_HOST}" ]] || { echo "Gateway platform/eg has no address" >&2; exit 1; }
[[ -f "${CA_CERT}" ]] || { echo "Missing ${CA_CERT}; run scenarios/00-quickstart/certs.sh" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Showing what runs. Commands and their output go to stderr, so they still
# appear when a helper is called inside $(...). Set QUIET=1 to hide them.
#   $ curl ...      the command being run
#   | ...           (part of) its output
# In displayed curl commands, "curl https://<host>/..." is shorthand for
#   curl -sS --cacert $CA_CERT --connect-to <host>:443:$GATEWAY_HOST:443 https://<host>/...
# ---------------------------------------------------------------------------
QUIET="${QUIET:-0}"
OUT_LINES="${OUT_LINES:-8}"
_c_cmd=$'\033[36m'; _c_out=$'\033[2m'; _c_off=$'\033[0m'
[[ -t 2 ]] || { _c_cmd=; _c_out=; _c_off=; }

# _q ARG... -> args joined for display, quoted where needed, long JWTs shortened
_q() {
  local a s=""
  if [[ $# -eq 1 ]]; then s="$1"; else
    for a in "$@"; do
      if [[ "$a" =~ ^[A-Za-z0-9_./:=%@,+-]+$ || "$a" == "| "* || "$a" == "&&" || "$a" == "&" ]]; then s+=" $a"
      elif [[ "$a" != *[\"\$\`\\]* ]]; then s+=" \"$a\""
      else s+=" '${a//\'/\'\\\'\'}'"; fi
    done
  fi
  s="${s# }"; s="${s//${GATEWAY_HOST}/\$GW}"
  local v; for v in ${MASK_VARS:-}; do [[ -n "${!v:-}" ]] && s="${s//${!v}/\$$v}"; done
  printf '%s' "$s" | sed -E 's/(eyJ[A-Za-z0-9_-]{6})[A-Za-z0-9._-]{20,}/\1…/g'
}
# MASK_VARS="A B": values of these variables are displayed as $A, $B (e.g. tokens)
# why TEXT      - one-line comment printed just above the next command shown
WHY=""
why() { WHY="$*"; }
# cmd ARG...    - print a command line (not run), preceded by the pending why comment
cmd() {
  if [[ "$QUIET" != 1 ]]; then
    if [[ -n "$WHY" ]]; then
      [[ "$_NOTED" == 1 ]] || echo >&2
      printf '    %s# %s%s\n' "$_c_cmd" "$WHY" "$_c_off" >&2
    fi
    printf '    %s$ %s%s\n' "$_c_cmd" "$(_q "$@")" "$_c_off" >&2
  fi
  WHY=""; _NOTED=0
}
# note TEXT     - print an explanatory line in the command stream
_NOTED=0   # 1 right after a note, so the next comment sticks to it (no blank line between)
note() { [[ "$QUIET" == 1 ]] || printf '\n    %s# %s%s\n' "$_c_cmd" "$*" "$_c_off" >&2; _NOTED=1; }
# out [N]       - print stdin as output, first N lines (default OUT_LINES)
out() {
  [[ "$QUIET" == 1 ]] && { cat >/dev/null; return; }
  local n="${1:-$OUT_LINES}" lines total
  lines=$(cat); [[ -z "$lines" ]] && return
  total=$(printf '%s\n' "$lines" | wc -l | tr -d ' ')
  printf '%s\n' "$lines" | head -n "$n" | sed "s/^/    ${_c_out}| /; s/\$/${_c_off}/" >&2
  (( total > n )) && printf '    %s| ... (%d more lines)%s\n' "$_c_out" $((total - n)) "$_c_off" >&2
  return 0
}
# show TEXT [N] - print a captured value as output
show() { _NOTED=0; printf '%s\n' "$1" | out "${2:-$OUT_LINES}"; }
# run CMD...    - print a command, run it, print its output (stdout+stderr)
run() { cmd "$@"; local o rc; o=$("$@" 2>&1); rc=$?; show "$o"; return $rc; }

if [[ "$QUIET" != 1 && -z "${_LIB_BANNER:-}" ]]; then
  export _LIB_BANNER=1
  printf 'GW=%s   (address of Gateway platform/eg)\n' "${GATEWAY_HOST}" >&2
  printf 'In the commands below, "curl https://<host>/..." stands for:\n  curl -sS --cacert %s --connect-to <host>:443:$GW:443 https://<host>/...\n' "${CA_CERT#${REPO_ROOT}/}" >&2
fi

# hcurl HOST PATH [curl args...]  - HTTPS request through the Gateway (shown as a command)
hcurl() {
  local host="$1" path="$2"; shift 2
  cmd curl "$@" "https://${host}${path}"
  _hcurl "$host" "$path" "$@"
}
_hcurl() {  # same, never displayed
  local host="$1" path="$2"; shift 2
  curl -sS --max-time 15 --cacert "${CA_CERT}" --connect-to "${host}:443:${GATEWAY_HOST}:443" "$@" "https://${host}${path}"
}

# code HOST PATH [curl args...]   - just the HTTP status code
code() { cmd curl "${@:3}" -o /dev/null -w '%{http_code}' "https://$1$2"; _hcurl "$1" "$2" -o /dev/null -w '%{http_code}' "${@:3}"; }

# pods HOST PATH N [curl args...] - send N requests, count responses per backend pod
pods() {
  local host="$1" path="$2" n="$3"; shift 3
  cmd for i in "1..${n}:" curl "$@" "https://${host}${path}" '| jq .pod'
  for _ in $(seq "${n}"); do _hcurl "${host}" "${path}" "$@" | jq -r '.pod // "non-json"'; done | sort | uniq -c
}

# resp HOST PATH [curl args...] - make a request and show the status line, the
#   response headers matching $RESP_HEADERS (regex, default none) and the body start
resp() {
  local r; r=$(hcurl "$1" "$2" -D - "${@:3}" | tr -d '\r')
  show "$(echo "$r" | grep -iE "^(HTTP/${RESP_HEADERS:+|${RESP_HEADERS}})"; echo "$r" | sed '1,/^$/d')" "${RESP_LINES:-5}"
}

# require_module NAME - stop early if TEG doesn't load dynamic module NAME. TEG
#   enables its modules fleet-wide in the EnvoyGateway config (envoyProxy.dynamicModules).
require_module() {
  local mods; mods=$(kubectl -n envoy-gateway-system get configmap envoy-gateway-config -o jsonpath='{.data.envoy-gateway\.yaml}' \
    | awk '/^envoyProxy:/{e=1} e&&/^[^ ]/&&!/^envoyProxy:/{e=0} e&&/^  dynamicModules:/{d=1;next} d&&/^  [^ -]/{d=0} d&&/name:/{print $NF}' | tr '\n' ' ')
  why "Which dynamic modules does TEG load into every Envoy (fleet config)?"
  cmd kubectl -n envoy-gateway-system get configmap envoy-gateway-config "| grep -A6 dynamicModules"
  show "${mods:-<none>}"
  [[ " $mods " == *" $1 "* ]] && return 0
  printf '\n  \033[31mTEG does not load dynamic module "%s".\033[0m Check gateway-helm.config.envoyGateway.envoyProxy.dynamicModules in the TEG chart values.\n' "$1" >&2
  exit 1
}

# gw NAME - address of Gateway platform/NAME (for scenarios that use another Gateway)
gw() { kubectl -n platform get gateway "$1" -o jsonpath='{.status.addresses[0].value}'; }
# wait_dns NAME [SECONDS] - wait until a new load balancer's DNS name resolves (default 300 s)
wait_dns() {
  local end=$(( $(date +%s) + ${2:-300} ))
  until python3 -c "import socket,sys; socket.gethostbyname(sys.argv[1])" "$1" 2>/dev/null; do
    (( $(date +%s) > end )) && { echo "DNS name $1 does not resolve yet" >&2; return 1; }
    sleep 10
  done
}
# on_gw ADDRESS CMD... - run a helper (hcurl, code, resp, ...) against another Gateway
on_gw() { local GATEWAY_HOST="$1"; shift; "$@"; }

PASS=0; FAIL=0
# check "description" EXPECTED ACTUAL
check() {
  WHY=""; _NOTED=0
  if [[ "$2" == "$3" ]]; then
    printf '  \033[32mPASS\033[0m %s (got %s)\n' "$1" "$3"; PASS=$((PASS + 1))
  else
    printf '  \033[31mFAIL\033[0m %s (expected %s, got %s)\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1))
  fi
}
step() { WHY=""; _NOTED=0; printf '\n\033[1m%s\033[0m\n' "$*"; }
summary() { printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"; [[ "${FAIL}" -eq 0 ]]; }
