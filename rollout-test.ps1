<#
.SYNOPSIS
  Counts failed requests while the cluster changes under steady traffic. Needs the cluster from up.ps1.
  Traffic goes through the NodePort host mapping (http://127.0.0.1:8088), never kubectl port-forward: a
  port-forward pins one pod and breaks when that pod goes, so it would measure itself, not the rollout.
  The generator is tools/LoadGen (8 workers, back to back, connections live at most 1 s).

  Cases, each with traffic running from 5 s before the change until the window ends:
    0. steady: no change (the generator itself must show 0 failures)
    1. rolling update 1.0 -> 2.0, with readiness probes (k8s/deployment.yaml as committed)
    2. graceful pod kill: kubectl delete pod (preStop sleep, then SIGTERM and drain)
    3. forced pod kill: kubectl delete pod --force --grace-period=0
    4. rolling update 2.0 -> 1.0, after removing the readiness probe
  At the end the committed deployment (probes, image 1.0) is applied again.
  Writes evidence/rollout-output.txt. Tested in Windows PowerShell 5.1; written to run in PowerShell 7 too (untested).
#>
param([int]$Workers = 8, [string]$OutFile = "evidence\rollout-output.txt")
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
$k = @("--context", "kind-vehicle-lab")

function Invoke-Native([string]$what, [scriptblock]$command) {
    $ErrorActionPreference = "Continue"   # native tools write progress to stderr
    $output = & $command 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { $output | Write-Host; throw "$what failed (exit $LASTEXITCODE)" }
    $output
}
function Wait-Rollout { Invoke-Native "rollout status" { kubectl @k rollout status deployment/vehicle --timeout=180s } | Out-Null }

$out = New-Object System.Collections.Generic.List[string]
function Write-Out([string]$text) { Write-Host $text; $out.Add($text) }

Write-Host "Preparing: images 1.0 and 2.0 in the cluster, load generator built, deployment at 1.0 with probes..."
foreach ($version in "1.0", "2.0") {
    Invoke-Native "docker build" { docker build -q -t "vehicle-lab:$version" --build-arg APP_VERSION=$version . } | Out-Null
    Invoke-Native "kind load" { kind load docker-image "vehicle-lab:$version" --name vehicle-lab } | Out-Null
}
Invoke-Native "dotnet build" { dotnet build tools/LoadGen -c Release -v quiet } | Out-Null
Invoke-Native "apply" { kubectl @k apply -f k8s/configmap.yaml -f k8s/service.yaml -f k8s/deployment.yaml } | Out-Null
Invoke-Native "set image" { kubectl @k set image deployment/vehicle vehicle=vehicle-lab:1.0 } | Out-Null
Wait-Rollout

$serverVersion = ((Invoke-Native "version" { kubectl @k version }) | Where-Object { $_ -like "Server Version*" }) -replace "Server Version: ", ""
Write-Out "Rollout test, $(Get-Date -Format 'yyyy-MM-dd HH:mm') local. kind cluster 'vehicle-lab', Kubernetes $serverVersion, 2 replicas,"
Write-Out "maxSurge 1, maxUnavailable 0, app warm-up 5 s (WARMUP_SECONDS), preStop sleep 5 s. Traffic: tools/LoadGen, $Workers workers"
Write-Out "calling GET /work back to back through http://127.0.0.1:8088 (NodePort), connections live at most 1 s."
Write-Out "A failure is any non-2xx response, connection error or timeout (5 s). 'second' = seconds after traffic started;"
Write-Out "the change is made at second 5."

function Invoke-Case([string]$title, [int]$seconds, [scriptblock]$change) {
    $file = [IO.Path]::GetTempFileName()
    $generator = Start-Process dotnet -ArgumentList "tools/LoadGen/bin/Release/net10.0/LoadGen.dll", "--seconds", $seconds, "--workers", $Workers `
        -RedirectStandardOutput $file -NoNewWindow -PassThru
    Start-Sleep -Seconds 5
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $note = ""
    if ($change) { $note = & $change }
    $changeSeconds = $watch.Elapsed.TotalSeconds
    $generator.WaitForExit()
    $result = Get-Content $file -Raw | ConvertFrom-Json
    Remove-Item $file
    Write-Out ""
    Write-Out $title
    if ($note) { Write-Out ("  change:   {0} (took {1:N1} s until complete)" -f $note, $changeSeconds) }
    Write-Out ("  requests: {0:N0} in {1} s, ok {2:N0}, FAILED {3:N0}" -f $result.requests, $result.seconds, $result.ok, $result.failed)
    if ($result.failed -gt 0) {
        Write-Out ("  by kind:  " + (($result.failuresByKind.PSObject.Properties | ForEach-Object { "$($_.Name) x$($_.Value)" }) -join ", "))
        Write-Out ("  by second: " + (($result.failuresBySecond.PSObject.Properties | ForEach-Object { "$($_.Name)s:$($_.Value)" }) -join " "))
    }
    Write-Out ("  versions: " + (($result.versions.PSObject.Properties | ForEach-Object { "$($_.Name) seen {0}-{1} s" -f $_.Value.firstSeen, $_.Value.lastSeen }) -join "; "))
    $result.failed
}

$results = [ordered]@{}
$results["0. steady"] = Invoke-Case "0. Steady traffic, no change" 20 $null

$results["1. update, readiness probes"] = Invoke-Case "1. Rolling update 1.0 -> 2.0 WITH readiness probes" 45 {
    Invoke-Native "set image" { kubectl @k set image deployment/vehicle vehicle=vehicle-lab:2.0 } | Out-Null
    Wait-Rollout
    "kubectl set image ... vehicle-lab:2.0, then rollout status"
}

$results["2. graceful pod kill"] = Invoke-Case "2. Graceful pod kill (kubectl delete pod), readiness probes" 30 {
    $pod = Invoke-Native "get pod" { kubectl @k get pods -l app=vehicle -o "jsonpath={.items[0].metadata.name}" }
    Invoke-Native "delete pod" { kubectl @k delete pod $pod } | Out-Null
    Wait-Rollout
    "kubectl delete pod $pod (returns once the pod is gone)"
}

$results["3. forced pod kill"] = Invoke-Case "3. Forced pod kill (--force --grace-period=0), readiness probes" 30 {
    $pod = Invoke-Native "get pod" { kubectl @k get pods -l app=vehicle -o "jsonpath={.items[0].metadata.name}" }
    Invoke-Native "delete pod" { kubectl @k delete pod $pod --force --grace-period=0 } | Out-Null
    "kubectl delete pod $pod --force --grace-period=0"
}
Wait-Rollout

Write-Host "Removing the readiness probe (this itself rolls the pods; no traffic measured for that)..."
Invoke-Native "patch" { kubectl @k patch deployment vehicle --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/readinessProbe\"}]' } | Out-Null
Wait-Rollout
Start-Sleep -Seconds 10   # let the new pods finish warming up before the measured update
$results["4. update, no readiness probe"] = Invoke-Case "4. Rolling update 2.0 -> 1.0 WITHOUT a readiness probe" 45 {
    Invoke-Native "set image" { kubectl @k set image deployment/vehicle vehicle=vehicle-lab:1.0 } | Out-Null
    Wait-Rollout
    "kubectl set image ... vehicle-lab:1.0, then rollout status"
}

Write-Host "Restoring the committed deployment (probes, image 1.0)..."
Invoke-Native "apply" { kubectl @k apply -f k8s/deployment.yaml } | Out-Null
Wait-Rollout

Write-Out ""
Write-Out "Summary (failed requests):"
foreach ($key in $results.Keys) { Write-Out ("  {0,-32} {1,6:N0}" -f $key, $results[$key]) }
$out | Set-Content $OutFile -Encoding UTF8
Write-Host "Wrote $OutFile"
