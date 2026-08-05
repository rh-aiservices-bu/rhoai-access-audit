#!/usr/bin/env bash
# The live moment for the demo.
#
# Revokes alice's entitlement to code-model, waits for the exporter to notice,
# proves the 200 has become a 403, then restores it. Watch these panels:
#
#   ENTITLEMENT matrix              alice/code-model flips ALLOWED -> DENIED
#   Entitlement drift               a row appears
#   Requests REJECTED               ticks up
#   ACCESS matrix                   UNCHANGED — historical traffic is still there,
#                                   which is exactly why an access matrix is not
#                                   an entitlement matrix
#
# Alert LLMEntitlementChanged fires on the same condition.
set -uo pipefail

MODEL_NS="${MODEL_NS:-llm-audit-demo}"
MON_NS="${MON_NS:-llm-audit-monitoring}"
BINDING=code-model-consumers
WAIT="${WAIT:-40}"

BACKUP=$(mktemp /tmp/rolebinding-backup.XXXXXX.yaml)
cleanup_note() {
  echo
  echo "If this script was interrupted, restore with:"
  echo "  oc apply -f $BACKUP"
}
trap cleanup_note ERR

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

# shellcheck source=scripts/lib-endpoint.sh
. "$(dirname "$0")/lib-endpoint.sh"
resolve_base_url >/dev/null 2>&1 || { echo "ERROR: no reachable endpoint; see lib-endpoint.sh" >&2; exit 1; }

probe() {
  local user="$1" ns="$2" model="$3"
  local tok code
  tok=$(oc create token "$user" -n "$ns" --duration=10m)
  code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 60 \
    "${BASE_URL}/${MODEL_NS}/${model}/v1/chat/completions" \
    -H "Authorization: Bearer ${tok}" -H 'Content-Type: application/json' \
    -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":10,\"stream\":false}")
  echo "$code"
}

entitlement() {
  # Read via the Prometheus Route: the prom/prometheus image has no wget/curl,
  # and Pushgateway has no Route of its own.
  local host out
  host=$(oc get route prometheus -n "$MON_NS" -o jsonpath='{.spec.host}' 2>/dev/null)
  if [ -z "$host" ]; then echo "    (no prometheus route)"; return; fi
  out=$(curl -sk -G "https://${host}/api/v1/query" \
          --data-urlencode 'query=llm_entitlement{model="code-model"}' --max-time 20 2>/dev/null \
        | jq -r '.data.result[]
                 | select(.metric.user | test("alice"))
                 | "    \(.metric.user) -> \(.metric.model): \(if .value[1]=="1" then "ALLOWED" else "DENIED" end)"' 2>/dev/null)
  if [ -n "$out" ]; then echo "$out"; else echo "    (no sample yet)"; fi
}

step "Baseline — alice should reach code-model"
echo "  HTTP $(probe alice tenant-premium code-model)   (expect 200)"
entitlement

step "Backing up and deleting RoleBinding $BINDING"
oc get rolebinding "$BINDING" -n "$MODEL_NS" -o yaml > "$BACKUP"
# Strip server-side fields so the restore applies cleanly.
oc get rolebinding "$BINDING" -n "$MODEL_NS" -o json \
  | jq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp,
            .metadata.generation, .metadata.managedFields)' > "${BACKUP}.json"
mv "${BACKUP}.json" "$BACKUP"
oc delete rolebinding "$BINDING" -n "$MODEL_NS"
echo "  backup: $BACKUP"

step "Immediate effect — authorization is live, no restart, no cache"
echo "  HTTP $(probe alice tenant-premium code-model)   (expect 403)"

step "Waiting ${WAIT}s for the entitlement exporter to re-sweep"
sleep "$WAIT"
entitlement
echo
echo "  Look at Grafana now:"
echo "    ENTITLEMENT matrix -> alice/code-model is red DENIED"
echo "    Entitlement drift  -> a row for alice/code-model"
echo
read -r -p "  Press Enter to restore the binding..." _ || true

step "Restoring"
oc apply -f "$BACKUP"
echo "  HTTP $(probe alice tenant-premium code-model)   (expect 200)"
echo
echo "Waiting ${WAIT}s for the matrix to go green again..."
sleep "$WAIT"
entitlement
rm -f "$BACKUP"
echo
echo "Done. Note the ACCESS matrix never changed — it records what happened,"
echo "not what is permitted. You need both panels to answer the question."
