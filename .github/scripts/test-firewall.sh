#!/bin/bash
# Check that init-firewall.sh blocks what it should, and that it fails closed.
# Usage: test-firewall.sh <image>
set -euo pipefail

IMAGE="${1:?usage: test-firewall.sh <image>}"

# CI runners share addresses, so anonymous calls to the GitHub API can be rate
# limited. Fetch the address list here, with a token if there is one, as a spare
# for the container. The token itself never enters the container.
META_FILE="$(mktemp)"
NETWORK=""
cleanup() {
  rm -f "$META_FILE"
  if [ -n "$NETWORK" ]; then docker network rm "$NETWORK" >/dev/null; fi
}
trap cleanup EXIT
curl -fsS --retry 3 ${GH_TOKEN:+-H "Authorization: Bearer $GH_TOKEN"} \
  https://api.github.com/meta > "$META_FILE"
chmod 644 "$META_FILE"

docker run --rm -i --cap-add=NET_ADMIN --cap-add=NET_RAW --user root \
  -v "$META_FILE:/tmp/meta.json:ro" "$IMAGE" bash -s <<'IN_CONTAINER'
set -uo pipefail
failures=0
check() { # check <description> <command...>
  local name="$1"; shift
  if "$@"; then echo "ok   - $name"; else echo "FAIL - $name"; failures=$((failures + 1)); fi
}
reachable() { curl -s -o /dev/null --connect-timeout 5 --max-time 10 "$1"; }
blocked() { ! reachable "$1"; }
run_firewall() { bash /usr/local/bin/init-firewall.sh > /tmp/firewall.log 2>&1; }
fails() { ! "$@"; }

# Wrappers come first in PATH. NO_RESOLVE names a domain that dig cannot find.
# If GitHub answers but has rate limited us, curl returns the spare list. The
# request itself still has to get through the firewall.
mkdir -p /tmp/bin
cat > /tmp/bin/dig <<'DIG'
#!/bin/bash
for arg in "$@"; do [ "$arg" = "${NO_RESOLVE:-}" ] && exit 0; done
exec /usr/bin/dig "$@"
DIG
cat > /tmp/bin/curl <<'CURL'
#!/bin/bash
case "$*" in *api.github.com/meta*) ;; *) exec /usr/bin/curl "$@" ;; esac
out=$(/usr/bin/curl "$@") || exit $?
if jq -e .web <<< "$out" >/dev/null 2>&1; then echo "$out"; exit 0; fi
echo "NOTE: rate limited by GitHub, using the spare address list" >&2
cat /tmp/meta.json
CURL
chmod +x /tmp/bin/*
export PATH="/tmp/bin:$PATH"

check "example.com is reachable before setup" reachable https://example.com

echo "# a required domain cannot be resolved"
export NO_RESOLVE=api.anthropic.com
check "setup fails" fails run_firewall
check "example.com is blocked" blocked https://example.com

echo "# an optional domain is gone, run again after the failure"
export NO_RESOLVE=sentry.io
check "setup succeeds" run_firewall
grep -E 'NOTE|WARNING|ERROR' /tmp/firewall.log
check "example.com is blocked" blocked https://example.com
check "api.anthropic.com is reachable" reachable https://api.anthropic.com

echo "# nothing is wrong, run on top of working rules"
unset NO_RESOLVE
check "setup succeeds" run_firewall
check "example.com is blocked" blocked https://example.com
check "registry.npmjs.org is reachable" reachable https://registry.npmjs.org

if [ "$failures" -gt 0 ]; then
  echo "--- last firewall log"; tail -n 20 /tmp/firewall.log
  exit 1
fi
IN_CONTAINER

echo "# user-defined network with IPv6, where Docker runs its own DNS server"
NETWORK="firewall-test-$$"
docker network create --ipv6 "$NETWORK" >/dev/null
# shellcheck disable=SC2016 # expanded inside the container
docker run --rm --cap-add=NET_ADMIN --cap-add=NET_RAW --user root --network "$NETWORK" "$IMAGE" bash -c '
  curl() { command curl -s -o /dev/null --connect-timeout 5 --max-time 10 "$@"; }
  grep -q . /proc/net/if_inet6 || { echo "FAIL - the container has IPv6"; exit 1; }
  # The rate limit can also hit here, so a failed setup is fine as long as it is closed.
  if /usr/local/bin/init-firewall.sh > /tmp/firewall.log 2>&1; then
    curl https://api.anthropic.com || { echo "FAIL - api.anthropic.com is reachable"; exit 1; }
    echo "ok   - api.anthropic.com is reachable"
  else
    grep ERROR /tmp/firewall.log
  fi
  if curl https://example.com; then echo "FAIL - example.com is blocked"; exit 1; fi
  echo "ok   - example.com is blocked"
  ip6tables -S OUTPUT | grep -qx -- "-P OUTPUT DROP" || { echo "FAIL - IPv6 is closed"; exit 1; }
  echo "ok   - IPv6 is closed"
'

echo "# no network capabilities"
if out=$(docker run --rm "$IMAGE" sudo /usr/local/bin/init-firewall.sh 2>&1); then
  echo "FAIL - setup fails"; exit 1
fi
grep -q "NOT sandboxed" <<< "$out" || { echo "FAIL - says that it is not sandboxed"; echo "$out"; exit 1; }
echo "ok   - setup fails and says that it is not sandboxed"
