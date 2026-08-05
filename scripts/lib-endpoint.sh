#!/usr/bin/env bash
# Shared endpoint resolution. Sourced by the traffic scripts.
#
# WHY THIS IS NOT JUST `gateway.status.addresses[0]`:
# On RHOAI 3.4.2 the `data-science-gateway` Gateway publishes a CLUSTER-INTERNAL
# address:
#     data-science-gateway-data-science-gateway-class.openshift-ingress.svc.cluster.local
# which is unreachable from a laptop. External access is via the OpenShift Route
# that RHOAI provisions alongside it (reencrypt, host `rh-ai.apps.<domain>`).
#
# Sets: BASE_URL, GW_NAME, GW_NS
GW_NAME="${GW_NAME:-llm-audit-gateway}"
GW_NS="${GW_NS:-openshift-ingress}"

resolve_base_url() {
  # Explicit override always wins (useful with a port-forward).
  if [ -n "${BASE_URL:-}" ]; then
    echo "Endpoint : $BASE_URL  (from \$BASE_URL)" >&2
    return 0
  fi

  # 1. Preferred: the Route fronting the gateway service.
  local route_host svc
  svc=$(oc get gateway "$GW_NAME" -n "$GW_NS" \
          -o jsonpath='{.status.addresses[0].value}' 2>/dev/null | cut -d. -f1)
  route_host=$(oc get route -n "$GW_NS" -o json 2>/dev/null | jq -r --arg svc "$svc" '
      .items[]
      | select(.spec.to.name == $svc or (.metadata.name | test("llm-audit-gateway")))
      | .spec.host' 2>/dev/null | head -1)

  if [ -n "$route_host" ] && [ "$route_host" != "null" ]; then
    BASE_URL="https://${route_host}"
    echo "Endpoint : $BASE_URL  (via Route in $GW_NS)" >&2
    return 0
  fi

  # 2. Fall back to the Gateway address if it is externally resolvable.
  local addr proto
  addr=$(oc get gateway "$GW_NAME" -n "$GW_NS" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)
  proto=$(oc get gateway "$GW_NAME" -n "$GW_NS" -o jsonpath='{.spec.listeners[0].protocol}' 2>/dev/null)
  if [ -n "$addr" ] && [[ "$addr" != *".svc.cluster.local" ]]; then
    case "$proto" in HTTPS) BASE_URL="https://${addr}" ;; *) BASE_URL="http://${addr}" ;; esac
    echo "Endpoint : $BASE_URL  (Gateway status address)" >&2
    return 0
  fi

  cat >&2 <<EOM
ERROR: could not determine an externally reachable endpoint.

  Gateway $GW_NAME/$GW_NS address: ${addr:-<none>}
  (a *.svc.cluster.local address is internal only)

  No Route found in $GW_NS either. Use a port-forward instead:

    oc port-forward -n $GW_NS svc/\$(oc get svc -n $GW_NS -o name \\
      | grep data-science-gateway | head -1 | cut -d/ -f2) 8443:443

    BASE_URL=https://localhost:8443 $0
EOM
  return 1
}

# Confirms our model namespace is allowed to attach HTTPRoutes to the Gateway.
# RHOAI 3.4.2 ships the Gateway with a namespace *Selector* listing only
# openshift-ingress and redhat-ods-applications, so a model in any other
# namespace silently fails to route until the namespace is permitted.
check_route_attachment() {
  local ns="$1"
  local from
  from=$(oc get gateway "$GW_NAME" -n "$GW_NS" \
           -o jsonpath='{.spec.listeners[0].allowedRoutes.namespaces.from}' 2>/dev/null)
  [ "$from" = "All" ] && return 0

  if oc get gateway "$GW_NAME" -n "$GW_NS" -o json 2>/dev/null \
       | jq -e --arg ns "$ns" '
           .spec.listeners[0].allowedRoutes.namespaces.selector.matchExpressions[]?
           | select(.key == "kubernetes.io/metadata.name")
           | .values | index($ns)' >/dev/null 2>&1; then
    return 0
  fi

  cat >&2 <<EOM

WARNING: namespace '$ns' is NOT in the Gateway's allowedRoutes selector.
HTTPRoutes there will not attach and every request will 404 at the gateway.

Fix with:
  ./scripts/05-allow-namespace.sh $ns

EOM
  return 1
}
