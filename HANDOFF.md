# Project handoff

## Current state

- Work is on branch `fix/prod-argocd-cache-rbac`, based on `a597e84`.
- Changes are local and uncommitted. Nothing has been pushed, merged, or applied
  to a live cluster.
- The production-cluster registration script was run with `-DryRun`; its Secret
  passed server-side validation and was not created.
- Docker image build/publish and live Argo CD, Kyverno, Prometheus, and Rollouts
  behavior remain unverified because no image has been published and no
  resources have been applied for this work.

## Implemented

- Git-managed dev/prod demo Rollouts, Prometheus analysis templates, and
  resource-capped Kyverno and Prometheus ApplicationSets.
- Nine CEL Kyverno policy cases in Audit mode, with positive and negative CLI
  tests; a separate image policy requires the signed demo image and provenance.
- GitHub workflows for CI, signed image publishing/dev digest PRs, and verified
  prod promotion PRs. All use
  `${{ vars.RUNNER || 'ubuntu-latest' }}`. The image publisher now rejects
  non-main refs, and the prod verifier does not request an OIDC token.
- Dev/prod overlay patches use JSON patches so environment-value changes do
  not replace the custom Rollout container list and discard its settings.
- The prod registration script includes the `monitoring` namespace and scoped
  access needed by the Prometheus application.

## Verified locally

- `gofmt`, `go test ./...`, and `go vet ./...` passed for the Go demo.
- `actionlint` passed on the workflows before the last small permission/branch
  guard edits; rerun it.
- Kyverno CLI v1.20.0: all nine policy test cases pass; the image policy
  loads and evaluates against the valid fixture.
- Kustomize renders the dev and prod overlays with the digest image, readiness
  probe, security context, and both experiment environment variables intact.
- Kustomize builds for Argo CD, apps, and policies passed previously; rerun all
  five paths after final edits.
- Prometheus chart 31.3.1 was checksum-verified and rendered with the demo
  scrape target and resource/security settings.
- `git diff --check` passed before the last workflow edits.
- The Linux Docker engine is unavailable locally; container build was skipped.

## Commands

Run from the repository root in PowerShell:

```powershell
Set-Location "C:\Users\harol\Desktop\Cloud Operations\Solo Project\cloud-operations-2627-evaluation-individual-r1001772"

# Go service
Push-Location demo
gofmt -l *.go
go test ./...
go vet ./...
Pop-Location

# Render all GitOps and workload Kustomize roots
kubectl kustomize gitops\argocd
kubectl kustomize gitops\apps
kubectl kustomize policies
kubectl kustomize demo\k8s\overlays\dev
kubectl kustomize demo\k8s\overlays\prod

# Workflow syntax and whitespace
actionlint .github\workflows\ci.yml .github\workflows\build-publish.yml .github\workflows\promote-prod.yml
git diff --check

# Safe prod registration validation only; use the exact current context
.\scripts\register-vcluster-prod.ps1 -ExpectedContext "YOUR-CLUSTER-CONTEXT" -DryRun
```

Kyverno CLI test command after installing Kyverno CLI v1.20.0:

```powershell
Get-ChildItem policies\tests -Directory |
  Where-Object { Test-Path (Join-Path $_.FullName "kyverno-test.yaml") } |
  ForEach-Object { kyverno test $_.FullName --require-tests }
```

## Next steps before merge

1. Rerun `actionlint`, all five Kustomize builds, and `git diff --check`.
2. Inspect the final diff, then commit/push and open a PR when ready.
3. In GitHub settings, permit Actions to create pull requests, require the CI
   check and human review, and ensure the GHCR package can be pulled by the
   clusters (make it public or configure a pull secret).
4. After merge, reconcile Argo CD, confirm the first signed image publish, and
   merge the generated dev-digest PR. Test the dev rollout before dispatching
   prod promotion with that exact digest.
5. Complete the two canary rollback experiments, review Kyverno PolicyReports
   before moving namespace policies from Audit to enforcement, and capture the
   required assignment evidence/report.

Do not run the normal prod registration command, promote an image, or apply
cluster changes until the changes are reviewed and the intended cluster context
is confirmed.
