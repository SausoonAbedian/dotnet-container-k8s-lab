# Liveness must not check dependencies

Raw output: [`evidence/probe-misconfig.txt`](../evidence/probe-misconfig.txt). Manifests:
[`k8s/misconfig/`](../k8s/misconfig/).

## What the two probes mean

- **Liveness** asks *is this process broken in a way only a restart fixes?* For example a deadlock, or a stuck
  event loop. If it fails, the kubelet **restarts the container**.
- **Readiness** asks *should this pod get traffic right now?* If it fails, the pod is **removed from the
  Service's endpoints**. It keeps running and is not restarted.

So a liveness probe should test the process itself and nothing outside it. In this service, `/health` returns
200 whenever the process can serve HTTP.

## The demonstration

Two one-replica deployments of the same image. Both have a "dependency" (`DEPENDENCY_URL`) that is always down:
the name doesn't resolve. `/health/deep` returns 503 while the dependency is down.

| Deployment | Liveness probe | Readiness probe |
|---|---|---|
| `vehicle-liveness-wrong` | `/health/deep` (checks the dependency) | `/ready` |
| `vehicle-readiness-right` | `/health` (process only) | `/health/deep` (checks the dependency) |

```powershell
kubectl --context kind-vehicle-lab apply -f k8s/misconfig/
kubectl --context kind-vehicle-lab get pods -l "app in (vehicle-liveness-wrong,vehicle-readiness-right)"
kubectl --context kind-vehicle-lab delete -f k8s/misconfig/
```

Observed, 2026-12-07:

```text
after about 30 s
NAME                                      READY   STATUS             RESTARTS      AGE
vehicle-liveness-wrong-7b6944f7c-zb752    1/1     Running            2 (10s ago)   30s
vehicle-readiness-right-c87d4cc46-jnhv7   0/1     Running            0             30s
after about 2 minutes
vehicle-liveness-wrong-7b6944f7c-zb752    0/1     CrashLoopBackOff   4 (50s ago)   2m
vehicle-readiness-right-c87d4cc46-jnhv7   0/1     Running            0             2m
```

The events for the wrong one: `Liveness probe failed: HTTP probe failed with statuscode: 503`, then
`Container vehicle failed liveness probe, will be restarted`, then `Back-off restarting failed container`.

## Why the wrong one is dangerous

- **Restarting can't fix a dependency.** The process was healthy; the database (here, the made-up dependency)
  was not. Every restart costs a cold start and drops in-flight requests, and the probe fails again straight away.
- **It hits every replica at once.** All pods share the dependency, so all fail liveness together. A short
  outage of the dependency becomes a full outage of this service, followed by a restart storm whose growing
  back-off delays (CrashLoopBackOff) can outlast the outage itself.
- **It hides the real problem.** The dashboards show a crash-looping service, not a database outage.

With the right configuration the pod stayed up with 0 restarts and simply received no traffic (`0/1 Ready`). The
moment the dependency comes back, readiness passes and traffic returns, with no restart and no cold start.

## Even readiness on a dependency needs care

If *every* replica depends on the same thing, failing readiness on all of them also leaves the Service with no
endpoints, so clients get connection errors instead of a fast, clear 503. Often the better design is to stay ready
and degrade inside the app: return 503 for the routes that need the dependency, and serve the rest. Readiness on a
dependency fits best when other replicas or other zones can still serve, for example a per-pod connection that
broke.
