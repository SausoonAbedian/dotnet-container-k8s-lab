# ADR 001: Chiseled Ubuntu as the runtime image, not Alpine or the full runtime

- **Status:** accepted
- **Evidence:** [`evidence/image-size.md`](../evidence/image-size.md), [`evidence/nonroot.md`](../evidence/nonroot.md)

## Context
The service needs a runtime image for production-like use. Microsoft publishes the ASP.NET Core runtime on
several bases. The choice affects image size, attack surface, libc compatibility and how you debug a running
container.

## Options
1. **`aspnet:10.0`**: Debian, full userland (shell, package manager, coreutils).
2. **`aspnet:10.0-alpine`**: Alpine Linux, musl libc, BusyBox shell.
3. **`aspnet:10.0-noble-chiseled`**: Ubuntu 24.04 cut down to the files .NET needs. No shell, no package manager,
   non-root user by default.

## What I measured
Built from the same `Dockerfile` with `RUNTIME_IMAGE` switched (2026-12-07):

| Runtime base | Image size | Shell | Default user |
|---|---|---|---|
| full (`aspnet:10.0`) | 351 MB | yes | 1654 (`app`) |
| Alpine | 179 MB | yes (`sh`) | 1654 (`app`) |
| chiseled | 182 MB | **none** (`exec: "sh": executable file not found`) | 1654 (`app`) |

The SDK single-stage baseline was 1.31 GB and ran as root.

**A common assumption is that chiseled is clearly the smallest. Here it isn't: Alpine is the same size.** So the decision
doesn't rest on size.

## Decision
Use **`aspnet:10.0-noble-chiseled`**, for these reasons:

- **Smallest attack surface at the same size.** There is no shell, package manager or `curl` for an attacker (or a
  compromised dependency) to use. Alpine at the same size still ships a shell and `apk`.
- **glibc, not musl.** Native dependencies and the wider .NET ecosystem are built and tested mainly against glibc.
  On musl, differences in DNS resolution and in native libraries can show up as rare, hard-to-debug issues.
- **Ubuntu's security updates**, and non-root by default.

## Consequences
- **No `HEALTHCHECK` in the Dockerfile.** There is nothing in the image to run it, so health is checked from
  outside: Kubernetes probes, or the CI smoke test in project 02.
- **Debugging needs a separate container.** `docker exec ... sh` fails by design. Use
  `docker run --pid container:X --net container:X busybox` locally, or `kubectl debug` with an ephemeral container
  in a cluster. Both are shown in `evidence/nonroot.md` and `evidence/port80-kind.txt`.
- **No culture data by default.** The plain chiseled image has no ICU or time-zone data. A service that needs
  culture-aware formatting or `TimeZoneInfo` lookups uses `-chiseled-extra` (238 MB here) instead. This service
  needs neither.

## When I would reverse this
- If the team routinely needs a shell in production containers and can't use ephemeral debug containers (for
  example a platform that forbids them), use the full runtime image and accept the extra surface.
- If an image must be as small as possible and the code is known to work on musl, use Alpine, or chiseled with a
  self-contained trimmed or native-AOT build, which would be smaller than either.

## What this does not cover
- Vulnerability scan counts. None were run here, and the image size is not a proxy for them.
- Compressed (pull) sizes; the table shows unpacked sizes from `docker image ls`.
- Self-contained, trimmed and native AOT publishing, which change the size picture more than the base image does.
