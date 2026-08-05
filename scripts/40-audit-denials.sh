#!/usr/bin/env bash
# THE ACTUAL AUDIT LOG.
#
# Authorino issues a SubjectAccessReview against the kube API on every single
# inference request (evaluator caching defaults to ttl:0 and the RHOAI-generated
# AuthPolicy sets no cache). So the API server audit log is already a complete,
# timestamped, immutable record of which user reached which model — including
# the denials that Prometheus cannot attribute.
#
# Requires a write-body audit profile. With the Default profile SARs are logged
# at Metadata level and the user/model fields are absent. See docs/audit-profile.yaml.
#
# Usage:
#   ./scripts/40-audit-denials.sh              # all SAR decisions on models
#   ./scripts/40-audit-denials.sh --denied     # denials only
#   ./scripts/40-audit-denials.sh --user bob   # one identity
#   ./scripts/40-audit-denials.sh --tsv        # tab-separated, for a spreadsheet
set -uo pipefail

ONLY_DENIED=0
FILTER_USER=""
OUTPUT=pretty

while [ $# -gt 0 ]; do
  case "$1" in
    --denied) ONLY_DENIED=1; shift ;;
    --user)   FILTER_USER="$2"; shift 2 ;;
    --tsv)    OUTPUT=tsv; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done

command -v jq >/dev/null || { echo "ERROR: jq is required" >&2; exit 1; }

PROFILE=$(oc get apiserver cluster -o jsonpath='{.spec.audit.profile}' 2>/dev/null)
PROFILE=${PROFILE:-Default}
CUSTOM=$(oc get apiserver cluster -o jsonpath='{.spec.audit.customRules[*].profile}' 2>/dev/null)
if [ "$PROFILE" = "Default" ] && [ -z "$CUSTOM" ]; then
  cat >&2 <<'EOM'
WARNING: audit profile is Default — SubjectAccessReviews are recorded at
Metadata level only, so requestObject/responseObject are absent and this script
will find nothing. Apply docs/audit-profile.yaml first (rolls the kube-apiservers).

Continuing anyway so you can see the raw shape...
EOM
fi

# Build the jq filter. Iterating nodes one at a time rather than using
# --role=master: with multiple masters, oc prefixes each line with the node
# name, which breaks jq.
JQ_SELECT='select(.objectRef.resource=="subjectaccessreviews")
  | select(.requestObject.spec.resourceAttributes.resource=="llminferenceservices")'

if [ "$ONLY_DENIED" = "1" ]; then
  JQ_SELECT="$JQ_SELECT | select(.responseObject.status.allowed != true)"
fi
if [ -n "$FILTER_USER" ]; then
  JQ_SELECT="$JQ_SELECT | select(.requestObject.spec.user | test(\"$FILTER_USER\"))"
fi

if [ "$OUTPUT" = "tsv" ]; then
  JQ_EMIT='[ .requestReceivedTimestamp,
             .requestObject.spec.user,
             .requestObject.spec.resourceAttributes.namespace,
             .requestObject.spec.resourceAttributes.name,
             (if .responseObject.status.allowed == true then "ALLOWED" else "DENIED" end),
             (.responseObject.status.reason // "") ] | @tsv'
  printf 'TIMESTAMP\tUSER\tNAMESPACE\tMODEL\tDECISION\tREASON\n'
else
  JQ_EMIT='"\(.requestReceivedTimestamp)  \(
             if .responseObject.status.allowed == true then "ALLOWED" else "DENIED " end
           )  \(.requestObject.spec.user)  ->  \(
             .requestObject.spec.resourceAttributes.namespace)/\(
             .requestObject.spec.resourceAttributes.name)\(
             if (.responseObject.status.reason // "") != "" then "   [\(.responseObject.status.reason)]" else "" end)"'
fi

MASTERS=$(oc get nodes -l node-role.kubernetes.io/master -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
if [ -z "$MASTERS" ]; then
  MASTERS=$(oc get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
fi
if [ -z "$MASTERS" ]; then
  echo "ERROR: could not list control-plane nodes (do you have cluster-admin?)" >&2
  exit 1
fi

COUNT=0
for node in $MASTERS; do
  [ "$OUTPUT" = "pretty" ] && printf '\n\033[1m--- %s ---\033[0m\n' "$node"
  # 2>/dev/null: a master mid-rotation can return a partial read.
  while IFS= read -r line; do
    printf '%s\n' "$line"
    COUNT=$((COUNT+1))
  done < <(oc adm node-logs "$node" --path=kube-apiserver/audit.log 2>/dev/null \
             | jq -r "$JQ_SELECT | $JQ_EMIT" 2>/dev/null)
done

if [ "$COUNT" -eq 0 ]; then
  cat >&2 <<'EOM'

No matching audit records.

Most likely causes, in order:
  1. Audit profile is Default -> apply docs/audit-profile.yaml.
  2. No inference traffic yet  -> run scripts/10-drive-traffic.sh.
  3. audit.log has rotated     -> the current file only holds recent entries;
     for retention, ship it off-cluster with the Cluster Logging Operator.
  4. The customRules group does not match Authorino's ServiceAccount ->
     confirm with: oc get pods -A -l app=authorino -o wide
EOM
  exit 1
fi

[ "$OUTPUT" = "pretty" ] && printf '\n%s record(s).\n' "$COUNT"
