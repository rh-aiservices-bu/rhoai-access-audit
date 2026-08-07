# LLM Access Audit PoC — RHOAI 3.4.2 + Red Hat Connectivity Link

Per-user authentication, per-user rate limiting, and a Grafana view of **which
user reached which model** — using only RHOAI 3.4.2 and Red Hat Connectivity
Link. No MaaS stack, no `maas-api`, no PostgreSQL.

**Status: deployed and verified end to end** on RHOAI 3.4.2 / RHCL 1.4.2 /
OCP 4.20 with 2× L40S. Observed: 200 / 403 / 429, per-user metrics carrying
`user` and `model` labels, and a live entitlement matrix.

![LLM Access Audit dashboard](assets/dashboard.png)

Three things in that screenshot are the whole point:

- **Users seen: 2, Entitlements granted: 3.** `carol` never appears in traffic
  metrics because every one of her requests was rejected — she exists only in the
  ENTITLEMENT matrix on the right. An access matrix alone cannot tell you who is
  *permitted*, only who *succeeded*.
- **Requests REJECTED: 14, and not one of them is attributable.** The *Rejected
  requests by AuthConfig* panel is labelled by AuthConfig hash and
  `PERMISSION_DENIED`, with no `user` label anywhere — that is Authorino's metric
  schema, not a config mistake. Compare *Rate-limited requests by user*, which
  names `system:serviceaccount:tenant-free:bob`, because a 429 happens *after*
  authentication succeeded.
- **The ENTITLEMENT matrix is green/red per (user, model) pair** — `tenant-free`
  ALLOWED on `chat-model`, DENIED on `code-model`; `tenant-unbound` DENIED on
  both. That comes from a live SubjectAccessReview sweep, so revoking a
  RoleBinding flips a cell within ~30s.

Denials are the half you actually care about for audit, and they are the half
Prometheus cannot attribute. That is why this repo also ships the API-server
audit trail — see *Show the real audit log* below.

---

## The idea in one paragraph

The MaaS stack's database exists to store two things: **API keys** and
**subscriptions/tiers**. RHOAI + RHCL already give you per-user identity without
either, because the auth backend is the OpenShift API server itself. When you
deploy an auth-enabled `LLMInferenceService`, odh-model-controller creates a
Gateway `AuthPolicy` that authenticates with `kubernetesTokenReview` and
authorizes with `kubernetesSubjectAccessReview` on
`get llminferenceservices/<model>`. Entitlement is therefore plain RBAC, and
tiers come from **namespace membership** (`system:serviceaccounts:<ns>` is a
group you get for free), so a new tenant is `oc create ns` and a new consumer is
`oc create sa`.

---

## Deployment Architecture

![image](./assets/audit-components.png)

## Client Request Flow

![image](./assets/request-flow.png)

## What you get

| Layer | Mechanism | Replaces |
|---|---|---|
| Authentication | `kubernetesTokenReview` (OpenShift SA tokens) | API key table |
| Authorization | `kubernetesSubjectAccessReview` → plain RBAC | Subscription table |
| Tiering | namespace group `system:serviceaccounts:<ns>` | `tier-to-group-mapping` + DB |
| Quotas | `RateLimitPolicy`, counter = username | MaaS quota service |
| Per-user metrics | `TelemetryPolicy` + an identity-exporting `AuthPolicy` | MaaS telemetry |
| Entitlement matrix | SubjectAccessReview sweep → Pushgateway | — (this is new) |
| **Audit trail** | **kube-apiserver audit log of Authorino's SARs** | MaaS usage records |

---

## Demo personas

Three ServiceAccounts, three namespaces, two models. The asymmetry produces real
200s, 403s and 429s.

| Consumer | Namespace / tier | `chat-model` | `code-model` |
|---|---|---|---|
| `alice` | `tenant-premium` | 200, 200 req / 5m | 200 |
| `bob` | `tenant-free` | 200, **6 req / 1m** → 429 | **403 not entitled** |
| `carol` | `tenant-unbound` | **403** | **403** |

`carol` is the point: she generates zero successful traffic, so she is
**invisible to traffic metrics** yet clearly present in the entitlement matrix.

---

## Quick start

### Step 0 — Red Hat Connectivity Link (required, ~5 min)

Without it RHOAI reports
`KserveLLMInferenceServiceDependencies=False: Red Hat Connectivity Link not installed, LLMInferenceService cannot be used`.

```bash
oc apply -f 00-prereq-rhcl/rhcl-operator.yaml
# wait for CSV Succeeded (~90s)
until oc get csv -n kuadrant-system 2>/dev/null | grep -q 'rhcl-operator.*Succeeded'; do sleep 10; done
oc apply -f 00-prereq-rhcl/kuadrant-cr.yaml   # deploys Authorino + Limitador
```

### Step 1 — preflight

```bash
./scripts/00-preflight.sh
```

Read the output. It prints the real Kuadrant service names, checks the CRDs,
GPU capacity, and the audit profile.

### Step 2 — deploy

```bash
oc apply -k .
```

Then wait for the **pods**, not the LLMInferenceService:

```bash
oc rollout status deploy/chat-model-kserve -n llm-audit-demo --timeout=900s
oc rollout status deploy/code-model-kserve -n llm-audit-demo --timeout=900s
```

> **Do not** `oc wait --for=condition=ready llminferenceservice` — it never
> becomes Ready on 3.4.2 and will hang until timeout. KServe creates the
> InferencePool in both API groups and no gateway controller writes
> `status.parents`, so the readiness gate never closes. Inference is unaffected.

### Step 3 — verify and drive traffic

```bash
./scripts/50-verify.sh        # every policy Enforced, every metric present
./scripts/10-drive-traffic.sh # 200s, 403s, then 429s
echo "https://$(oc get route grafana-secure -n llm-audit-monitoring -o jsonpath='{.spec.host}')"
# admin / admin -> "LLM Access Audit — who reached which model"
```

---

## Running the demo

**1. Show the two matrices side by side.** Left is observed traffic, right is
RBAC entitlement. `carol` appears only on the right; `bob`'s `code-model` row is
red while his `chat-model` row is green.

**2. Show the asymmetry in denials.** *Requests REJECTED* counts bob's and
carol's 403s but **cannot say who** — Authorino's metric labels are
`namespace`/`authconfig`/`status`, never `user`. Contrast with *Rate-limited
requests by user*, which **is** per-user, because a 429 happens after
authentication succeeded. That contrast is the honest limit of Prometheus as an
audit log, and it's stated on the dashboard's bottom panel so you don't have to
remember it.

**3. Flip an entitlement live.**

```bash
./scripts/20-revoke-demo.sh
```

Revokes alice's `code-model` access, proves the 200 became a 403 with no restart
and no cache, waits for the exporter to re-sweep, then restores it. The
entitlement matrix flips and *Entitlement drift* gains a row — while the access
matrix stays unchanged, because history is not permission.

**4. Show the real audit log.**

```bash
./scripts/40-audit-denials.sh --denied
```

Authorino issues a SubjectAccessReview on **every** inference request — we
confirmed the generated AuthPolicy sets no `cache:` block — so the API server
audit log is already a complete per-request record including denials, with user
and model. Requires [docs/audit-profile.yaml](docs/audit-profile.yaml)
(deferred: it rolls the kube-apiservers, ~30+ min).

---

## Layout

```
00-prereq-rhcl/     RHCL operator + Kuadrant CR (apply first, separately)
01-namespaces/      demo, monitoring, three tenant namespaces
02-models/          own Gateway + Route, two LLMInferenceServices (auth ON)
03-identity/        alice/bob/carol + per-model Roles and group RoleBindings
04-policies/        identity-exporting AuthPolicy, RateLimitPolicy, TelemetryPolicy
05-monitoring/      Prometheus + Grafana + the dashboard JSON
06-entitlement-exporter/  SAR sweep -> Pushgateway -> llm_entitlement gauge
assets/             dashboard screenshot used above
NOTES.local.md      (untracked) findings, defect write-ups, cluster details
docs/audit-profile.yaml  APIServer audit change (NOT applied by default)
scripts/            preflight, traffic driver, revoke demo, audit query, verify
```

---

## Stretch goal — Keycloak as an external IDP

The `keycloak/` directory contains an alternative path from step `02-models`
onwards, replacing OpenShift ServiceAccount token auth with Keycloak JWT
authentication. Users authenticate against a Keycloak realm rather than the
OpenShift API, with per-model access controlled by Keycloak client roles.
Monitoring uses OpenShift's user workload monitoring stack instead of a
standalone Prometheus.

See [`keycloak/README.md`](keycloak/README.md) for setup instructions.

---

## Two files that look removable but are not

Both exist to work around platform behaviour that fails **silently**, with every
policy reporting `Enforced=True`. Delete either and the PoC keeps deploying
cleanly while quietly doing nothing. Full write-ups, evidence and suggested
upstream fixes are in `NOTES.local.md` (untracked).

**[04-policies/authpolicy-identity.yaml](04-policies/authpolicy-identity.yaml)**
— a route-scoped AuthPolicy that re-exports auth identity as Envoy dynamic
metadata. Without it, `auth.identity.*` cannot resolve in the wasm shim, so every
rate-limit predicate and counter is skipped and Limitador is never called at all.
No policy status reveals this. If you take one thing from this repo, take this
file.

**[04-policies/ratelimitpolicy.yaml](04-policies/ratelimitpolicy.yaml)** — used
instead of `tokenratelimitpolicy.yaml` (kept alongside, commented out of the
kustomization) because token-based metering returns zero-byte response bodies on
this version. Consequence: `authorized_hits` counts **requests**, not tokens,
which is why the dashboard says "metered units".

## Where the metrics come from

Everything on the dashboard is scraped by **this PoC's own Prometheus** in
`llm-audit-monitoring`. It does not use OpenShift cluster monitoring, RHOAI's
observability stack, or anything from MaaS. Four scrape jobs, three of which feed
panels.

| Source | Endpoint | Metrics | Panels |
|---|---|---|---|
| **Limitador** | `limitador-limitador:8080/metrics` (`kuadrant-system`) | `authorized_calls`, `authorized_hits`, `limited_calls` | Requests allowed, Metered units, Users seen, Rate-limited, ACCESS matrix, spend panels |
| **Authorino** | `authorino-controller-metrics:8080`**`/server-metrics`** (`kuadrant-system`) | `auth_server_authconfig_response_status` | Requests REJECTED, Rejected requests by AuthConfig |
| **Pushgateway** | `pushgateway:9091` (fed by `entitlement-exporter`) | `llm_entitlement` | Entitlements granted, ENTITLEMENT matrix, Entitlement drift |
| **vLLM pods** | `:8000/metrics` (`llm-audit-demo`) | `vllm:*` (~840 series) | *none yet — scraped for correlation* |

Three things about that table are worth understanding before you trust or extend
the dashboard.

**Limitador only sees requests that already passed authorization.** Authorino's
`ext_authz` filter runs *before* the rate-limit filter, so a 403 never reaches
Limitador and contributes to none of its counters. This is why the ACCESS matrix
cannot show a user who was denied, and why denial counts have to come from
Authorino instead.

**The entitlement data is not observability data.** No request is involved. The
`entitlement-exporter` Deployment POSTs a `SubjectAccessReview` to the Kubernetes
API every 30s for each (ServiceAccount × model) pair — the same question Authorino
asks per request — and publishes the answer as a gauge. That is why it can show a
user who has never made a successful call, and why revoking a RoleBinding flips a
cell within ~30s with zero traffic.

**Authorino's decision counters are on `/server-metrics`, not `/metrics`.** Same
port. `/metrics` serves controller-runtime internals and contains no
`auth_server_*` at all, so pointing at it yields a healthy green target with no
useful data.

### What has to be done to expose these metrics

Three things, all already in this repo — but each is a silent failure if missed,
so they are worth knowing when reproducing this elsewhere.

**1. Identity must be exported as Envoy dynamic metadata.** This is the big one.
Limitador's own labelling is just `limitador_namespace` (the target route) — the
`user`, `model`, `groups` and `namespace` labels are added by
[04-policies/telemetrypolicy.yaml](04-policies/telemetrypolicy.yaml). But
`TelemetryPolicy` can only read identity that Authorino actually emits, and
RHOAI's auto-created gateway AuthPolicy emits none. Without
[04-policies/authpolicy-identity.yaml](04-policies/authpolicy-identity.yaml)
re-exporting it, `auth.identity.*` cannot resolve, no rate-limit action runs at
all, and Limitador publishes only `limitador_up` — no counters, no 429s, and no
policy status indicating anything is wrong.

**2. The entitlement exporter needs `create subjectaccessreviews`.** Granted by
[06-entitlement-exporter/rbac.yaml](06-entitlement-exporter/rbac.yaml). Note it
does *not* need `impersonate` — constructing the SAR directly is both
least-privilege and an exact mirror of what the gateway does.

**3. Pushgateway needs `honor_labels: true` on its scrape job.** Without it
Prometheus overwrites the pushed `job` label and mangles the exported series.

No `ServiceMonitor` or `PodMonitor` is required, because this Prometheus uses
`kubernetes_sd_configs` directly. If you fold these jobs into a
Prometheus-Operator-managed stack instead, you will need ServiceMonitors plus a
`namespaceSelector` covering `kuadrant-system`.

### Caveats on the numbers

**Counters are in-memory.** A Limitador restart silently refills everyone's
quota and resets the counters these panels read. Fine for a PoC; point Limitador
at Redis before treating any of this as a usage record.

**Counter windows are not calendar-aligned.** Limitador creates a counter on a
user's first request and expires it one window later, so a "24h quota" resets 24h
after that user's first call, not at midnight.

**`increase()` extrapolates.** Request counts are integers, but `increase()`
extrapolates to the range boundaries and returns a float, so the queries wrap
everything in `round()`. Over a very short range with sparse traffic this can
still round to a count that is off by one. For a tally that is exactly defensible
while presenting, `sum by (user, model) (authorized_calls)` is the raw cumulative
counter — exact, but it ignores the time picker.

---

## Read this before you present

The dashboard is an **access matrix and usage meter**, deliberately not an audit
log:

1. **Denials are not attributable in Prometheus.** Authorino's `ext_authz`
   filter runs before the rate-limit filter, so a 403 never reaches Limitador.
   Authorino's own counters carry no `user` label.
2. **Counters are not events.** A scrape delta of 40 means forty requests
   happened somewhere in a 15s window — not enumerable, not ordered, no request
   IDs, no tamper-evidence.

Use metrics for dashboards and alerting; use the API-server audit log for the
compliance record. The PoC ships both so you can show the difference.

---

## Cleanup

```bash
oc delete -k .
oc delete -f 00-prereq-rhcl/kuadrant-cr.yaml
oc delete -f 00-prereq-rhcl/rhcl-operator.yaml
# The audit profile change, if applied, must be reverted separately —
# see docs/audit-profile.yaml. It rolls the apiservers again.
```
