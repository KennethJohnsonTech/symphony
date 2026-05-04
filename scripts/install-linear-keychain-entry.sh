#!/usr/bin/env bash
set -euo pipefail

service="${LINEAR_KEYCHAIN_SERVICE:-LINEAR_API_KEY}"
account="${USER:-leadquest}"

if ! command -v security >/dev/null 2>&1; then
  echo "macOS security CLI is required." >&2
  exit 1
fi

printf "Linear API token for Keychain service %s: " "$service" >&2
IFS= read -rs token
printf "\n" >&2

if [ -z "$token" ]; then
  echo "No token provided." >&2
  exit 1
fi

security add-generic-password -a "$account" -s "$service" -w "$token" -U >/dev/null
echo "Stored Linear token in Keychain service ${service}."
