# Cloud Operations baseline

This repository bootstraps a cluster with Argo CD and then uses an Argo CD
"app of apps" to manage Argo CD itself and the platform components declared in
Git. After the initial bootstrap, make cluster changes through Git rather than
installing components by hand.

## Repository layout

```text
.
|-- bootstrap.ps1
|-- bootstrap/
|   `-- argocd-namespace.yaml
|-- scripts/
|   `-- register-vcluster-prod.ps1
`-- gitops/
    |-- root/
    |   `-- root-app.yaml
    |-- apps/
    |   |-- argocd.yaml
    |   |-- cluster-dev.yaml
    |   |-- metrics-server.yaml
    |   |-- projects.yaml
    |   |-- rollouts-appset.yaml
    |   `-- vcluster-prod.yaml
    |-- argocd/
    |   |-- kustomization.yaml
    |   `-- resource-limits.yaml
    `-- projects/
        `-- platform-projects.yaml
```

`bootstrap.ps1` installs the pinned Argo CD release and creates the root
Application. The root Application watches `gitops/apps`; that directory
declares child Applications, including the Application that installs the
AppProjects from `gitops/projects`. Those projects separate platform
infrastructure from dev and prod workloads and constrain workload destinations.
The Argo CD child Application reconciles the pinned Argo CD install manifest,
so the bootstrap installation is subsequently managed from Git. The Dex and
notifications components are disabled, and resource requests and limits are
set for the application controller and repo server. A `LimitRange` is applied
before Argo CD starts and then managed by Argo CD; it supplies default CPU and
memory requests and limits to containers in the `argocd` namespace.

The bootstrap namespace manifest enforces Pod Security `restricted` and also
sets `audit` and `warn` to `restricted`. After changing bootstrap-managed
namespace labels, rerun the bootstrap script with the exact current context to
apply them; Git alone does not reconcile the bootstrap namespace.

The `cluster-dev.yaml` Secret registers the local cluster with Argo CD under
the `dev` label for later ApplicationSet selection. It contains connection
metadata only, not cluster credentials. `metrics-server.yaml` installs the
pinned Metrics Server chart on the host cluster; this supplies the Kubernetes
Metrics API used by `kubectl top` and resource-based HPAs. It does not provide
Prometheus history or replace Prometheus for rollout analysis.

`vcluster-prod.yaml` defines a pinned vcluster as the logical `prod` cluster.
It runs on the same host node as the `dev` cluster, so it adds isolation but
not capacity or a separate failure domain. The chart and OSS image are pinned
to v0.38.0 and uses the chart's deployed etcd backend because embedded etcd is
not available in the OSS image. The vcluster has a 256 MiB request and 768 MiB
memory limit; etcd has a 128 MiB request and 256 MiB limit. Keep the namespace
in Pod Security audit/warn mode: the vcluster control-plane container runs as
UID 0, so restricted enforcement would block its next pod replacement. This is
a documented platform exception; the workload namespaces should still move to
enforce after audit findings are resolved.

`rollouts-appset.yaml` uses the `env=dev` and `env=prod` cluster labels to
install a resource-capped Argo Rollouts controller in both environments.
The dashboard is disabled. Prod uses Argo CD's legacy diff for this Application
because the vcluster API was dropping connections during server-side diff
dry-runs; Server-Side Apply remains enabled for synchronization. Re-enable
server-side diff only after verifying it is stable against the vcluster. The
Gateway API traffic-router plugin is a separate follow-up; do not treat this
controller installation alone as exact canary traffic splitting.

After the `vcluster-prod` Application is Healthy, register it with Argo CD:

```powershell
.\scripts\register-vcluster-prod.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT" -DryRun
.\scripts\register-vcluster-prod.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT"
```

For a normal registration, the script checks the context and vcluster health,
validates the service and certificate, and waits for the forwarded API to
become ready with the expected TLS server name. It creates a restricted
ServiceAccount for Argo CD and stores its token in the `cluster-prod` Secret
directly in `argocd`; the account has namespaced permissions in the declared
workload namespaces and cluster-level permissions only for the Rollouts
CRDs/RBAC resources and namespace metadata. These runtime credentials are
never written to Git. `-DryRun` server-side validates the generated cluster
Secret without creating it and does not test a connection to the vcluster API
or create/test the scoped deployer ServiceAccount. The optional
`-UseAdminClientCert` switch registers the cluster using the generated vcluster
admin client certificate instead of creating and using the scoped deployer
ServiceAccount; use it only when that broader credential is intended.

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

## Bootstrap

From the repository root in PowerShell, substitute the exact context name shown
by `kubectl config current-context`:

```powershell
.\bootstrap.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT"
```

The script refuses to run unless the current context exactly matches the
expected context. It creates the `argocd` namespace, applies the pinned Argo CD
v3.6.3 install manifest, and creates the root Application. These operations are
safe to repeat if bootstrap is interrupted.

For a private GitHub repository, use:

```powershell
.\bootstrap.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT" -PrivateRepository
```

The script prompts for your GitHub username and token, then creates the
repository credential Secret directly in the cluster. The token is not written
to this repository. Do not put credentials in Git.

## Verify

```powershell
kubectl -n argocd get applications
kubectl -n argocd get pods
```

Wait for `platform-root` and `argocd` to report `Synced` and `Healthy`. To
verify that the baseline is reproducible, rebuild or reset your own cluster
when permitted, then run the same bootstrap command and confirm Argo CD
reconciles from Git without manually installing components afterward.

## Add platform components

Add each component as an Argo CD `Application` manifest under `gitops/apps/`.
Keep its configuration in Git and pin chart or manifest versions. For later
delivery and policy topics, Prometheus is a useful addition; it is not installed
by this minimal baseline, so cluster capacity can be considered before adding
it.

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
then inspect the exact `kubectl` error and Argo CD application events. If the
cluster itself is unavailable, contact your lecturer with the cluster name,
what you tried, and the exact error message.
