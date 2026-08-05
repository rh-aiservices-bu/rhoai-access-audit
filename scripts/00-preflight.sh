#!/usr/bin/env bash
# Verifies the cluster has everything this PoC assumes, and prints the real
# Kuadrant service names so you can correct the Prometheus scrape config before
# wondering why panels are empty.
#
# Safe to run repeatedly. Read-only.
set -uo pipefail

pass() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAILED=$((FAILED+1)); }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; WARNED=$((WARNED+1)); }
head_() { printf '\n\033[1m%s\033[0m\n' "$*"; }

FAILED=0
WARNED=0

head_ "Cluster access"
if WHO=$(oc whoami 2>/dev/null); then
  pass "logged in as $WHO"
  pass "server: $(oc whoami --show-server 2>/dev/null)"
else
  fail "not logged in — run 'oc login' first"
  exit 1
fi

head_ "Required CRDs"
check_crd() {
  local crd="$1" what="$2" required="$3"
  if oc get crd "$crd" >/dev/null 2>&1; then
    pass "$what ($crd)"
    return 0
  fi
  if [ "$required" = "required" ]; then
    fail "$what MISSING ($crd)"
  else
    warn "$what MISSING ($crd)"
  fi
  return 1
}

check_crd llminferenceservices.serving.kserve.io "LLMInferenceService" required
check_crd authpolicies.kuadrant.io              "Kuadrant AuthPolicy" required
check_crd tokenratelimitpolicies.kuadrant.io    "TokenRateLimitPolicy" required

TELEMETRY_OK=yes
if ! check_crd telemetrypolicies.extensions.kuadrant.io "TelemetryPolicy" optional; then
  TELEMETRY_OK=no
  cat <<'EOM'

      TelemetryPolicy is what promotes auth identity into Prometheus labels.
      Without it, authorized_calls / authorized_hits carry no `user` or `model`
      label, so these dashboard panels stay empty:
        - ACCESS matrix
        - Token spend by user / by user x model
        - Request rate by user
        - Rate-limited requests by user

      Everything else still works: ENTITLEMENT matrix, denial panels,
      entitlement drift, and the API-server audit trail.

      ACTION: remove `- telemetrypolicy.yaml` from 04-policies/kustomization.yaml
      or `oc apply` of the whole kustomization will fail.
EOM
fi

head_ "Gateway"
if oc get gateway llm-audit-gateway -n openshift-ingress >/dev/null 2>&1; then
  pass "Gateway llm-audit-gateway/openshift-ingress exists"
  ADDR=$(oc get gateway llm-audit-gateway -n openshift-ingress \
           -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)
  [ -n "$ADDR" ] && pass "address: $ADDR" || warn "Gateway has no status address yet"
  echo "      listeners:"
  oc get gateway llm-audit-gateway -n openshift-ingress \
    -o jsonpath='{range .spec.listeners[*]}        - {.name} {.protocol}:{.port}{"\n"}{end}' 2>/dev/null
else
  fail "Gateway llm-audit-gateway not found in openshift-ingress"
  echo "      RHOAI 3.4 creates this Gateway itself once KServe is Managed."
  echo "      Check: oc get datasciencecluster -o yaml | grep -A5 kserve:"
fi

head_ "HTTPRoute attachment — can models in llm-audit-demo reach the Gateway?"
FROM=$(oc get gateway llm-audit-gateway -n openshift-ingress \
         -o jsonpath='{.spec.listeners[0].allowedRoutes.namespaces.from}' 2>/dev/null)
echo "      allowedRoutes.namespaces.from = ${FROM:-<unknown>}"
if [ "$FROM" = "All" ]; then
  pass "any namespace may attach routes"
elif [ "$FROM" = "Selector" ]; then
  ALLOWED=$(oc get gateway llm-audit-gateway -n openshift-ingress -o json 2>/dev/null | jq -r '
    .spec.listeners[0].allowedRoutes.namespaces.selector.matchExpressions[]?
    | select(.key == "kubernetes.io/metadata.name") | .values | join(" ")')
  echo "      allowed namespaces: ${ALLOWED:-<none>}"
  if printf '%s\n' $ALLOWED | grep -qx 'llm-audit-demo'; then
    pass "llm-audit-demo is permitted"
  else
    fail "llm-audit-demo is NOT permitted — HTTPRoutes will not attach and every request 404s"
    echo "      Patching the RHOAI Gateway does NOT hold (the operator reverts it)."
    echo "      This PoC runs its own Gateway instead - see 02-models/gateway.yaml"
    echo "      and NOTES.local.md (untracked)."
  fi
else
  warn "unexpected allowedRoutes.from value; inspect the Gateway manually"
fi

head_ "External endpoint (the Gateway address is cluster-internal on RHOAI 3.4)"
SVC=$(oc get gateway llm-audit-gateway -n openshift-ingress \
        -o jsonpath='{.status.addresses[0].value}' 2>/dev/null | cut -d. -f1)
RT_HOST=$(oc get route -n openshift-ingress -o json 2>/dev/null | jq -r --arg svc "$SVC" '
    .items[] | select(.spec.to.name == $svc or (.metadata.name | test("llm-audit-gateway")))
    | .spec.host' 2>/dev/null | head -1)
if [ -n "$RT_HOST" ] && [ "$RT_HOST" != "null" ]; then
  pass "Route: https://$RT_HOST"
else
  warn "no Route fronting the gateway service — scripts will need BASE_URL or a port-forward"
fi

head_ "Gateway AuthPolicy (created by odh-model-controller when RHCL is present)"
if oc get authpolicy llm-audit-gateway-authn -n openshift-ingress >/dev/null 2>&1; then
  pass "llm-audit-gateway-authn exists"
  ENF=$(oc get authpolicy llm-audit-gateway-authn -n openshift-ingress \
          -o jsonpath='{.status.conditions[?(@.type=="Enforced")].status}' 2>/dev/null)
  [ "$ENF" = "True" ] && pass "status Enforced=True" || warn "Enforced=$ENF (expected True)"
  # Confirm caching is off — this is what makes the API-server audit trail complete.
  if oc get authpolicy llm-audit-gateway-authn -n openshift-ingress -o yaml 2>/dev/null \
       | grep -q 'cache:'; then
    warn "policy sets a 'cache:' block — cached SARs mean GAPS in the audit log"
  else
    pass "no evaluator cache set: every request produces a SubjectAccessReview (complete audit trail)"
  fi
else
  warn "llm-audit-gateway-authn not found — it appears once an auth-enabled LLMInferenceService is created"
fi

head_ "Kuadrant components — USE THESE NAMES IN 05-monitoring/prometheus-config.yaml"
FOUND_SVC=0
for ns in kuadrant-system redhat-ods-applications openshift-ingress; do
  # Collect first, then loop — piping into `while` runs it in a subshell, so any
  # variable set inside is lost. (This bug made preflight report "none found"
  # immediately after printing seven services.)
  SVCS=$(oc get svc -n "$ns" --no-headers 2>/dev/null | grep -Ei 'limitador|authorino' | awk '{print $1}')
  [ -z "$SVCS" ] && continue
  FOUND_SVC=1
  for name in $SVCS; do
    printf '      %-34s ns=%-22s ports=%s\n' "$name" "$ns" \
      "$(oc get svc "$name" -n "$ns" -o jsonpath='{range .spec.ports[*]}{.name}:{.port} {end}' 2>/dev/null)"
  done
done
if [ "$FOUND_SVC" = "1" ]; then
  pass "found Kuadrant services"
  # The scrape config pins exact service names; warn if they moved.
  for want in limitador-limitador authorino-controller-metrics; do
    if oc get svc "$want" -n kuadrant-system >/dev/null 2>&1; then
      pass "  scrape target present: $want"
    else
      fail "  scrape target MISSING: $want — update 05-monitoring/prometheus-config.yaml"
    fi
  done
else
  fail "no limitador/authorino services found in the searched namespaces"
  echo "      Find them with: oc get svc -A | grep -Ei 'limitador|authorino'"
  echo "      Then add that namespace to the kubernetes_sd_configs in 05-monitoring/prometheus-config.yaml"
fi

head_ "GPU capacity (2 models x 1 replica x 1 GPU = 2 GPUs needed)"
TOTAL_GPU=0
while read -r node gpu; do
  [ -z "${gpu:-}" ] && continue
  [ "$gpu" = "<none>" ] && continue
  printf '      %-50s %s GPU\n' "$node" "$gpu"
  TOTAL_GPU=$((TOTAL_GPU + gpu))
done < <(oc get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu' --no-headers 2>/dev/null)
if [ "$TOTAL_GPU" -ge 2 ]; then
  pass "$TOTAL_GPU allocatable GPU(s)"
elif [ "$TOTAL_GPU" -eq 1 ]; then
  warn "only 1 GPU — comment out code-model.yaml in 02-models/kustomization.yaml (single-column matrix)"
else
  fail "no allocatable nvidia.com/gpu found"
fi

head_ "RHOAI DataScienceCluster readiness for LLMInferenceService"
DEP=$(oc get datasciencecluster -o jsonpath='{.items[0].status.conditions[?(@.type=="KserveLLMInferenceServiceDependencies")].status}' 2>/dev/null)
DEPMSG=$(oc get datasciencecluster -o jsonpath='{.items[0].status.conditions[?(@.type=="KserveLLMInferenceServiceDependencies")].message}' 2>/dev/null)
if [ "$DEP" = "True" ]; then
  pass "KserveLLMInferenceServiceDependencies=True"
else
  fail "KserveLLMInferenceServiceDependencies=${DEP:-<unset>}"
  [ -n "$DEPMSG" ] && echo "      $DEPMSG"
  echo "      RHOAI reports LLMInferenceService unusable until this clears."
fi
MAAS=$(oc get datasciencecluster -o jsonpath='{.items[0].spec.components.kserve.modelsAsService.managementState}' 2>/dev/null)
if [ "$MAAS" = "Removed" ]; then
  pass "modelsAsService=Removed — this PoC deliberately does NOT use the MaaS stack"
else
  warn "modelsAsService=${MAAS:-<unset>} — the MaaS stack may also be installing policies on the same Gateway"
fi

head_ "API server audit profile (needed for the per-user audit trail)"
PROFILE=$(oc get apiserver cluster -o jsonpath='{.spec.audit.profile}' 2>/dev/null)
PROFILE=${PROFILE:-Default}
CUSTOM=$(oc get apiserver cluster -o jsonpath='{.spec.audit.customRules[*].profile}' 2>/dev/null)
echo "      spec.audit.profile      = $PROFILE"
echo "      spec.audit.customRules  = ${CUSTOM:-<none>}"
if [ "$PROFILE" = "Default" ] && [ -z "$CUSTOM" ]; then
  warn "SubjectAccessReviews are logged at Metadata level only — no user or model in the audit record"
  echo "      scripts/40-audit-denials.sh will return nothing useful until you apply docs/audit-profile.yaml"
  echo "      (that change rolls the kube-apiservers — schedule it, ~30+ min)"
else
  pass "a write-body profile is in play; SAR request/response should be captured"
fi

head_ "Result"
printf '  %s failure(s), %s warning(s)\n' "$FAILED" "$WARNED"
if [ "$FAILED" -gt 0 ]; then
  echo "  Fix the failures above before applying."
  exit 1
fi
echo "  Ready. Next: oc apply -k ."
[ "$TELEMETRY_OK" = "no" ] && echo "  REMINDER: drop telemetrypolicy.yaml from 04-policies/kustomization.yaml first."
exit 0
