# Image size: SDK baseline against the multi-stage runtime images

Recorded 2026-12-07 on Docker 29.9.2 (Docker Desktop, containerd image store). Sizes are the unpacked sizes that
`docker image ls` reports. The same 65-line service is in every image.

```text
> docker image ls vehicle-lab --format "table {{.Repository}}:{{.Tag}}\t{{.Size}}"
REPOSITORY:TAG       SIZE
vehicle-lab:alpine   179MB
vehicle-lab:full     351MB
vehicle-lab:1.0      182MB
vehicle-lab:sdk      1.31GB
```

`docker image inspect --format '{{.Size}} user={{.Config.User}}'`:

```text
sdk     1312459992 user=
full     350934849 user=1654
alpine   178569422 user=1654
1.0      181914885 user=1654
```

| Image | Dockerfile | Runtime base | Size | User |
|---|---|---|---|---|
| `vehicle-lab:sdk` | `Dockerfile.sdk`, single stage | `sdk:10.0` | 1.31 GB | root (none set) |
| `vehicle-lab:full` | `Dockerfile`, `RUNTIME_IMAGE=aspnet:10.0` | Debian, full ASP.NET runtime | 351 MB | 1654 |
| `vehicle-lab:alpine` | `Dockerfile`, `RUNTIME_IMAGE=aspnet:10.0-alpine` | Alpine (musl) | 179 MB | 1654 |
| **`vehicle-lab:1.0`** | **`Dockerfile`, default** | **Ubuntu chiseled** | **182 MB** | **1654** |

How they were built:

```powershell
docker build -t vehicle-lab:sdk -f Dockerfile.sdk .
docker build -t vehicle-lab:full --build-arg RUNTIME_IMAGE=mcr.microsoft.com/dotnet/aspnet:10.0 .
docker build -t vehicle-lab:alpine --build-arg RUNTIME_IMAGE=mcr.microsoft.com/dotnet/aspnet:10.0-alpine .
docker build -t vehicle-lab:1.0 --build-arg APP_VERSION=1.0 .
```

What this shows:

- **The multi-stage build is the big win:** 1.31 GB to 182 MB, 7.2x smaller. The SDK, compilers and build
  intermediates stay in the build stage.
- **Chiseled and Alpine are the same size here** (182 against 179 MB). Chiseled isn't chosen for size; see
  `docs/adr-001-chiseled-vs-alpine.md` for what it *is* chosen for.
- **The application adds almost nothing.** The chiseled base `aspnet:10.0-noble-chiseled` is itself 182 MB in
  `docker image ls`; the image is the runtime.
- **The SDK baseline also runs as root,** because no user is set. The runtime images all default to the non-root
  `app` user (uid 1654) defined by Microsoft's images; the `Dockerfile` states `USER $APP_UID` explicitly.
