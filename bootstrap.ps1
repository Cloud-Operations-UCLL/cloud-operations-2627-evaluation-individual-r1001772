param(
    [Parameter(Mandatory = $true)]
    [string]$ExpectedContext,

    [switch]$PrivateRepository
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

Write-Host "Bootstrap submitted. Argo CD will reconcile the applications from Git."




# param(
#     [Parameter(Mandatory = $true)]
#     [string]$ExpectedContext,

#     [switch]$PrivateRepository
# )

# $ErrorActionPreference = "Stop"

# $argocdVersion = "v3.6.3"
# $repoUrl = "https://github.com/Cloud-Operations-UCLL/cloud-operations-2627-evaluation-individual-r1001772.git"
# $argocdInstallUrl = "https://raw.githubusercontent.com/argoproj/argo-cd/$argocdVersion/manifests/install.yaml"

# if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
#     throw "kubectl was not found. Install kubectl and ensure it is on PATH."
# }

# $currentContext = (& kubectl config current-context).Trim()
# if ($LASTEXITCODE -ne 0) {
#     throw "Could not read the current kubectl context. Check your kubeconfig."
# }
# if ($currentContext -ne $ExpectedContext) {
#     throw "Current context '$currentContext' does not match -ExpectedContext '$ExpectedContext'. Select and verify your cluster context, then retry."
# }

# function Invoke-Kubectl {
#     param([Parameter(Mandatory = $true)][string[]]$CommandArgs)

#     & kubectl --context $ExpectedContext @CommandArgs
#     if ($LASTEXITCODE -ne 0) {
#         throw "kubectl failed: kubectl --context $ExpectedContext $($CommandArgs -join ' ')"
#     }
# }

# Write-Host "Bootstrapping cluster context: $ExpectedContext"
# Invoke-Kubectl -CommandArgs @("get", "--raw=/readyz")
# Invoke-Kubectl -CommandArgs @("apply", "-f", (Join-Path $PSScriptRoot "bootstrap\argocd-namespace.yaml"))
# Invoke-Kubectl -CommandArgs @("apply", "-f", (Join-Path $PSScriptRoot "gitops\argocd\resource-limits.yaml"))
# Invoke-Kubectl -CommandArgs @("apply", "--server-side", "--force-conflicts", "-n", "argocd", "-f", $argocdInstallUrl)

# if ($PrivateRepository) {
#     $username = Read-Host "GitHub username"
#     $secureToken = Read-Host "GitHub token (read-only access to this repository)" -AsSecureString
#     $tokenPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureToken)
#     try {
#         $token = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($tokenPointer)
#     }
#     finally {
#         [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($tokenPointer)
#     }

#     $repositorySecret = @{
#         apiVersion = "v1"
#         kind = "Secret"
#         metadata = @{
#             name = "cloudops-repository"
#             namespace = "argocd"
#             labels = @{ "argocd.argoproj.io/secret-type" = "repository" }
#         }
#         type = "Opaque"
#         stringData = @{
#             type = "git"
#             url = $repoUrl
#             username = $username
#             password = $token
#         }
#     } | ConvertTo-Json -Depth 6
#     $repositorySecret | & kubectl --context $ExpectedContext apply -f -
#     if ($LASTEXITCODE -ne 0) {
#         throw "Could not configure the private GitHub repository credentials."
#     }
#     $token = $null
#     $repositorySecret = $null
# }

# Invoke-Kubectl -CommandArgs @("apply", "-f", (Join-Path $PSScriptRoot "gitops\root\root-app.yaml"))

# Write-Host "Bootstrap submitted. Argo CD will reconcile the applications from Git."
