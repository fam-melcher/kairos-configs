# 0019 — Cilium bootstrap at genesis

- Status: Accepted (amended 2026-12-11)
- Date: 2026-12-09

## Context

The first server of a new cluster (`10-server-init.yaml`) starts k3s with
`flannel-backend: none` and `disable-kube-proxy: true` ([ADR 0018](0018-cluster-critical-settings-at-install.md)).
Cilium is managed by Argo CD from `kairos-gitops`, but Argo CD's own pods need
a CNI to start. Without something else installing Cilium, a new cluster
deadlocks.

## Problem

How does the genesis node get Cilium before Argo CD exists, without leaving a
second owner of the Cilium objects behind?

## Considered Alternatives

1. **k3s `HelmChart` CR.** A standing object that keeps reconciling and
   competes with Argo CD for the same release; deleting it uninstalls the
   chart. Same reason as [ADR 0017](0017-argocd-bootstrap-one-shot-apply.md).
2. **Download a published rendered manifest at boot.** Needs a CI-published
   artifact and a pinned checksum that drifts with every Cilium change.
3. **Commit the rendered manifest here.** 2400+ lines to keep in sync with
   `kairos-gitops`.
4. **Render at ISO build from `kairos-gitops`, carry it in a generated
   fragment, apply once.** Chosen.

## Decision

`scripts/build-iso.sh` resolves the cluster's `gitops-repo` (value from
`11-cluster.yaml`) `main` to one commit, fetches that commit and runs its
`scripts/render-cilium.sh`, which renders the chart version and values the
Argo CD app uses. The result goes into the ISO overlay with the commit SHA.

In the genesis branch, `iso/dispatch.sh` wraps the manifest into
`/oem/15-cilium-bootstrap.yaml`, an `initramfs` stage that writes
`/etc/kairos-cluster/cilium.yaml`. The `boot` stage of `16-argocd.yaml` applies
it once with `kubectl apply --server-side --force-conflicts
--field-manager=argocd-controller`, waits for the agent and for the operator to
be Available (one replica suffices; the second stays Pending while genesis is
the only node), and only then installs Argo CD. The existing sentinel keeps it one-shot.

Argo CD's Cilium app uses `ServerSideApply=true` and the same field manager,
so it adopts the objects without conflicts and later moves them to whatever
git says.

## Consequences

- A cluster without a Cilium app in kairos-gitops gets no ISO: the build
  fails (amended 2026-12-11; it used to warn and refuse genesis later).
  `k8s-dev` has the app now.
- The ISO build needs `git`, `kustomize`, `helm` and `yq`, and network access to
  GitHub and the chart repository.
- The bootstrap version is the repository state at ISO build time. Rebuild
  the ISO when Cilium moves by more than one minor version (Cilium supports
  only one-minor upgrades).
- The manifest stays in the genesis node's `/oem` config and is rewritten to
  `/etc/kairos-cluster/cilium.yaml` at every boot, but applied only once.
- Joining servers do not need it; the DaemonSet reaches them.
- The fragment is far below Kairos' 1 MB limit for a config file.

## Rationale

The render script is the single source for chart version and values, so
nothing in this repo can drift from what Argo CD later applies. A one-shot
apply leaves no standing object to retire.
