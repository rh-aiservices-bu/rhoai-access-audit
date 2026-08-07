#!/usr/bin/env bash
set -euo pipefail

# Derive Keycloak URL from the cluster-config ConfigMap if not set in env.
KEYCLOAK_URL=${KEYCLOAK_URL:-""}
if [[ -z "$KEYCLOAK_URL" ]]; then
  HOSTNAME=$(oc get configmap llm-auth-cluster-config -n keycloak \
    -o jsonpath='{.data.keycloakHostname}' 2>/dev/null || true)
  if [[ -z "$HOSTNAME" ]]; then
    echo "ERROR: set KEYCLOAK_URL or apply cluster-config.yaml first." >&2
    exit 1
  fi
  KEYCLOAK_URL="https://${HOSTNAME}"
fi

REALM="llm-auth"
CLIENT_ID="llm-client"
BASE_URL=$(oc get llminferenceservice chat-model -n llm-audit-demo \
  -o jsonpath='{.status.addresses[?(@.name=="gateway-external")].url}' | sed 's|/llm-audit-demo/chat-model||')

PASS=0
FAIL=0

get_token() {
  local user=$1
  curl -sf -X POST \
    "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
    -d "grant_type=password&client_id=${CLIENT_ID}&username=${user}&password=password" \
    | jq -r .access_token
}

call_model() {
  local token=$1
  local model=$2
  curl -s -o /dev/null -w "%{http_code}" \
    -X POST "${BASE_URL}/llm-audit-demo/${model}/v1/chat/completions" \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}],\"max_tokens\":5}"
}

check() {
  local user=$1
  local model=$2
  local want=$3
  local token=$4
  local got
  got=$(call_model "$token" "$model")
  if [[ "$got" == "$want" ]]; then
    echo "  [PASS] ${model}: HTTP ${got}"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] ${model}: got HTTP ${got}, expected ${want}"
    FAIL=$((FAIL + 1))
  fi
}

echo "================================================"
echo " Keycloak auth test — chat-model + code-model"
echo "================================================"

# alice — both models
echo ""
echo "--- alice (expects 200/200) ---"
TOKEN=$(get_token alice)
check alice chat-model 200 "$TOKEN"
check alice code-model 200 "$TOKEN"

# bob — chat-model only
echo ""
echo "--- bob (expects 200/403) ---"
TOKEN=$(get_token bob)
check bob chat-model 200 "$TOKEN"
check bob code-model 403 "$TOKEN"

# carol — neither model
echo ""
echo "--- carol (expects 403/403) ---"
TOKEN=$(get_token carol)
check carol chat-model 403 "$TOKEN"
check carol code-model 403 "$TOKEN"

echo ""
echo "================================================"
echo " Results: ${PASS} passed, ${FAIL} failed"
echo "================================================"
