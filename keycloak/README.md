# Keycloak Addition

## Overview

This directory contains all the artifacts needed to get per-user, per-model metrics working with a non-OpenShift Identity Providers, such as Keycloak. This allows a user to consume the model being served on OpenShift, without being a user in OpenShift.

> ⚠️ **Warning**:  Unlike the main demo, this section will utilise user-workload-monitoring from OpenShift's monitoring stack (rather than deploy it's own instance of Prometheus). 

## Architectural Overview

![image](./img/llmisvc-w-monitoring-keycloak.png)

## Prerequisites

* Complete steps `00`–`02` of the main demo before continuing here.

* See `00-cluster-prereqs/README.md` before proceeding.

* Edit the [cluster-config.yaml](./cluster-config.yaml) file, so the Kustomize chart subtitutes the correct values.

## Deployment

Deployment can be done by simply running

```bash
oc apply -k .
```

This will do the following for you, in order of directories:

  * Install Keycloak to the `keycloak` namespace.
  * Create the Keycloak Realm
    * This is what contains both the user definitions, as well as their "roles" - which correlates to what they can do.
  * Creates:
    * **AuthPolicy** (per model): Configures the Model to authenticate via Keycloak, which Keycloak roles can access the model.
    * **RateLimitPolicy** (per model): Configures a RateLimitPolicy (which is needed to call Limitador). Limitador is ultimately what exposes the per-user metrics.
    * **TelemetryPolicy**: In the `openshift-ingress` namespace, this will attach additional labels that are exposed as metrics.
  * Applies components to expose the metrics to OpenShift's Prometheus, and the dashboard.

## Testing

Once you've applied the Kustomize chart, you're ready to send the requests to the 2 models.

```bash
./scripts/send-traffic.sh

================================================
 Keycloak auth test — chat-model + code-model
================================================

--- alice (expects 200/200) ---
  [PASS] chat-model: HTTP 200
  [PASS] code-model: HTTP 200

--- bob (expects 200/403) ---
  [PASS] chat-model: HTTP 200
  [PASS] code-model: HTTP 403

--- carol (expects 403/403) ---
  [PASS] chat-model: HTTP 403
  [PASS] code-model: HTTP 403

================================================
 Results: 6 passed, 0 failed
================================================
```

## What changed from the main demo

There's 2 major differences from the main demo:

- We are now authenticating to the models with keycloak, rather than Service Account Tokens. This is primarily if you want to decouple OpenShift users from model users.
- The metrics integrate with the cluster's native monitoring stack. This means the metrics can be consumed as you would any other cluster metric, in the same place.  

## Known limitations

- The `RateLimitPolicy` objects are _required_ per model, even if you don't want users or models rate limited. This is because the pod responsible for exposing the metrics that correlate the user, with the request, comes from the Limitador pod. This will only be included in the request flow, if a `RateLimitPolicy` object exists for the model. 