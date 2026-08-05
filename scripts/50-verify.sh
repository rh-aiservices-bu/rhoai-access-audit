#!/usr/bin/env bash
# Post-apply verification. Confirms every layer is actually Enforced and that
# the metrics the dashboard needs are really present in Prometheus.
set -uo pipefail

G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; B=$'\033[1m'; N=$'\033[0m'
pass()  { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
fail()  { printf '  %s✗%s %s\n' "$R" "$N" "$*"; }
warn()  { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }
head_() { printf '\n%s%s%s\n' "$B" "$*" "$N"; }

MODEL_NS="${MODEL_NS:-llm-audit-demo}"
MON_NS="${MON_NS:-llm-audit-monitoring}"

head_ "Models"
MODELS=$(oc get llminferenceservice -n "$MODEL_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
if [ -z "$MODELS" ]; then
  fail "no LLMInferenceServices in $MODEL_NS"
else
  for m in $MODELS; do
    READY=$(oc get llminferenceservice "$m" -n "$MODEL_NS" \
              -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
    AUTH=$(oc get llminferenceservice "$m" -n "$MODEL_NS" \
             -o jsonpath='{.metadata.annotations.security\.opendatahub\.io/enable-auth}' 2>/dev/null)
    if [ "$READY" = "True" ]; then
      pass "$m Ready"
    else
      # Expected on RHOAI 3.4.2: the InferencePool readiness gate never closes
      # because no gateway controller writes InferencePool status.parents.
      # Traffic is unaffected. See the comment in 02-models/chat-model.yaml.
      warn "$m Ready=${READY:-<none>} — expected; judge by HTTPRoute + a real request"
      RT_OK=$(oc get httproute "${m}-kserve-route" -n "$MODEL_NS" \
        -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
      [ "$RT_OK" = "True" ] && pass "  $m HTTPRoute Accepted=True (this is the one that matters)" \
                            || fail "  $m HTTPRoute Accepted=$RT_OK"
    fi
    [ "$AUTH" = "true" ] && pass "$m auth enabled" || fail "$m enable-auth='$AUTH' (must be 'true')"
  done
fi

head_ "HTTPRoutes (the TokenRateLimitPolicy targets these by name)"
ROUTES=$(oc get httproute -n "$MODEL_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
if [ -z "$ROUTES" ]; then
  fail "no HTTPRoutes — check that router.route and router.gateway are set on the models"
else
  for r in $ROUTES; do pass "$r"; done
fi

head_ "Policy enforcement"
check_policy() {
  local kind="$1" name="$2" ns="$3"
  local acc enf msg
  acc=$(oc get "$kind" "$name" -n "$ns" -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)
  enf=$(oc get "$kind" "$name" -n "$ns" -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null)
  if [ -z "$acc" ] && [ -z "$enf" ]; then
    if oc get "$kind" "$name" -n "$ns" >/dev/null 2>&1; then
      warn "$kind/$name exists but reports no Accepted/Enforced condition yet"
    else
      fail "$kind/$name not found in $ns"
    fi
    return
  fi
  if [ "$enf" = "True" ]; then
    pass "$kind/$name Accepted=$acc Enforced=$enf"
  else
    fail "$kind/$name Accepted=$acc Enforced=${enf:-<unset>}"
    msg=$(oc get "$kind" "$name" -n "$ns" \
            -o jsonpath='{.status.conditions[?(@.type=="Enforced")].message}' 2>/dev/null)
    [ -n "$msg" ] && echo "      reason: $msg"
  fi
}

check_policy authpolicy llm-audit-gateway-authn openshift-ingress
for m in $MODELS; do
  oc get tokenratelimitpolicy "${m}-token-limits" -n "$MODEL_NS" >/dev/null 2>&1 && \
    check_policy tokenratelimitpolicy "${m}-token-limits" "$MODEL_NS"
done
if oc get crd telemetrypolicies.extensions.kuadrant.io >/dev/null 2>&1; then
  check_policy telemetrypolicy llm-audit-attribution openshift-ingress
else
  warn "TelemetryPolicy CRD absent — per-user metric labels unavailable (expected; see preflight)"
fi

head_ "Prometheus reachability"
# Queried through the Route rather than `oc exec ... wget`: the prom/prometheus
# image is a minimal base and does not reliably ship wget or curl.
PROM_HOST=$(oc get route prometheus -n "$MON_NS" -o jsonpath='{.spec.host}' 2>/dev/null)
PROM=""
if [ -z "$PROM_HOST" ]; then
  fail "prometheus route not found — cannot query metrics"
else
  PROM="https://$PROM_HOST"
  if curl -sk --max-time 15 "$PROM/-/ready" >/dev/null 2>&1; then
    pass "$PROM"
  else
    warn "$PROM not answering yet (Prometheus may still be starting)"
  fi
fi

# GET with --data-urlencode so PromQL braces/quotes/brackets encode correctly.
promq() {
  [ -z "$PROM" ] && return 1
  curl -sk -G "$PROM/api/v1/query" --data-urlencode "query=$1" --max-time 20 2>/dev/null
}

head_ "Entitlement matrix (expected: alice 2 ALLOWED, bob 1, carol 0)"
if ! oc get deploy entitlement-exporter -n "$MON_NS" >/dev/null 2>&1; then
  fail "entitlement-exporter not deployed"
else
  READY=$(oc get deploy entitlement-exporter -n "$MON_NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [ "${READY:-0}" -ge 1 ] && pass "exporter running" || fail "exporter not ready"
  echo "      last log line: $(oc logs deploy/entitlement-exporter -n "$MON_NS" --tail=1 2>/dev/null)"
  echo
  echo "      current entitlements (read via Prometheus, so this also proves the scrape works):"
  OUT=$(promq 'llm_entitlement' | jq -r '
          .data.result[]
          | "        \(.metric.user)  \(.metric.model)  \(if .value[1]=="1" then "ALLOWED" else "DENIED" end)"' 2>/dev/null | sort)
  if [ -n "$OUT" ]; then echo "$OUT"; else warn "no llm_entitlement series yet (exporter sweeps every 30s)"; fi
fi

head_ "Prometheus scrape targets"
TARGETS=""
[ -n "$PROM" ] && TARGETS=$(curl -sk "$PROM/api/v1/targets?state=any" --max-time 20 2>/dev/null)
if [ -z "$TARGETS" ]; then
  fail "could not query Prometheus targets"
else
  echo "$TARGETS" | jq -r '.data.activeTargets[]
      | "  \(if .health == "up" then "UP  " else "DOWN" end) \(.labels.job)  \(.scrapeUrl)\(if .lastError != "" then "  [\(.lastError)]" else "" end)"' 2>/dev/null \
    || echo "$TARGETS" | head -c 400
  echo
  DOWN=$(echo "$TARGETS" | jq -r '[.data.activeTargets[] | select(.health != "up")] | length' 2>/dev/null)
  if [ "${DOWN:-0}" -gt 0 ]; then
    warn "$DOWN target(s) not UP — if limitador/authorino are down, fix the namespaces and port-name regexes in 05-monitoring/prometheus-config.yaml (run 00-preflight.sh for the real names)"
  else
    pass "all targets UP"
  fi
fi

head_ "Metrics the dashboard depends on"
q() {
  local label="$1" expr="$2" note="${3:-}"
  local n
  n=$(promq "$expr" | jq -r '.data.result | length' 2>/dev/null)
  if [ "${n:-0}" -gt 0 ]; then
    pass "$label — $n series"
  else
    warn "$label — 0 series ${note:+($note)}"
  fi
}
q "llm_entitlement"                  'llm_entitlement'                       "exporter not pushing yet"
q "authorized_calls"                 'authorized_calls'                      "no allowed traffic yet — run 10-drive-traffic.sh"
q "authorized_hits"                  'authorized_hits'                       "no metered tokens yet"
q "limited_calls"                    'limited_calls'                         "no 429s yet — expected until a quota is hit"
q "auth decision counters"           'auth_server_authconfig_response_status' "Authorino scrape target is probably wrong"
q "authorized_calls WITH user label" 'authorized_calls{user!=""}'            "TelemetryPolicy not applied/enforced — the per-user panels will be EMPTY"

head_ "Dashboard"
HOST=$(oc get route grafana-secure -n "$MON_NS" -o jsonpath='{.spec.host}' 2>/dev/null)
if [ -n "$HOST" ]; then
  pass "https://$HOST  (admin/admin)"
  echo '      -> "LLM Access Audit — who reached which model"'
else
  fail "grafana route not found"
fi
echo
