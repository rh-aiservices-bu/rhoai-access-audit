## 00-cluster-prereqs

* This demo will demonstrate how to consume the metrics being exposed by Authorino / Limitador from OpenShift's monitoring stack.

* To do this, we need to enable OpenShift User Workload Monitoring, which is a **cluster-wide change**. Ensure you're on a cluster where this is appropriate, and doesn't run important workloads.

* If it's not already enabled, you can enable user-workload-monitoring by running:

```bash
oc apply -f cluster-monitoring-config.yaml
```

* Once applied, the `openshift-user-workload-monitoring` namespace will be created, and run both Thanos and Prometheus pods. i.e.

```bash
oc get pods -n openshift-user-workload-monitoring

NAME                                   READY   STATUS    RESTARTS   AGE
prometheus-operator-7bd98f6fdd-6x78b   2/2     Running   0          3h37m
prometheus-user-workload-0             6/6     Running   0          3h37m
prometheus-user-workload-1             6/6     Running   0          3h37m
thanos-ruler-user-workload-0           4/4     Running   0          3h37m
thanos-ruler-user-workload-1           4/4     Running   0          3h37m
```