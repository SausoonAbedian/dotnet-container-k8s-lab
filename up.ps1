<#
.SYNOPSIS
  Creates the kind cluster "vehicle-lab", builds and loads the image, applies the manifests, waits for the rollout
  and smoke-tests through the NodePort host mapping (http://127.0.0.1:8088). Rerunnable: an existing cluster is
  reused. Every kubectl call names the kind context, so no other cluster is touched.
  Tested in Windows PowerShell 5.1; written to run in PowerShell 7 too (untested).
#>
param([string]$Image = "vehicle-lab:1.0", [string]$Version = "1.0")
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot
$cluster = "vehicle-lab"; $context = "kind-$cluster"

# kind and docker write progress to stderr, which Windows PowerShell 5.1 would treat as a terminating error.
function Invoke-Native([string]$what, [scriptblock]$command) {
    $ErrorActionPreference = "Continue"
    $output = & $command 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { $output | Write-Host; throw "$what failed (exit $LASTEXITCODE)" }
    $output
}

$watch = [Diagnostics.Stopwatch]::StartNew()
Write-Host "Building $Image..."
Invoke-Native "docker build" { docker build -q -t $Image --build-arg APP_VERSION=$Version . } | Out-Null

if ((Invoke-Native "kind get clusters" { kind get clusters }) -notcontains $cluster) {
    Write-Host "Creating kind cluster '$cluster' (first time pulls the node image)..."
    Invoke-Native "kind create cluster" { kind create cluster --config k8s/kind-config.yaml --wait 120s } | Out-Null
} else { Write-Host "Cluster '$cluster' exists; reusing it." }

Write-Host "Loading $Image into the cluster node..."
Invoke-Native "kind load" { kind load docker-image $Image --name $cluster } | Out-Null

Write-Host "Applying manifests..."
Invoke-Native "kubectl apply" { kubectl --context $context apply -f k8s/configmap.yaml -f k8s/service.yaml -f k8s/deployment.yaml } | Write-Host
Invoke-Native "kubectl set image" { kubectl --context $context set image deployment/vehicle vehicle=$Image } | Out-Null
Invoke-Native "rollout" { kubectl --context $context rollout status deployment/vehicle --timeout=180s } | Write-Host
Invoke-Native "get pods" { kubectl --context $context get pods -l app=vehicle -o wide } | Write-Host

# Smoke test through the host port: NodePort 30080 -> kube-proxy -> any ready pod.
Add-Type -AssemblyName System.Net.Http
$http = New-Object System.Net.Http.HttpClient
# A new connection per request: kube-proxy picks a pod per connection, so a reused keep-alive connection would
# always reach the same pod.
$http.DefaultRequestHeaders.ConnectionClose = $true
$hosts = @{}
for ($i = 0; $i -lt 40; $i++) {
    $response = $http.GetAsync("http://127.0.0.1:8088/whoami").Result
    if (-not $response.IsSuccessStatusCode) { Start-Sleep -Milliseconds 500; continue }
    $who = $response.Content.ReadAsStringAsync().Result | ConvertFrom-Json
    $hosts[$who.host] = $who
}
if ($hosts.Count -eq 0) { throw "Smoke test failed: no 200 from http://127.0.0.1:8088/whoami" }
foreach ($who in $hosts.Values) { Write-Host ("  {0}: user {1} (uid {2}), version {3}, greeting '{4}'" -f $who.host, $who.user, $who.uid, $who.version, $who.greeting) }
Write-Host ("Smoke test passed: {0} pod(s) answered through http://127.0.0.1:8088 ({1:N0} s in total)" -f $hosts.Count, $watch.Elapsed.TotalSeconds)
