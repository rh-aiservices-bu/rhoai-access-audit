#!/usr/bin/env bash
# Drives the demo traffic that makes every dashboard panel light up:
#
#   alice (premium)  -> chat-model   200   allowed, generous quota
#   alice (premium)  -> code-model   200   allowed
#   bob   (free)     -> chat-model   200   allowed, small quota
#   bob   (free)     -> code-model   403   NOT ENTITLED  <- denial signal
#   carol (unbound)  -> chat-model   403   NOT ENTITLED
#   carol (unbound)  -> code-model   403   NOT ENTITLED
#
# then hammers bob against chat-model until his quota empties (429).
#
# Usage:
#   ./scripts/10-drive-traffic.sh              # one full pass + rate-limit trip
#   ROUNDS=5 ./scripts/10-drive-traffic.sh     # 5 passes, for a fuller matrix
#   SKIP_RATELIMIT=1 ./scripts/10-drive-traffic.sh
set -uo pipefail

MODEL_NS="${MODEL_NS:-llm-audit-demo}"
ROUNDS="${ROUNDS:-3}"
BURST="${BURST:-25}"
SKIP_RATELIMIT="${SKIP_RATELIMIT:-0}"

# ---------------------------------------------------------------- endpoint
# shellcheck source=scripts/lib-endpoint.sh
. "$(dirname "$0")/lib-endpoint.sh"
resolve_base_url || exit 1
check_route_attachment "$MODEL_NS" || true

echo "Models  : $(oc get llminferenceservice -n "$MODEL_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
echo

# ---------------------------------------------------------------- tokens
# Plain variables + case lookups rather than `declare -A`: macOS ships bash 3.2,
# which has no associative arrays, and these scripts are run from a laptop.
ns_for() {
  case "$1" in
    alice) echo tenant-premium ;;
    bob)   echo tenant-free ;;
    carol) echo tenant-unbound ;;
  esac
}
token_for() {
  case "$1" in
    alice) printf '%s' "$TOK_ALICE" ;;
    bob)   printf '%s' "$TOK_BOB" ;;
    carol) printf '%s' "$TOK_CAROL" ;;
  esac
}

for u in alice bob carol; do
  # Default audience is the API server's, which is what the gateway's
  # kubernetesTokenReview expects (https://kubernetes.default.svc).
  _ns=$(ns_for "$u")
  if ! _tok=$(oc create token "$u" -n "$_ns" --duration=2h 2>/dev/null); then
    echo "ERROR: could not mint a token for $u in $_ns — is 03-identity applied?" >&2
    exit 1
  fi
  case "$u" in
    alice) TOK_ALICE="$_tok" ;;
    bob)   TOK_BOB="$_tok" ;;
    carol) TOK_CAROL="$_tok" ;;
  esac
done
echo "Minted tokens for: alice bob carol"
echo

# ---------------------------------------------------------------- helper
# Emits the HTTP status and, when present, the token usage from the response.
call() {
  local user="$1" model="$2" maxtok="${3:-40}" prompt="${4:-Say hello in one short sentence.}"
  local body http usage
  body=$(mktemp)
  http=$(curl -sk -o "$body" -w '%{http_code}' \
    --max-time 120 \
    "${BASE_URL}/${MODEL_NS}/${model}/v1/chat/completions" \
    -H "Authorization: Bearer $(token_for "$user")" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${model}\",
         \"messages\":[{\"role\":\"user\",\"content\":\"${prompt}\"}],
         \"max_tokens\":${maxtok},
         \"stream\":false}" 2>/dev/null)
  # TokenRateLimitPolicy meters usage.total_tokens, so surfacing it here makes
  # the link between the response body and the Grafana panel obvious.
  usage=$(jq -r '.usage.total_tokens // empty' < "$body" 2>/dev/null)
  rm -f "$body"
  printf '%s|%s' "$http" "${usage:-}"
}

verdict() {
  case "$1" in
    200) printf '\033[32m%-3s OK\033[0m       ' "$1" ;;
    401) printf '\033[31m%-3s NO AUTH\033[0m  ' "$1" ;;
    403) printf '\033[33m%-3s DENIED\033[0m   ' "$1" ;;
    429) printf '\033[35m%-3s QUOTA\033[0m    ' "$1" ;;
    *)   printf '\033[31m%-3s ?\033[0m        ' "$1" ;;
  esac
}

MODELS=$(oc get llminferenceservice -n "$MODEL_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)

# ---------------------------------------------------------------- matrix
echo "=== Access matrix pass (${ROUNDS} round(s)) ==================================="
printf '%-8s %-14s %-14s %s\n' "USER" "MODEL" "STATUS" "TOKENS"
for _ in $(seq 1 "$ROUNDS"); do
  for u in alice bob carol; do
    for m in $MODELS; do
      IFS='|' read -r code usage <<< "$(call "$u" "$m")"
      printf '%-8s %-14s ' "$u" "$m"
      verdict "$code"
      printf '%s\n' "${usage:-–}"
    done
  done
done

# ---------------------------------------------------------------- 429
if [ "$SKIP_RATELIMIT" != "1" ]; then
  echo
  echo "=== Emptying bob's quota on chat-model (free tier) ======================="
  echo "    Sending up to ${BURST} requests; watch for the switch to 429."
  trips=0
  for i in $(seq 1 "$BURST"); do
    IFS='|' read -r code usage <<< "$(call bob chat-model 60 "Write a detailed paragraph about distributed systems. Iteration $i.")"
    printf '  %2d/%-2d ' "$i" "$BURST"
    verdict "$code"
    printf '%s\n' "${usage:-–}"
    if [ "$code" = "429" ]; then
      trips=$((trips+1))
      [ "$trips" -ge 3 ] && { echo "    Quota empty — the rate-limit policy is enforcing. Stopping."; break; }
    fi
  done
  if [ "$trips" -eq 0 ]; then
    echo "    No 429 seen. Either the quota is too generous for ${BURST} requests,"
    echo "    or the rate-limit policy is not Enforced — check scripts/50-verify.sh."
  fi
fi

cat <<EOM

=== Done ====================================================================
Grafana: https://$(oc get route grafana-secure -n llm-audit-monitoring -o jsonpath='{.spec.host}' 2>/dev/null)
         dashboard "LLM Access Audit — who reached which model"

What to point at:
  ACCESS matrix       alice on 2 models, bob on 1, carol on none
  ENTITLEMENT matrix  carol's rows are red DENIED even though she generated
                      zero successful traffic — traffic metrics alone would
                      not show her at all
  Rate-limited by user  bob's 429s, attributable because he authenticated first
  Requests REJECTED     counts carol's and bob's 403s but CANNOT say who —
                      that is the point of the bottom panel

Per-user denial detail (the actual audit log):
  ./scripts/40-audit-denials.sh
EOM
