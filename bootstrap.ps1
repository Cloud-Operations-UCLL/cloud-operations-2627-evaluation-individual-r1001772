param(
    [Parameter(Mandatory = $true)]
    [string]$ExpectedContext,

    [switch]$PrivateRepository,

    [switch]$SkipProdVCluster,

    [int]$VClusterWaitSeconds = 300
)

$ErrorActionPreference = "Stop"

$argocdVersion = "v3.6.3"
$repoUrl = "https://github.com/Cloud-Operations-UCLL/cloud-operations-2627-evaluation-individual-r1001772.git"
$argocdInstallUrl = "https://raw.githubusercontent.com/argoproj/argo-cd/$argocdVersion/manifests/install.yaml"

if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
    throw "kubectl was not found. Install kubectl and ensure it is on PATH."
}

$currentContext = (& kubectl config current-context).Trim()
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the current kubectl context. Check your kubeconfig."
}
if ($currentContext -ne $ExpectedContext) {
    throw "Current context '$currentContext' does not match -ExpectedContext '$ExpectedContext'. Select and verify your cluster context, then retry."
}

function Invoke-Kubectl {
    param([Parameter(Mandatory = $true)][string[]]$CommandArgs)

    & kubectl --context $ExpectedContext @CommandArgs
    if ($LASTEXITCODE -ne 0) {
        throw "kubectl failed: kubectl --context $ExpectedContext $($CommandArgs -join ' ')"
    }
}

Write-Host "Bootstrapping cluster context: $ExpectedContext"
Invoke-Kubectl -CommandArgs @("get", "--raw=/readyz")
Invoke-Kubectl -CommandArgs @("apply", "--server-side", "--field-manager=bootstrap", "-f", (Join-Path $PSScriptRoot "bootstrap\argocd-namespace.yaml"))
Invoke-Kubectl -CommandArgs @("apply", "--server-side", "--force-conflicts", "--field-manager=bootstrap", "-f", (Join-Path $PSScriptRoot "gitops\argocd\resource-limits.yaml"))
Invoke-Kubectl -CommandArgs @("apply", "--server-side", "--force-conflicts", "-n", "argocd", "-f", $argocdInstallUrl)

if ($PrivateRepository) {
    $username = Read-Host "GitHub username"
    $secureToken = Read-Host "GitHub token (read-only access to this repository)" -AsSecureString
    $tokenPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureToken)
    try {
        $token = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($tokenPointer)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($tokenPointer)
    }

    $repositorySecret = @{
        apiVersion = "v1"
        kind = "Secret"
        metadata = @{
            name = "cloudops-repository"
            namespace = "argocd"
            labels = @{ "argocd.argoproj.io/secret-type" = "repository" }
        }
        type = "Opaque"
        stringData = @{
            type = "git"
            url = $repoUrl
            username = $username
            password = $token
        }
    } | ConvertTo-Json -Depth 6
    $repositorySecret | & kubectl --context $ExpectedContext apply --server-side --field-manager=bootstrap -f -
    if ($LASTEXITCODE -ne 0) {
        throw "Could not configure the private GitHub repository credentials."
    }
    $token = $null
    $repositorySecret = $null
}

Invoke-Kubectl -CommandArgs @("apply", "--server-side", "--force-conflicts", "--field-manager=bootstrap", "-f", (Join-Path $PSScriptRoot "gitops\root\root-app.yaml"))

if (-not $SkipProdVCluster) {
    $registerScript = Join-Path $PSScriptRoot "scripts\register-vcluster-prod.ps1"
    if (-not (Test-Path $registerScript)) {
        throw "Expected script not found: $registerScript"
    }

    Write-Host "Waiting up to ${VClusterWaitSeconds}s for Argo CD Application 'vcluster-prod' to become Healthy..."
    $deadline = (Get-Date).AddSeconds($VClusterWaitSeconds)
    $vclusterHealthy = $false
    $lastStatus = "not created yet"

    while ((Get-Date) -lt $deadline) {
        $previousErrorActionPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $rawApp = & kubectl --context $ExpectedContext -n argocd get application vcluster-prod -o json 2>&1
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previousErrorActionPreference
        }

        if ($exitCode -eq 0 -and $rawApp) {
            try {
                $app = ($rawApp -join "`n") | ConvertFrom-Json
                $sync = $app.status.sync.status
                $health = $app.status.health.status
                $lastStatus = "sync=$sync health=$health"
                if ($health -eq "Healthy") {
                    $vclusterHealthy = $true
                    break
                }
            }
            catch {
                $lastStatus = "waiting for valid JSON status"
            }
        }
        Start-Sleep -Seconds 5
    }

    if (-not $vclusterHealthy) {
        throw "vcluster-prod did not become Healthy within ${VClusterWaitSeconds}s (last status: $lastStatus). Run .\scripts\register-vcluster-prod.ps1 -ExpectedContext $ExpectedContext once it is Healthy."
    }

    Write-Host "vcluster-prod is Healthy; registering scoped deployer credentials in Argo CD..."
    & $registerScript -ExpectedContext $ExpectedContext
}

Write-Host "Bootstrap complete. Argo CD will reconcile all dev and prod applications from Git."