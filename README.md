# Cloud Operations baseline

This repository bootstraps a cluster with Argo CD and then uses an Argo CD
"app of apps" to manage Argo CD itself and the platform components declared in
Git. After the initial bootstrap, make cluster changes through Git rather than
installing components by hand.

## Repository layout

```text
.
|-- bootstrap.ps1
|-- renovate.json
|-- bootstrap/
|   `-- argocd-namespace.yaml
|-- demo/
|   |-- Dockerfile
|   |-- go.mod
|   |-- main.go
|   |-- main_test.go
|   `-- k8s/
|       |-- base/
|       |   |-- analysis-templates.yaml
|       |   |-- kustomization.yaml
|       |   |-- pdb.yaml
|       |   |-- prometheus-rbac.yaml
|       |   |-- rollout.yaml
|       |   `-- service.yaml
|       `-- overlays/
|-- scripts/
|   |-- measure-platform.ps1
|   `-- register-vcluster-prod.ps1
|-- policies/
|   |-- *.yaml (nine CEL ValidatingPolicies and one ImageValidatingPolicy)
|   `-- tests/
|       `-- <policy-case>/
|           `-- kyverno-test.yaml
`-- gitops/
    |-- root/
    |   `-- root-app.yaml
    |-- apps/
    |   |-- argocd.yaml
    |   |-- cluster-dev.yaml
    |   |-- demo-appset.yaml
    |   |-- kyverno-appset.yaml
    |   |-- metrics-server.yaml
    |   |-- prometheus-appset.yaml
    |   |-- projects.yaml
    |   |-- rollouts-appset.yaml
    |   |-- kustomization.yaml
    |   `-- vcluster-prod.yaml
    |-- argocd/
    |   |-- kustomization.yaml
    |   `-- resource-limits.yaml
    `-- projects/
        `-- platform-projects.yaml
```

`bootstrap.ps1` installs the pinned Argo CD release, creates the root
Application, waits until `vcluster-prod` reports `Healthy`, and then runs
`scripts/register-vcluster-prod.ps1` to register the logical `prod` cluster
with scoped deployer credentials. The root Application watches `gitops/apps`;
that directory declares child Applications, including the Application that
installs the AppProjects from `gitops/projects`. Those projects separate
platform infrastructure from dev and prod workloads and constrain workload
destinations.

The Argo CD child Application reconciles the pinned Argo CD install manifest
through `gitops/argocd`, so the bootstrap installation is subsequently managed
from Git. Dex and notifications are disabled. Resource requests and limits are
set for the application controller and repo server; the application controller
uses a `384Mi` request and `768Mi` memory limit after live measurements showed
repeated `OOMKilled` (exit code 137) events at `512Mi`. A `LimitRange` is
applied before Argo CD starts and then managed by Argo CD; it supplies default
CPU and memory requests and limits to containers in the `argocd` namespace.

The bootstrap namespace manifest enforces Pod Security `restricted` and also
sets `audit` and `warn` to `restricted`. After changing bootstrap-managed
namespace labels, rerun the bootstrap script with the exact current context to
apply them; Git alone does not reconcile the bootstrap namespace.

The `cluster-dev.yaml` Secret registers the local cluster with Argo CD under
the `dev` label for ApplicationSet selection. It contains connection metadata
only, not cluster credentials. `metrics-server.yaml` installs the pinned
Metrics Server chart on the host cluster; this supplies the Kubernetes Metrics
API used by `kubectl top` and resource-based HPAs. It does not provide
Prometheus history or replace Prometheus for rollout analysis.

`vcluster-prod.yaml` defines a pinned vcluster as the logical `prod` cluster.
It runs on the same host node as the `dev` cluster, so it adds isolation but
not capacity or a separate failure domain. The chart and OSS image are pinned
to v0.38.0 and use the chart's deployed etcd backend because embedded etcd is
not available in the OSS image. The vcluster control plane has a `100m` CPU /
`256Mi` memory request and a `768Mi` memory limit with `cpu: null` to prevent
the chart's default `100m` CPU limit from throttling it; etcd has a `20m` CPU /
`128Mi` memory request and `256Mi` memory limit. Keep the namespace in Pod
Security audit/warn mode: the vcluster control-plane container runs as UID 0,
so restricted enforcement would block its next pod replacement. This is a
documented platform exception; the workload namespaces enforce `restricted`.

`rollouts-appset.yaml` uses the `env=dev` and `env=prod` cluster labels to
install a resource-capped Argo Rollouts controller in both environments.
The dashboard is disabled. Prod uses Argo CD's legacy diff for this Application
because the vcluster API was dropping connections during server-side diff
dry-runs; Server-Side Apply remains enabled for synchronization. Re-enable
server-side diff only after verifying it is stable against the vcluster. The
Gateway API traffic-router plugin is a separate follow-up; do not treat this
controller installation alone as exact canary traffic splitting.

### Manual prod vcluster re-registration

`bootstrap.ps1` runs `scripts/register-vcluster-prod.ps1` automatically during
a full rebuild. When you need to refresh prod RBAC permissions without
rerunning bootstrap (for example after changing `scripts/register-vcluster-prod.ps1`):

```powershell
.\scripts\register-vcluster-prod.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT" -DryRun
.\scripts\register-vcluster-prod.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT"
```

For a normal registration, the script checks the context and vcluster health,
validates the service and certificate, and waits for the forwarded API to
become ready with the expected TLS server name. It creates a restricted
ServiceAccount for Argo CD and stores its token in the `cluster-prod` Secret
directly in `argocd`; the account has namespaced permissions in the declared
workload namespaces (`demo-prod`, `argo-rollouts`, `kyverno`, and `monitoring`)
and cluster-level permissions scoped to the Argo Rollouts and Kyverno v3.10.0
CRDs, ClusterRoles (including `kyverno-prod:check-legacy-policies` and binding
the built-in `view` ClusterRole), ClusterRoleBindings, `policies.kyverno.io`
resources, and namespace metadata. Argo CD watches only those workload
namespaces in prod, and `resource.respectRBAC` prevents inaccessible
cluster-scoped resource types from breaking its cache. These runtime
credentials are never written to Git. `-DryRun` server-side validates the
generated cluster Secret without creating it and does not test a connection to
the vcluster API or create/test the scoped deployer ServiceAccount. The
optional `-UseAdminClientCert` switch registers the cluster using the generated
vcluster admin client certificate instead of creating and using the scoped
deployer ServiceAccount; use it only when that broader credential is intended.

## Prerequisites

- A Kubernetes cluster and a kubeconfig for your own cluster.
- `kubectl` installed and available on `PATH`.
- This repository pushed to its GitHub `main` branch before bootstrapping.
- For a private repository, a GitHub token with read-only access to this
  repository.

Verify the cluster and current context in Omni before running the bootstrap.
Do not use another student's network address or workload. The lab nodes share a
network; avoid `hostNetwork` on port 80 because Envoy uses it. Keep resource
requests and limits appropriate for the lab's 2 CPU / 8 GB capacity.

The lab cluster runs Flannel as its CNI (`kube-flannel`), which does not
enforce Kubernetes `NetworkPolicy` objects. Do not rely on `NetworkPolicy`
for pod-to-pod isolation on this cluster without migrating to a
policy-enforcing CNI such as Cilium or Calico.

## Bootstrap

From the repository root in PowerShell, substitute the exact context name shown
by `kubectl config current-context`:

```powershell
.\bootstrap.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT"
```

The script refuses to run unless the current context exactly matches the
expected context. It creates the `argocd` namespace, applies the pinned Argo CD
v3.6.3 install manifest, creates the root Application, waits for
`vcluster-prod` to become `Healthy`, and runs
`scripts/register-vcluster-prod.ps1`. These operations are safe to repeat if
bootstrap is interrupted. Use `-SkipProdVCluster` only if you intentionally
want to stop before registering `vcluster-prod`.

For a private GitHub repository, use:

```powershell
.\bootstrap.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT" -PrivateRepository
```

The script prompts for your GitHub username and token, then creates the
repository credential Secret directly in the cluster. The token is not written
to this repository. Do not put credentials in Git.

## Verify and measure

```powershell
kubectl -n argocd get applications
kubectl -n argocd get pods
.\scripts\measure-platform.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT"
```

Wait for `platform-root` and `argocd` to report `Synced` and `Healthy`.
`scripts/measure-platform.ps1` produces a reproducible Markdown snapshot of
node capacity, allocated requests/limits per namespace, live `kubectl top`
usage, Argo CD sync/health details, pod restarts, and host Kyverno
`PolicyReport` findings. To pass a path for saving output, add `-OutputPath`.

## Platform components

`kyverno-appset.yaml` installs Kyverno chart 3.10.0, nine CEL
ValidatingPolicies, and one ImageValidatingPolicy in both registered
environments. The CEL policies are scoped to `demo-dev` and `demo-prod`; they
check privileged and host-namespace use, non-root execution (preventing
container-level `runAsNonRoot: false` overrides), immutable images and
approved registries (`ghcr.io/cloud-operations-ucll/` for project images),
health probes on application containers, resource requests/limits, and
dropped Linux capabilities without added capabilities. They start in `Audit`
mode so PolicyReports can be reviewed without blocking workloads. The image
policy denies unsigned demo images and requires signed SLSA provenance from
the main-branch build workflow. Because `require-signed-demo-images` matches
digest references (`@sha256:*`), tag-based references also rely on
`require-image-digests` moving from `Audit` to `Deny`. The CI workflow runs
positive and negative Kyverno CLI tests for the nine CEL policies.

`prometheus-appset.yaml` installs Prometheus chart 31.3.1 in both environments.
Optional exporters and Alertmanager are disabled, retention is limited to two
days, and resources are capped for the shared lab node. Prometheus uses
`kubernetes_sd_configs` (`role: pod`) with a namespaced `Role`/`RoleBinding`
(`demo/k8s/base/prometheus-rbac.yaml`) to scrape individual demo pods rather
than the Service ClusterIP, preserving the `rollouts_pod_template_hash` label
and preventing artificial counter resets during canary analysis. The `kyverno`
and `monitoring` namespaces start with Pod Security audit/warn labels; move
them to `enforce=restricted` only after their audit findings are checked.

`demo-appset.yaml` deploys the demo as an Argo Rollout into `demo-dev` and
`demo-prod` with `automountServiceAccountToken: false`, a 30-second graceful
termination period, and a `PodDisruptionBudget` (`maxUnavailable: 1`). The
canary passes the latest `rollouts-pod-template-hash` to Prometheus
`AnalysisTemplate` queries so error-rate and retained-memory checks evaluate
only the canary revision. The workload namespaces enforce the restricted Pod
Security Standard.

`renovate.json` schedules weekly dependency update PRs (limited to 3 open PRs
at a time with `automerge: false`) to protect the shared CI runners while
keeping base images, charts, and GitHub Actions current. The `demo` image is
excluded so digest promotion stays owned by `build-publish.yml` and
`promote-prod.yml`.

## Image delivery and promotion

`ci.yml` uses `${{ vars.RUNNER || 'ubuntu-latest' }}`, cancels superseded
runs, filters `push` events by path to protect shared runners, runs `gofmt`,
`go vet`, `go test`, Kyverno CLI tests, and Kustomize builds, and checks for
minimal CLI tools (`curl`, `tar`, `gzip`) on self-hosted runners.

The image workflow (`build-publish.yml`) runs only on `main` (or when manually
dispatched on `main`): it builds the demo image, publishes a commit-SHA tag to
GHCR, records the immutable digest, signs it keylessly with Cosign, and
publishes SLSA build provenance. It then opens a PR updating the dev overlay
digest. Argo CD deploys the dev digest only after that PR is reviewed and
merged.

After the digest has been verified in dev, run the **Promote demo image to
prod** workflow (`promote-prod.yml`) from the Actions tab with the exact
`sha256:...` digest. It verifies the signature and provenance before opening a
separate PR for the prod overlay. Do not edit the prod digest directly. Neither
workflow has Kubernetes credentials.

GHCR must allow the cluster to pull the demo image. Make the package public
after its first successful publish, or provide a separately managed pull
secret. Enable GitHub Actions to create pull requests, ensure the `RUNNER`
variable is set to `ucll-runners` when school runners are required, and
configure branch protection for `main` to require the
`CI / Tests and manifest validation` check and a human review for
digest-promotion PRs. The generated PR workflows dispatch CI explicitly
because PRs created with `GITHUB_TOKEN` do not automatically trigger
`pull_request` workflows.

The initial overlay digest is a placeholder (`sha256:0000...`) until the first
main-branch image build produces a signed image. Until that dev-digest PR is
merged, `demo-dev` is blocked by `require-signed-demo-images` and `demo-prod`
remains in `ImagePullBackOff`.

### Canary failure experiments

For each experiment, change only the corresponding value in
`demo/k8s/overlays/dev/rollout-patch.yaml`, open and merge a PR, then send
traffic to `demo-dev` while the canary is progressing:

- Error-rate rollback: set `ERROR_RATE_PERCENT` to `"50"`.
- Memory-leak rollback: set `LEAK_BYTES_PER_SECOND` to `"1048576"`.

Port-forward the service with
`kubectl --context YOUR-DEV-CONTEXT -n demo-dev port-forward service/demo 18080:8080`,
then send requests to `http://127.0.0.1:18080/`. Observe the Rollout and its
analysis runs with `kubectl --context YOUR-DEV-CONTEXT -n demo-dev get rollout,analysisruns`.
After collecting the failed analysis and rollback state, revert the experiment
value through another PR. Do not apply a manual patch to the live cluster.

### Metrics Server verification

After merging the Metrics Server Application through Git, verify it with:

```powershell
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl top nodes
kubectl top pods -A
```

The lab's Talos kubelet certificate currently fails IP SAN validation from
Metrics Server. The chart therefore sets `--kubelet-insecure-tls` so metrics
can be collected. This disables verification of kubelet serving certificates
and is a lab-specific exception, not a production setting. Remove it if the
kubelet certificate is corrected to validate for the node address.

## Recovery

If bootstrap or reconciliation fails, first check your cluster status in Omni,
then inspect the exact `kubectl` error, pod events, and Argo CD application
events. If the cluster itself is unavailable, contact your lecturer with the
cluster name, what you tried, and the exact error message.