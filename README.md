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
`-- gitops/
    |-- root/
    |   `-- root-app.yaml
    |-- apps/
    |   `-- argocd.yaml
    `-- argocd/
        |-- kustomization.yaml
        `-- resource-limits.yaml
```

`bootstrap.ps1` installs the pinned Argo CD release and creates the root
Application. The root Application watches `gitops/apps`; that directory
declares child Applications. The Argo CD child Application reconciles the
pinned Argo CD install manifest, so the bootstrap installation is subsequently
managed from Git. A `LimitRange` is applied before Argo CD starts and then
managed by Argo CD; it supplies default CPU and memory requests and limits to
containers in the `argocd` namespace.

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

## Recovery

If bootstrap or reconciliation fails, first check your cluster status in Omni,
then inspect the exact `kubectl` error and Argo CD application events. If the
cluster itself is unavailable, contact your lecturer with the cluster name,
what you tried, and the exact error message.
