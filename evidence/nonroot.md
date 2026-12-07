# Non-root, no shell, and what port 80 actually does

Recorded 2026-12-07 with `vehicle-lab:1.0` (chiseled) on Docker 29.9.2 (Docker Desktop).

## The process runs as a non-root user

```text
> docker run -d --name vl -p 127.0.0.1:5011:8080 vehicle-lab:1.0
> curl http://127.0.0.1:5011/whoami
{"user":"app","uid":"1654","host":"d10cf607869c","version":"1.0","greeting":"hello"}

> docker inspect vl --format '{{.Config.User}}'
1654
```

`/whoami` reads the uid from `/proc/self/status`, so it is the kernel's view of the process, not a configured
string.

## There is no shell to get into

```text
> docker exec vl sh -c id
OCI runtime exec failed: exec failed: unable to start container process: exec: "sh": executable file not found in $PATH
> docker exec vl ls /
OCI runtime exec failed: exec failed: unable to start container process: exec: "ls": executable file not found in $PATH

> docker run --rm --entrypoint sh vehicle-lab:alpine -c id      # the Alpine variant, for comparison
uid=1654(app) gid=1654(app) groups=1654(app),1654(app)
```

To debug the chiseled container, attach a separate container to its namespaces. The tools come with the debug
container, and the app image stays as it is. (In Kubernetes the equivalent is `kubectl debug` with an ephemeral
container.)

```text
> docker run --rm --pid container:vl80 --net container:vl80 busybox:1.37 ps -o pid,user,args
PID   USER     COMMAND
    1 1654     dotnet Vehicle.dll
   53 root     ps -o pid,user,args

> docker run --rm --net container:vl80 busybox:1.37 netstat -tln
Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 :::80                   :::*                    LISTEN
```

## Port 80 as a non-root user: it depends on the runtime

"Non-root can't bind port 80" is often said, but it isn't generally true. In this Docker it worked:

```text
> docker run -d --name vl80 -e ASPNETCORE_HTTP_PORTS=80 -p 127.0.0.1:5012:80 vehicle-lab:1.0
> docker logs vl80
      Now listening on: http://[::]:80
> curl http://127.0.0.1:5012/whoami
{"user":"app","uid":"1654","host":"0474c186613f","version":"1.0","greeting":"hello"}

> docker run --rm --net container:vl80 busybox:1.37 cat /proc/sys/net/ipv4/ip_unprivileged_port_start
0
```

Docker Engine (20.10 and later) sets `net.ipv4.ip_unprivileged_port_start=0` in each container's network
namespace, so any user may bind any port. Kubernetes itself doesn't set it; the node's container runtime may. On
this kind cluster containerd 2.3.4 does the same by default, so port 80 worked in a pod too
(`evidence/port80-kind.txt`). A runtime without that default refuses the bind. The service listens on 8080
because that is the .NET container default and works whatever the runtime does.
