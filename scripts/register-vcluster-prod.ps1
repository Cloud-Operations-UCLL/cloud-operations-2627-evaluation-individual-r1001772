param(
    [Parameter(Mandatory = $true)]
    [string]$ExpectedContext,

    [switch]$DryRun,

    [switch]$UseAdminClientCert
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

if ($UseAdminClientCert -or $DryRun) {
    $clusterConfig = @{
        tlsClientConfig = @{
            insecure = $false
            serverName = $vclusterService
            caData = $caData
            certData = $certData
            keyData = $keyData
        }
    } | ConvertTo-Json -Compress -Depth 4
}
else {
    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("vc-reg-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir | Out-Null
    $caFile = Join-Path $tempDir "ca.crt"
    $certFile = Join-Path $tempDir "client.crt"
    $keyFile = Join-Path $tempDir "client.key"
    $pfJob = $null

    try {
        [IO.File]::WriteAllBytes($caFile, [Convert]::FromBase64String($caData))
        [IO.File]::WriteAllBytes($certFile, [Convert]::FromBase64String($certData))
        [IO.File]::WriteAllBytes($keyFile, [Convert]::FromBase64String($keyData))

        # Use the generated kubeconfig to bootstrap the scoped ServiceAccount inside the vcluster.
        $vcKubeconfig = Join-Path $tempDir "vc.kubeconfig"
        @"
apiVersion: v1
kind: Config
clusters:
- name: prod
  cluster:
    server: https://127.0.0.1:8443
    tls-server-name: $vclusterService
    certificate-authority: $caFile
users:
- name: bootstrap-admin
  user:
    client-certificate: $certFile
    client-key: $keyFile
contexts:
- name: prod
  context:
    cluster: prod
    user: bootstrap-admin
current-context: prod
"@ | Set-Content -Path $vcKubeconfig

        $pfJob = Start-Job -ScriptBlock {
            param($ctx, $ns, $svc)
            & kubectl --context $ctx -n $ns port-forward "svc/$svc" 8443:443
        } -ArgumentList $ExpectedContext, $vclusterNamespace, $vclusterService

        $apiReady = $false
        $lastReadyProbe = ""
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            if ($pfJob.State -in @("Completed", "Failed", "Stopped")) {
                $portForwardOutput = (Receive-Job -Job $pfJob 2>&1 | Out-String).Trim()
                throw "The vcluster port-forward exited before the API became ready. $portForwardOutput"
            }

            $previousErrorActionPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $readyResponse = & kubectl --kubeconfig $vcKubeconfig --request-timeout=2s get --raw=/readyz 2>&1
                $readyExitCode = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $previousErrorActionPreference
            }
            $lastReadyProbe = ($readyResponse -join "").Trim()
            if ($readyExitCode -eq 0 -and $lastReadyProbe -eq "ok") {
                $apiReady = $true
                break
            }

            Start-Sleep -Seconds 1
        }
        if (-not $apiReady) {
            throw "The vcluster API did not become ready through the port-forward within 30 seconds. Last probe: $lastReadyProbe"
        }

        $rbacManifest = @"
apiVersion: v1
kind: Namespace
metadata:
  name: demo-prod
  labels:
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: argo-rollouts
  labels:
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: kyverno
  labels:
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: monitoring
  labels:
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-deployer
  namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: argocd-deployer-token
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: argocd-deployer
type: kubernetes.io/service-account-token
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-prod-namespaced-deployer
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-prod-platform-deployer
rules:
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    verbs: ["get", "list", "watch", "create"]
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    resourceNames:
      # Argo Rollouts
      - analysisruns.argoproj.io
      - analysistemplates.argoproj.io
      - clusteranalysistemplates.argoproj.io
      - experiments.argoproj.io
      - rollouts.argoproj.io
      # Kyverno v3.10.0
      - cleanuppolicies.kyverno.io
      - clustercleanuppolicies.kyverno.io
      - clusterephemeralreports.reports.kyverno.io
      - clusterpolicies.kyverno.io
      - clusterpolicyreports.wgpolicyk8s.io
      - deletingpolicies.policies.kyverno.io
      - ephemeralreports.reports.kyverno.io
      - generatingpolicies.policies.kyverno.io
      - globalcontextentries.kyverno.io
      - imagevalidatingpolicies.policies.kyverno.io
      - mutatingpolicies.policies.kyverno.io
      - namespaceddeletingpolicies.policies.kyverno.io
      - namespacedgeneratingpolicies.policies.kyverno.io
      - namespacedimagevalidatingpolicies.policies.kyverno.io
      - namespacedmutatingpolicies.policies.kyverno.io
      - namespacedvalidatingpolicies.policies.kyverno.io
      - policies.kyverno.io
      - policyexceptions.kyverno.io
      - policyexceptions.policies.kyverno.io
      - policyreports.wgpolicyk8s.io
      - updaterequests.kyverno.io
      - validatingpolicies.policies.kyverno.io
    verbs: ["update", "patch", "delete"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterroles"]
    verbs: ["get", "list", "watch", "create"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterroles"]
    resourceNames:
      # Argo Rollouts
      - argo-rollouts-prod
      - argo-rollouts-prod-aggregate-to-admin
      - argo-rollouts-prod-aggregate-to-edit
      - argo-rollouts-prod-aggregate-to-view
      # Kyverno v3.10.0 (incl. PreSync hook)
      - kyverno-prod:check-legacy-policies
      - kyverno-prod:admission-controller
      - kyverno-prod:admission-controller:core
      - kyverno-prod:background-controller
      - kyverno-prod:background-controller:core
      - kyverno-prod:rbac:admin:policies
      - kyverno-prod:rbac:admin:policyreports
      - kyverno-prod:rbac:admin:reports
      - kyverno-prod:rbac:admin:updaterequests
      - kyverno-prod:rbac:view:policies
      - kyverno-prod:rbac:view:policyreports
      - kyverno-prod:rbac:view:reports
      - kyverno-prod:rbac:view:updaterequests
      - kyverno-prod:reports-controller
      - kyverno-prod:reports-controller:core
    verbs: ["update", "patch", "delete", "escalate", "bind"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterroles"]
    resourceNames: ["view"]
    verbs: ["bind"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterrolebindings"]
    verbs: ["get", "list", "watch", "create"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterrolebindings"]
    resourceNames:
      # Argo Rollouts
      - argo-rollouts-prod
      # Kyverno v3.10.0 (incl. PreSync hook)
      - kyverno-prod:check-legacy-policies
      - kyverno-prod:admission-controller
      - kyverno-prod:admission-controller:view
      - kyverno-prod:background-controller
      - kyverno-prod:background-controller:view
      - kyverno-prod:reports-controller
      - kyverno-prod:reports-controller:view
    verbs: ["update", "patch", "delete"]
  - apiGroups: ["policies.kyverno.io"]
    resources:
      - validatingpolicies
      - imagevalidatingpolicies
      - policyexceptions
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: [""]
    resources: ["namespaces"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["namespaces"]
    resourceNames: ["demo-prod", "argo-rollouts", "kyverno", "monitoring"]
    verbs: ["update", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: argocd-prod-platform-deployer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-prod-platform-deployer
subjects:
  - kind: ServiceAccount
    name: argocd-deployer
    namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-deployer-namespaced
  namespace: demo-prod
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-prod-namespaced-deployer
subjects:
  - kind: ServiceAccount
    name: argocd-deployer
    namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-deployer-namespaced
  namespace: argo-rollouts
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-prod-namespaced-deployer
subjects:
  - kind: ServiceAccount
    name: argocd-deployer
    namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-deployer-namespaced
  namespace: kyverno
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-prod-namespaced-deployer
subjects:
  - kind: ServiceAccount
    name: argocd-deployer
    namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-deployer-namespaced
  namespace: monitoring
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: argocd-prod-namespaced-deployer
subjects:
  - kind: ServiceAccount
    name: argocd-deployer
    namespace: kube-system
"@
        $rbacManifest | & kubectl --kubeconfig $vcKubeconfig apply --server-side --field-manager=register-vcluster-prod -f -
        if ($LASTEXITCODE -ne 0) {
            throw "Could not configure scoped ServiceAccount inside vcluster-prod."
        }

        $bearerTokenB64 = $null
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            $tokenResponse = & kubectl --kubeconfig $vcKubeconfig --request-timeout=2s -n kube-system get secret argocd-deployer-token -o jsonpath='{.data.token}' 2>$null
            if ($LASTEXITCODE -eq 0 -and $tokenResponse) {
                $bearerTokenB64 = ($tokenResponse -join "").Trim()
                break
            }
            Start-Sleep -Seconds 1
        }
        if (-not $bearerTokenB64) {
            throw "The argocd-deployer ServiceAccount token was not available within 30 seconds."
        }
        $bearerToken = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($bearerTokenB64))

        $clusterConfig = @{
            bearerToken = $bearerToken
            tlsClientConfig = @{
                insecure = $false
                serverName = $vclusterService
                caData = $caData
            }
        } | ConvertTo-Json -Compress -Depth 4
    }
    finally {
        if ($pfJob) {
            Stop-Job $pfJob -ErrorAction SilentlyContinue
            Remove-Job $pfJob -Force -ErrorAction SilentlyContinue
        }
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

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
        namespaces = "demo-prod,argo-rollouts,kyverno,monitoring"
        clusterResources = "true"
        config = $clusterConfig
    }
} | ConvertTo-Json -Depth 8

$kubectlArgs = @("--context", $ExpectedContext, "apply", "--server-side", "--field-manager=register-vcluster-prod", "-f", "-")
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