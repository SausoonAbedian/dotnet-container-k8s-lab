# dotnet-container-k8s-lab

A tiny .NET service packaged into a small, non-root image on the .NET chiseled runtime (**Stage A, Docker**), then
run on a local kind Kubernetes cluster with probes, resource limits, graceful shutdown and a measured rolling
update (**Stage B, Kubernetes**). The service is only a vehicle; the packaging and the cluster behaviour around it
are the content. It is a portfolio project, validated on **kind, not a managed cluster**, and not used in
production.

Both stages are done.

## What this proves

- **A production-style image:** multi-stage build, chiseled runtime, non-root (uid 1654, checked through the
  kernel's view of the process), no shell. 1.31 GB on the SDK image down to 182 MB:
  [evidence/image-size.md](evidence/image-size.md), [evidence/nonroot.md](evidence/nonroot.md).
- **Zero-downtime rollouts, measured, not assumed.** Under steady traffic (250-320 requests/s), a rolling update
  with readiness probes failed 0 of 12,284 requests. The same update without a readiness probe failed 1,127
  (all 503s while the new pods warmed up), even though Kubernetes reported the rollout complete after 1.6 s:
  [evidence/rollout-output.txt](evidence/rollout-output.txt).
- **Probes used correctly, and the wrong way shown.** A liveness probe that checks a dependency put the pod into
  CrashLoopBackOff (4 restarts in 2 minutes). The same check as readiness left it running with 0 restarts:
  [docs/probe-misconfig.md](docs/probe-misconfig.md).

## How this was built

- **Stage A first, then Stage B.** The `Dockerfile` is adapted from project 02 (dotnet-ci-cd-pipeline), whose
  chiseled Dockerfile is the original; this one adds an explicit `USER`, comments and a `RUNTIME_IMAGE` argument
  used only to measure the alternatives.
- **The service is 65 lines** (`src/Vehicle/Program.cs`): `/health` (liveness), `/ready` (readiness: fails during a
  5-second warm-up and from SIGTERM on), `/whoami`, `/work`, and `/health/deep`, which exists only for the
  misconfiguration demo.
- **Assumptions tested, and two corrected along the way:**
  - "Non-root can't bind port 80": it could, both in Docker and in this kind cluster. The container runtime sets
    `ip_unprivileged_port_start=0` in both cases (containerd 2.x by default):
    [evidence/port80-kind.txt](evidence/port80-kind.txt).
  - "Chiseled is much smaller than Alpine": here they are the same size (182 MB against 179 MB):
    [docs/adr-001-chiseled-vs-alpine.md](docs/adr-001-chiseled-vs-alpine.md).
- **A smoke-test mistake caught early.** The first smoke test sent 40 requests and all of them reached the same
  pod. HttpClient reused one keep-alive connection, and kube-proxy picks a pod per *connection*, not per request.
  The smoke test now closes the connection each time. The load generator limits connection lifetime to 1 s, so
  traffic keeps spreading over the pods.

## Key decision

**Readiness and liveness on separate endpoints, with different jobs.** Readiness (`/ready`) decides traffic: it
fails while the app warms up and as soon as shutdown starts. Liveness (`/health`) decides restarts and checks only
that the process serves HTTP, never a dependency. With `maxUnavailable: 0`, a 5-second `preStop` sleep and a
graceful shutdown in the app, pods are removed from the Service before they stop. That is what turned 1,127 failed
requests into 0.

## Run it

**Stage A: Docker only.** You need Docker Desktop (Linux containers).

```powershell
docker build -t vehicle-lab:1.0 --build-arg APP_VERSION=1.0 .
```

```powershell
docker run --rm -p 127.0.0.1:5011:8080 vehicle-lab:1.0
```

Then open <http://127.0.0.1:5011/whoami> (expect `"user":"app","uid":"1654"`), `/health`, `/ready` (503 for the first 5 s)
and `/work`. Ctrl+C stops it.

**Stage B: Kubernetes on kind.** You also need [kind](https://kind.sigs.k8s.io/) (`winget install Kubernetes.kind`;
this was built with v0.33.0), kubectl (it comes with Docker Desktop), and the .NET 10 SDK for the load generator.
Stop other container stacks first: kind runs the whole cluster as one container.

```powershell
.\up.ps1
```

It builds the image, creates the kind cluster `vehicle-lab` (the first run pulls the kind node image), loads the
image into it, applies `k8s/` and waits for two ready pods. It then smoke-tests through `http://127.0.0.1:8088`
(NodePort 30080, mapped to the host by `k8s/kind-config.yaml`). It is rerunnable, and it only uses the
`kind-vehicle-lab` kubectl context, so other clusters are never touched.

```powershell
.\rollout-test.ps1
```

This takes about 4 minutes and writes `evidence/rollout-output.txt`. It runs five cases under steady traffic:
no change, a rolling update with probes, a graceful pod kill, a forced pod kill, and a rolling update without
the readiness probe. Afterwards it restores the committed deployment.

**Where the traffic comes from:** `tools/LoadGen` runs on the host and calls the NodePort host mapping, so kube-proxy
spreads it over the pods. Not `kubectl port-forward`, which pins one pod and breaks when that pod is replaced, so
it would measure the port-forward instead of the rollout.

The probe misconfiguration demo (about 2 minutes) is described in [docs/probe-misconfig.md](docs/probe-misconfig.md).

Remove the cluster:

```powershell
.\down.ps1
```

`kind get clusters` should then list nothing. The scripts were tested in Windows PowerShell 5.1; they are written
to run in PowerShell 7 too, but that is untested.

## Results

From [evidence/rollout-output.txt](evidence/rollout-output.txt), 8 workers, 250-320 requests/s depending on the case:

| Case | Requests | Failed | Notes |
|---|---|---|---|
| Steady, no change | 6,319 | **0** | checks the generator itself |
| Rolling update 1.0 → 2.0, readiness probes | 12,284 | **0** | both versions served for about 8 s during the rollout |
| Graceful pod kill (`kubectl delete pod`) | 7,519 | **0** | SIGTERM arrived 5.07 s after the delete: the `preStop` sleep ([evidence/k8s-config.txt](evidence/k8s-config.txt)) |
| Forced pod kill (`--force --grace-period=0`) | 7,334 | **0** | observed; this run doesn't show why none were caught in flight |
| Rolling update 2.0 → 1.0, **no** readiness probe | 11,413 | **1,127** | all `HTTP 503` (warming up), seconds 6-11; rollout "complete" after 1.6 s |

A second run from a fresh clone gave the same picture: 0 failures in each of the first four cases, and 947
without the readiness probe ([evidence/rollout-output-rerun.txt](evidence/rollout-output-rerun.txt)).

What the last row means: without a readiness probe a pod counts as available as soon as its container starts. So
Kubernetes replaced both old pods within 1.6 s, and every request went to pods that were still warming up. With
the probe, the rollout took 14.7 s, because each new pod had to pass `/ready` first, and nothing failed.

The forced-kill result is reported as observed. `/work` takes a few milliseconds, so few requests are in flight at
any moment, and the generator's connections live at most 1 s. A slower endpoint, or long-lived connections, could
well show failures. The run doesn't prove it either way.

## Trade-off

- **Chiseled against Alpine against the full runtime.** Chiseled gives the smallest attack surface at Alpine's
  size, plus glibc. The cost is no shell to debug in: you attach an ephemeral debug container instead
  (`docker run --pid container:X ...` or `kubectl debug`; both shown in the evidence). Full reasoning in
  [docs/adr-001-chiseled-vs-alpine.md](docs/adr-001-chiseled-vs-alpine.md).
- **Liveness that checks nothing outside the process.** It won't restart a pod whose dependency is down. That is
  the point: a restart can't fix a dependency, and checking one in liveness restart-loops every replica at once.
  A genuinely broken dependency shows up through readiness or error rates instead.
- **Slower, safer rollouts.** Readiness probes plus `maxUnavailable: 0` made the update take 14.7 s instead of
  1.6 s. That is the price of 0 failed requests.

## What is deliberately not here

- A managed cluster (AKS, EKS, GKE), an Ingress controller, Helm, autoscaling, or a service mesh. kind and a
  NodePort are enough to show the probe and rollout behaviour.
- A `HEALTHCHECK` in the Dockerfile. The chiseled image has no shell or curl to run one; Kubernetes probes do this
  job.
- A real dependency. The misconfiguration demo uses an address that never resolves.
- Image scanning and signing; project 02's pipeline is where that would belong.

## Done checklist

Stage A:
- [x] Multi-stage chiseled-image Dockerfile builds and runs with `docker run`; image size before and after recorded
  ([evidence/image-size.md](evidence/image-size.md))
- [x] Non-root verified through `/whoami` and `docker inspect` ([evidence/nonroot.md](evidence/nonroot.md))
- [x] Stage A section written (Kubernetes now done as well, Stage B)
- [x] I can explain every Stage A file without looking at it

Stage B:
- [x] `./up.ps1` creates the kind cluster, loads the image, applies manifests, waits for ready, smoke-tests;
  `./down.ps1` removes everything (verified from a fresh clone)
- [x] Rollout test: failed requests during update **0** with readiness probes vs **1,127** without, both recorded as
  observed ([evidence/rollout-output.txt](evidence/rollout-output.txt))
- [x] Readiness-versus-liveness misconfiguration demonstrated once and explained
  ([docs/probe-misconfig.md](docs/probe-misconfig.md))
- [x] I can explain every Stage B file without looking at it

## Versions used

Windows 11, Docker Desktop (Docker 29.9.2, containerd image store), .NET 10 (`net10.0`, built with SDK 11.0.100),
runtime images `mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled` (plus `10.0` and `10.0-alpine` for the size
comparison), kind v0.33.0, Kubernetes v1.37.0 (kind's default node image), containerd v2.3.4 on the node, kubectl
v1.36.1. Tested on Windows 11 with Docker Desktop only; macOS and Linux are untested. The .NET and kind node
images are also published for ARM64, but this was only run on x86-64.

## Troubleshooting

- **Port 5011 or 8088 in use:** stop the other process, or change the host port (`docker run -p`, or `hostPort`
  in `k8s/kind-config.yaml`).
- **`kind create cluster` fails or is slow:** Docker Desktop needs enough memory (kind nodes are containers); stop
  other stacks.
- **Pods stuck in `ErrImagePull` or `ImagePullBackOff`:** the image wasn't loaded into the node. `up.ps1`
  runs `kind load docker-image`; after rebuilding an image by hand, load it again.
- **`docker exec ... sh` fails:** by design, there is no shell. Use a debug container (see
  [evidence/nonroot.md](evidence/nonroot.md)).
- **The rollout test reports failures in the "with probes" case:** check that nothing else is using CPU heavily.
  The pods are limited to half a CPU each, and slow responses past the 5-second client timeout count as failures.

## License

MIT, see [LICENSE](LICENSE).
