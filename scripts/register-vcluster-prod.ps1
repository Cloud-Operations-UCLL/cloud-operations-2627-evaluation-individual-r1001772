param(
    [Parameter(Mandatory = $true)]
    [string]$ExpectedContext,

    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

$vclusterNamespace = "vcluster-prod"
$vclusterService = "prod"
$vclusterSecretName = "vc-prod"
$servingSecretName = "prod-certs"
$argocdNamespace = "argocd"
$clusterSecretName = "cluster-prod"

$currentContext = (& kubectl config current-context).Trim()
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the current kubectl context. Check your kubeconfig."
}
if ($currentContext -ne $ExpectedContext) {
    throw "Current context '$currentContext' does not match -ExpectedContext '$ExpectedContext'."
}

$applicationJson = & kubectl --context $ExpectedContext -n $argocdNamespace get application vcluster-prod -o json
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the vcluster-prod Argo CD Application."
}
$application = ($applicationJson -join "`n") | ConvertFrom-Json
if ($application.status.health.status -ne "Healthy") {
    throw "The vcluster-prod Application must be Healthy before registration."
}

$serviceJson = & kubectl --context $ExpectedContext -n $vclusterNamespace get service $vclusterService -o json
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the vcluster Service."
}
$service = ($serviceJson -join "`n") | ConvertFrom-Json
if ($service.spec.type -ne "ClusterIP" -or $service.spec.clusterIP -eq "None") {
    throw "The vcluster Service must have a ClusterIP."
}
if (-not ($service.spec.ports | Where-Object { $_.port -eq 443 })) {
    throw "The vcluster Service does not expose port 443."
}

$sourceSecretJson = & kubectl --context $ExpectedContext -n $vclusterNamespace get secret $vclusterSecretName -o json
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the generated vcluster credential Secret."
}
$sourceSecret = ($sourceSecretJson -join "`n") | ConvertFrom-Json

$servingSecretJson = & kubectl --context $ExpectedContext -n $vclusterNamespace get secret $servingSecretName -o json
if ($LASTEXITCODE -ne 0) {
    throw "Could not read the vcluster serving certificate."
}
$servingSecret = ($servingSecretJson -join "`n") | ConvertFrom-Json
$servingCertificateBytes = [Convert]::FromBase64String($servingSecret.data.'apiserver.crt')
$servingCertificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($servingCertificateBytes)
$subjectAlternativeName = $servingCertificate.Extensions |
    Where-Object { $_.Oid.FriendlyName -eq "Subject Alternative Name" }
if (-not $subjectAlternativeName -or $subjectAlternativeName.Format($false) -notmatch '(^|,\s*)DNS Name=prod(,|$)') {
    throw "The vcluster serving certificate does not contain the expected 'prod' DNS name."
}

$caData = $sourceSecret.data.'certificate-authority'
$certData = $sourceSecret.data.'client-certificate'
$keyData = $sourceSecret.data.'client-key'
if (-not $caData -or -not $certData -or -not $keyData) {
    throw "The generated vcluster Secret is missing CA or client certificate data."
}

$server = "https://$vclusterService.$vclusterNamespace.svc.cluster.local:443"
$clusterConfig = @{
    tlsClientConfig = @{
        insecure = $false
        serverName = $vclusterService
        caData = $caData
        certData = $certData
        keyData = $keyData
    }
} | ConvertTo-Json -Compress -Depth 4

$clusterSecret = @{
    apiVersion = "v1"
    kind = "Secret"
    metadata = @{
        name = $clusterSecretName
        namespace = $argocdNamespace
        labels = @{
            "argocd.argoproj.io/secret-type" = "cluster"
            env = "prod"
        }
    }
    type = "Opaque"
    stringData = @{
        name = "prod"
        server = $server
        config = $clusterConfig
    }
} | ConvertTo-Json -Depth 8

$kubectlArgs = @("--context", $ExpectedContext, "apply", "-f", "-")
if ($DryRun) {
    $kubectlArgs += "--dry-run=server"
}

$clusterSecret | & kubectl @kubectlArgs
if ($LASTEXITCODE -ne 0) {
    throw "Could not register the vcluster with Argo CD."
}
if ($DryRun) {
    Write-Host "Server-side dry run succeeded; no Secret was created."
}
