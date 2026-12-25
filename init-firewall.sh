#!/bin/bash
set -euo pipefail # Exit on error, undefined vars, and pipeline failures
IFS=$'\n\t' # Stricter word splitting

# This script fails closed. Outbound traffic is blocked before anything that can
# fail (DNS lookups, the GitHub API), and allowed destinations are added after.
# If any step fails, the EXIT trap cuts all traffic except loopback.

has_ipv6() {
  # Read the file. Files in /proc always report a size of 0, so -s cannot be used.
  grep -q . /proc/net/if_inet6 2>/dev/null
}

set_drop_policies() {
  iptables -P INPUT DROP
  iptables -P FORWARD DROP
  iptables -P OUTPUT DROP
  if has_ipv6; then
    ip6tables -P INPUT DROP
    ip6tables -P FORWARD DROP
    ip6tables -P OUTPUT DROP
  fi
}

on_exit() {
  local status=$?
  if [ "$status" -eq 0 ]; then
    return
  fi
  if set_drop_policies 2>/dev/null && iptables -F; then
    iptables -A INPUT -i lo -j ACCEPT
    iptables -A OUTPUT -o lo -j ACCEPT
    echo "ERROR: Firewall setup failed. All outbound traffic is now BLOCKED." >&2
    echo "Fix the problem above and run this script again." >&2
  else
    echo "ERROR: Could not change firewall rules. This container is NOT sandboxed." >&2
    echo "Start it with --cap-add=NET_ADMIN --cap-add=NET_RAW." >&2
  fi
  exit "$status"
}
trap on_exit EXIT

resolve() {
  dig +noall +answer A "$1" | awk '$4 == "A" {print $5}'
}

# 1. Block by default BEFORE anything that can fail
set_drop_policies

# 2. Extract Docker DNS info BEFORE any flushing
DOCKER_DNS_RULES=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

# Flush existing rules and delete existing ipsets
iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X
ipset destroy allowed-domains 2>/dev/null || true

# 3. Selectively restore ONLY internal Docker DNS resolution
if [ -n "$DOCKER_DNS_RULES" ]; then
  echo "Restoring Docker DNS rules..."
  iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
  iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
  echo "$DOCKER_DNS_RULES" | xargs -L 1 iptables -t nat
else
  echo "No Docker DNS rules to restore"
fi

# Allow outbound DNS
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
# Allow inbound DNS responses
iptables -A INPUT -p udp --sport 53 -j ACCEPT
# Allow outbound SSH
iptables -A OUTPUT -p tcp --dport 22 -j ACCEPT
# Allow inbound SSH responses
iptables -A INPUT -p tcp --sport 22 -m state --state ESTABLISHED -j ACCEPT
# Allow localhost
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
# Allow replies to approved traffic
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

# The allowlist holds IPv4 addresses only, so IPv6 stays closed except loopback.
# REJECT makes clients fall back to IPv4 at once instead of timing out.
if has_ipv6; then
  ip6tables -F
  ip6tables -A INPUT -i lo -j ACCEPT
  ip6tables -A OUTPUT -o lo -j ACCEPT
  ip6tables -A OUTPUT -j REJECT
fi

# Create ipset with CIDR support. Destinations work as soon as they are added.
ipset create allowed-domains hash:net
iptables -A OUTPUT -m set --match-set allowed-domains dst -j ACCEPT

# Fetch GitHub meta information and aggregate + add their IP ranges. Only the
# API address itself is reachable at this point.
echo "Fetching GitHub IP ranges..."
gh_api_ips=$(resolve api.github.com)
if [ -z "$gh_api_ips" ]; then
  echo "ERROR: Failed to resolve api.github.com"
  exit 1
fi
while read -r ip; do
  ipset add -exist allowed-domains "$ip"
done < <(echo "$gh_api_ips")

gh_ranges=$(curl -s --connect-timeout 10 --max-time 30 \
  --resolve "api.github.com:443:$(echo "$gh_api_ips" | paste -sd, -)" \
  https://api.github.com/meta)
if [ -z "$gh_ranges" ]; then
  echo "ERROR: Failed to fetch GitHub IP ranges"
  exit 1
fi

if ! echo "$gh_ranges" | jq -e '.web and .api and .git' >/dev/null; then
  echo "ERROR: GitHub API response missing required fields"
  exit 1
fi

echo "Processing GitHub IPs..."
while read -r cidr; do
  if [[ ! "$cidr" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,2}$ ]]; then
    echo "ERROR: Invalid CIDR range from GitHub meta: $cidr"
    exit 1
  fi
  echo "Adding GitHub range $cidr"
  ipset add -exist allowed-domains "$cidr"
done < <(echo "$gh_ranges" | jq -r '(.web + .api + .git)[]' | aggregate -q)

# Resolve and add other allowed domains. Claude Code cannot work without the
# Anthropic API, so that one is required. A missing optional domain only means
# that it stays blocked.
for domain in \
  "api.anthropic.com" \
  "registry.npmjs.org" \
  "sentry.io" \
  "statsig.com" \
  "marketplace.visualstudio.com" \
  "vscode.blob.core.windows.net" \
  "update.code.visualstudio.com"; do
  echo "Resolving $domain..."
  ips=$(resolve "$domain" || true)
  if [ -z "$ips" ]; then
    if [ "$domain" = "api.anthropic.com" ]; then
      echo "ERROR: Failed to resolve $domain"
      exit 1
    fi
    echo "WARNING: Failed to resolve $domain, it stays blocked"
    continue
  fi

  while read -r ip; do
    if [[ ! "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
      echo "ERROR: Invalid IP from DNS for $domain: $ip"
      exit 1
    fi
    echo "Adding $ip for $domain"
    ipset add -exist allowed-domains "$ip"
  done < <(echo "$ips")
done

# Get host IP from default route
HOST_IP=$(ip route | grep default | cut -d" " -f3)
if [ -z "$HOST_IP" ]; then
  echo "ERROR: Failed to detect host IP"
  exit 1
fi

HOST_NETWORK=$(echo "$HOST_IP" | sed "s/\.[0-9]*$/.0\/24/")
echo "Host network detected as: $HOST_NETWORK"
iptables -A INPUT -s "$HOST_NETWORK" -j ACCEPT
iptables -A OUTPUT -d "$HOST_NETWORK" -j ACCEPT

# Explicitly REJECT all other outbound traffic for immediate feedback
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

echo "Firewall configuration complete"
echo "Verifying firewall rules..."
if curl --connect-timeout 5 https://example.com >/dev/null 2>&1; then
  echo "ERROR: Firewall verification failed - was able to reach https://example.com"
  exit 1
else
  echo "Firewall verification passed - unable to reach https://example.com as expected"
fi

# Verify GitHub API access
if ! curl --connect-timeout 5 https://api.github.com/zen >/dev/null 2>&1; then
  echo "ERROR: Firewall verification failed - unable to reach https://api.github.com"
  exit 1
else
  echo "Firewall verification passed - able to reach https://api.github.com as expected"
fi
