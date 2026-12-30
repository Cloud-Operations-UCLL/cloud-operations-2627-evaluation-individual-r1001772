param(
    [Parameter(Mandatory = $true)]
    [string]$ExpectedContext,

    [string]$OutputPath
)

$ErrorActionPreference = "Stop"

if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
    throw "kubectl was not found. Install kubectl and ensure it is on PATH."
}

$currentContext = (& kubectl config current-context).Trim()
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the current kubectl context. Check your kubeconfig."
}
if ($currentContext -ne $ExpectedContext) {
    throw "Current context '$currentContext' does not match -ExpectedContext '$ExpectedContext'."
}

function Invoke-SafeKubectl {
    param([Parameter(Mandatory = $true)][string[]]$CommandArgs)

    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $raw = & kubectl --context $ExpectedContext @CommandArgs 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    $text = ($raw | ForEach-Object { "$_" }) -join "`n"
    return @{
        ExitCode = $exitCode
        Output = $text.Trim()
    }
}

function ConvertTo-MilliCpu {
    param([string]$Value)

    if (-not $Value) { return 0.0 }
    if ($Value -cmatch '^([0-9]+(?:\.[0-9]+)?)(n|u|m)?$') {
        $num = [double]::Parse($Matches[1], [System.Globalization.CultureInfo]::InvariantCulture)
        switch ($Matches[2]) {
            "n" { return $num / 1000000.0 }
            "u" { return $num / 1000.0 }
            "m" { return $num }
            default { return $num * 1000.0 }
        }
    }
    return 0.0
}

function ConvertTo-MiMemory {
    param([string]$Value)

    if (-not $Value) { return 0.0 }
    if ($Value -cmatch '^([0-9]+(?:\.[0-9]+)?)(Ki|Mi|Gi|Ti|k|K|M|G|T)?$') {
        $num = [double]::Parse($Matches[1], [System.Globalization.CultureInfo]::InvariantCulture)
        switch ($Matches[2]) {
            "Ki" { return $num / 1024.0 }
            "Mi" { return $num }
            "Gi" { return $num * 1024.0 }
            "Ti" { return $num * 1048576.0 }
            "k"  { return ($num * 1000.0) / 1048576.0 }
            "K"  { return ($num * 1000.0) / 1048576.0 }
            "M"  { return ($num * 1000000.0) / 1048576.0 }
            "G"  { return ($num * 1000000000.0) / 1048576.0 }
            "T"  { return ($num * 1000000000000.0) / 1048576.0 }
            default { return $num / 1048576.0 }
        }
    }
    return 0.0
}

$lines = [System.Collections.Generic.List[string]]::new()
$timestampUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
$lines.Add("# Platform measurement snapshot")
$lines.Add("")
$lines.Add("- Timestamp (UTC): $timestampUtc")
$lines.Add("- Context: $ExpectedContext")
$lines.Add("- Note: Workloads inside vcluster-prod (demo-prod, kyverno-prod, prometheus-prod) require a separate query against the vcluster API.")
$lines.Add("")

$lines.Add("## Nodes")
$nodes = Invoke-SafeKubectl -CommandArgs @("get", "nodes", "-o", "wide")
$lines.Add($nodes.Output)
$lines.Add("")

$lines.Add("## Node allocated resources")
$descNodes = Invoke-SafeKubectl -CommandArgs @("describe", "nodes")
if ($descNodes.ExitCode -eq 0) {
    $nodeLines = $descNodes.Output -split "`n"
    $capture = 0
    foreach ($line in $nodeLines) {
        if ($line -match "^Name:\s+") {
            $lines.Add($line)
        }
        elseif ($line -match "Allocated resources:") {
            $capture = 7
        }
        if ($capture -gt 0) {
            $lines.Add($line)
            $capture--
        }
    }
}
else {
    $lines.Add("Unavailable: $($descNodes.Output)")
}
$lines.Add("")

$lines.Add("## Scheduled container requests and limits per namespace")
$lines.Add("(Regular containers of scheduled, non-terminal pods; excludes pod overhead and initContainers)")
$allPodsJson = Invoke-SafeKubectl -CommandArgs @("get", "pods", "-A", "-o", "json")
if ($allPodsJson.ExitCode -eq 0 -and $allPodsJson.Output) {
    $allPods = $allPodsJson.Output | ConvertFrom-Json
    $byNs = @{}
    foreach ($pod in $allPods.items) {
        if (-not $pod.spec.nodeName) { continue }
        if ($pod.status.phase -in @("Succeeded", "Failed")) { continue }

        $ns = $pod.metadata.namespace
        if (-not $byNs.ContainsKey($ns)) {
            $byNs[$ns] = [pscustomobject]@{
                Namespace  = $ns
                Pods       = 0
                CpuReqM    = 0.0
                CpuLimM    = 0.0
                MemReqMi   = 0.0
                MemLimMi   = 0.0
            }
        }
        $byNs[$ns].Pods++
        foreach ($c in $pod.spec.containers) {
            if ($c.resources -and $c.resources.requests) {
                $byNs[$ns].CpuReqM  += ConvertTo-MilliCpu $c.resources.requests.cpu
                $byNs[$ns].MemReqMi += ConvertTo-MiMemory $c.resources.requests.memory
            }
            if ($c.resources -and $c.resources.limits) {
                $byNs[$ns].CpuLimM  += ConvertTo-MilliCpu $c.resources.limits.cpu
                $byNs[$ns].MemLimMi += ConvertTo-MiMemory $c.resources.limits.memory
            }
        }
    }

    $lines.Add(("{0,-24} {1,4} {2,10} {3,10} {4,11} {5,11}" -f "NAMESPACE", "PODS", "CPU_REQ(m)", "CPU_LIM(m)", "MEM_REQ(Mi)", "MEM_LIM(Mi)"))
    foreach ($row in ($byNs.Values | Sort-Object CpuReqM -Descending)) {
        $lines.Add(("{0,-24} {1,4} {2,10:F0} {3,10:F0} {4,11:F0} {5,11:F0}" -f $row.Namespace, $row.Pods, $row.CpuReqM, $row.CpuLimM, $row.MemReqMi, $row.MemLimMi))
    }
}
else {
    $lines.Add("Unavailable: $($allPodsJson.Output)")
}
$lines.Add("")

$lines.Add("## Live resource usage (requires metrics-server)")
$topNodes = Invoke-SafeKubectl -CommandArgs @("top", "nodes")
$lines.Add($topNodes.Output)
$lines.Add("")
$topPods = Invoke-SafeKubectl -CommandArgs @("top", "pods", "-A", "--sort-by=memory")
$lines.Add($topPods.Output)
$lines.Add("")

$lines.Add("## Argo CD applications")
$apps = Invoke-SafeKubectl -CommandArgs @("-n", "argocd", "get", "applications", "-o", "custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision")
$lines.Add($apps.Output)
$lines.Add("")

$lines.Add("## Non-healthy or OutOfSync Argo CD details")
$appsJson = Invoke-SafeKubectl -CommandArgs @("-n", "argocd", "get", "applications", "-o", "json")
if ($appsJson.ExitCode -eq 0 -and $appsJson.Output) {
    $parsedApps = $appsJson.Output | ConvertFrom-Json
    $issuesFound = $false
    foreach ($app in $parsedApps.items) {
        $syncStatus = $app.status.sync.status
        $healthStatus = $app.status.health.status
        if ($syncStatus -ne "Synced" -or $healthStatus -ne "Healthy") {
            $issuesFound = $true
            $lines.Add("### $($app.metadata.name) (sync=$syncStatus, health=$healthStatus)")
            if ($app.status.conditions) {
                foreach ($cond in $app.status.conditions) {
                    $lines.Add("- Condition [$($cond.type)]: $($cond.message)")
                }
            }
            if ($app.status.operationState -and $app.status.operationState.message) {
                $lines.Add("- OperationState [$($app.status.operationState.phase)]: $($app.status.operationState.message)")
            }
            if ($app.status.health.message) {
                $lines.Add("- HealthMessage: $($app.status.health.message)")
            }
            if ($app.status.resources) {
                foreach ($res in $app.status.resources) {
                    if ($res.status -ne "Synced" -or ($res.health -and $res.health.status -notin @("Healthy", $null, ""))) {
                        $rHealth = if ($res.health) { $res.health.status } else { "-" }
                        $lines.Add("- Resource $($res.kind)/$($res.namespace)/$($res.name): sync=$($res.status), health=$rHealth")
                    }
                }
            }
        }
    }
    if (-not $issuesFound) {
        $lines.Add("All Argo CD Applications are Synced and Healthy.")
    }
}
else {
    $lines.Add("Unavailable: $($appsJson.Output)")
}
$lines.Add("")

$lines.Add("## Restarts and pod phase (all namespaces)")
$pods = Invoke-SafeKubectl -CommandArgs @("get", "pods", "-A", "-o", "custom-columns=NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,RESTARTS:.status.containerStatuses[*].restartCount")
$lines.Add($pods.Output)
$lines.Add("")

$lines.Add("## Host Kyverno policy report summary")
$polr = Invoke-SafeKubectl -CommandArgs @("get", "policyreport", "-A", "-o", "json")
if ($polr.ExitCode -eq 0 -and $polr.Output) {
    $parsed = $polr.Output | ConvertFrom-Json
    $totals = @{ pass = 0; fail = 0; warn = 0; error = 0; skip = 0 }
    $findings = [System.Collections.Generic.List[string]]::new()
    if ($parsed.items) {
        foreach ($item in $parsed.items) {
            if ($item.summary) {
                foreach ($key in @("pass", "fail", "warn", "error", "skip")) {
                    if ($null -ne $item.summary.$key) {
                        $totals[$key] += [int]$item.summary.$key
                    }
                }
            }
            if ($item.results) {
                foreach ($r in $item.results) {
                    if ($r.result -in @("fail", "error", "warn")) {
                        $resDesc = ""
                        if ($r.resources -and $r.resources.Count -gt 0) {
                            $first = $r.resources[0]
                            $resDesc = "$($first.kind)/$($first.namespace)/$($first.name)"
                        }
                        $findings.Add("- [$($r.result)] policy=$($r.policy) resource=$resDesc msg=$($r.message)")
                    }
                }
            }
        }
    }
    $lines.Add("pass=$($totals.pass) fail=$($totals.fail) warn=$($totals.warn) error=$($totals.error) skip=$($totals.skip)")
    if ($findings.Count -gt 0) {
        $lines.Add("")
        $lines.Add("### Non-pass entries")
        foreach ($f in $findings) {
            $lines.Add($f)
        }
    }
}
else {
    $lines.Add("Unavailable: $($polr.Output)")
}

$reportText = ($lines -join "`n")
if ($OutputPath) {
    $parent = Split-Path -Path $OutputPath -Parent
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent | Out-Null
    }
    Set-Content -Path $OutputPath -Value $reportText -Encoding UTF8
    Write-Host "Measurement written to $OutputPath"
}
else {
    $reportText
}