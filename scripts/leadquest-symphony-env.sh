#!/usr/bin/env bash
set -euo pipefail

load_linear_api_key() {
  if [ -n "${LINEAR_API_KEY:-}" ]; then
    export LINEAR_API_KEY
    return 0
  fi

  if ! command -v security >/dev/null 2>&1; then
    return 1
  fi

  local services=()
  if [ -n "${LINEAR_KEYCHAIN_SERVICE:-}" ]; then
    services+=("$LINEAR_KEYCHAIN_SERVICE")
  fi
  services+=(
    "LINEAR_API_KEY"
    "linear-api-key"
    "Linear API Key"
    "com.linear.api-key"
  )

  local service secret
  for service in "${services[@]}"; do
    if secret="$(security find-generic-password -s "$service" -w 2>/dev/null)" && [ -n "$secret" ]; then
      export LINEAR_API_KEY="$secret"
      export LINEAR_KEYCHAIN_SERVICE_RESOLVED="$service"
      return 0
    fi
  done

  return 1
}

require_linear_api_key() {
  if ! load_linear_api_key; then
    cat >&2 <<'EOF'
Missing LINEAR_API_KEY.

Set it for the current shell:
  export LINEAR_API_KEY=...

Or store it in Keychain under service LINEAR_API_KEY:
  security add-generic-password -a "$USER" -s LINEAR_API_KEY -w '<token>' -U

If your Keychain item uses another service name:
  export LINEAR_KEYCHAIN_SERVICE='<service-name>'
EOF
    return 1
  fi
}
