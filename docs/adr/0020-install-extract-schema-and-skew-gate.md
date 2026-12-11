# 0020 — Install-time extraction, schema version and k3s skew gate

- Status: Accepted
- Date: 2026-12-11

## Context

`kairos-gitops` NodeOps (ADR 0016 there) are the single source of host
configuration. A node installed from the ISO used to boot without them and let
every NodeOp write its file, drain and reboot the node once. Two writers of
the k3s drop-ins (role files here, NodeOps there) also had to be kept equal by
hand ([ADR 0018](0018-cluster-critical-settings-at-install.md)).

`kairos-gitops` ADR 0030 defines what the installer may take: a per-cluster
`install-extract.list`, outcome preflights, and a boot-time kube-vip render.
This ADR is the installer side of that contract.

A second problem: an ISO built before an upgrade round installs a k3s that the
running cluster no longer accepts (or that is too new for it).

## Problem

How does the installer take the NodeOp payloads safely and reproducibly, and
how does it stop an ISO whose k3s does not fit the running cluster?

## Considered Alternatives

1. **Copy the host config into this repository.** Two writers; rejected in
   ADR 0018.
2. **Fetch the NodeOps by directory listing or from the branch tip.** Misses
   unreferenced drafts only by luck, and two fetches can see two states.
3. **Resolve one commit per repository, read an explicit list, extract the
   heredoc payloads.** Chosen.
4. **Skew check against the running cluster with credentials read from the
   cluster.** A node cannot read secrets from a cluster it has not joined.
   Instead the token is a SOPS file like the k3s token. Chosen.

## Decision

### Build

`scripts/build-iso.sh <branch> <cluster>` resolves `kairos-gitops` `main` to
one commit and takes everything from it. Prod ISOs are built from `main`
(ADR 0012); `dev` is the staging branch. It fails, with no warn-and-skip, when
any of these is missing:

- the cluster's single `NodeOpUpgrade` in `upgrades/`: its `spec.image` gives
  the Kairos, Hadron and k3s versions (the `K8S_VERSION` and similar overrides
  are gone);
- the cluster's Cilium app, rendered as in ADR 0019;
- `apps/argocd/version-patch.yaml`: the Argo CD bootstrap pin. The install
  manifest is downloaded at build time and its sha256 is baked in next to the
  version, instead of a hard-coded tag;
- `install-extract.list` with a matching schema version.

### Dispatcher

When the node's file appears (polling stays on the branch URL), the dispatcher
makes one commit lookup per repository (`kairos-configs` branch,
`kairos-gitops` `main`) and fetches everything else from
`raw.githubusercontent.com/<owner>/<repo>/<sha>/`.

Extraction (`iso/bootstrap-lib.sh`) runs before anything is staged:

1. Read `install-extract.list`. `BOOTSTRAP_SCHEMA_VERSION` in its header must
   equal the constant in `iso/dispatch.sh`; a mismatch aborts.
2. Each entry must be a plain file name and in the `resources:` of
   `node-ops/kustomization.yaml`.
3. `yq` reads `.spec.command[2]`; the payload is what lies between the exact
   line `cat > /host/oem/<NN>-<name>.yaml << 'EOF'` and the line `EOF`. It
   must start with `#cloud-config` and have a `stages` map.
4. The payloads and every fragment go to temp directories and are moved to
   `/oem` only after all checks, including the skew gate, passed. A failed
   dispatch leaves `/oem` untouched. `upgrades/` is never read.

The schema version changes when these rules change, in both repositories.

The build and the install each resolve `kairos-gitops` `main`, so they can see
two commits. The build writes its commit to `dispatch.env` as
`GITOPS_BUILD_SHA`; the dispatcher logs both and warns, without failing, when
they differ. The install uses the newer commit.

### k3s skew gate (joins only)

The ISO's k3s minor must satisfy `max-1 <= iso <= min+1`, where min and max
run over all control-plane nodes, Ready or not: a node one minor newer is the
normal state during an upgrade round, and Kubernetes allows one minor between
API servers. At least one control-plane node must be Ready with a heartbeat
within 15 minutes. This window is for servers; both clusters have servers
only. A future agent node must satisfy `iso <= min` instead, because a kubelet
must not be newer than any API server. An API or token failure aborts. A
difference from the current round's image only warns.

The node list is read with a bootstrap token: no expiry, group
`system:bootstrappers:join-check`, a ClusterRole that may get and list nodes.
`scripts/add-join-check-token.sh` (called by `add-cluster.sh`) creates
`clusters/<c>/secrets/join-check-token.sops.yaml`. At genesis the dispatcher
decrypts it and `16-argocd.yaml` creates the Secret and RBAC; a joining node
decrypts the same file with the ISO's age key. Nothing is read from the
cluster. See Migration below for existing clusters.

TLS: `scripts/record-ca-hash.sh` writes the sha256 of the cluster CA to
`clusters/<c>/config/ca-hash` after genesis. If present, the dispatcher
fetches `/cacerts`, compares, and verifies the API with that CA. If absent it
accepts the unverified certificate, logs that, and relies on the token's
scope (get and list nodes only). The `curl -k` of the role probe in ADR 0011
only reads the certificate and sends no credential.

## Migration

Only genesis creates the Secret and RBAC, and a join reads the SOPS file, so
an existing cluster needs both once:

1. For each cluster run `scripts/add-join-check-token.sh <cluster>` and commit
   the file.
2. For a running cluster run
   `scripts/apply-join-check-token.sh <cluster> <kube-context>` once. It
   decrypts the file into a variable and applies the same Secret, ClusterRole
   and ClusterRoleBinding as `16-argocd.yaml`.

Genesis and joins fail until the SOPS file exists.

ISOs built before this change must not be used any more: they install servers
without the Cilium and secrets-encryption drop-ins and without kube-vip.
Destroy them.

## Consequences

- The ISO needs network access to the GitHub API and `raw` at install, as
  before for `raw`.
- The unauthenticated API allows 60 lookups an hour per address; an install
  uses two.
- The join-check token sits in `/oem` of the genesis node, like the k3s token.
- A reinstall after an upgrade round needs a new ISO. The gate says so.
- The old kube-vip one-shot render (`configs/cluster/15-kube-vip.yaml`) is
  removed once every cluster has the `kube-vip-boot-render` NodeOp; it reverses
  the "no live-edit revert" reasoning of [ADR 0016](0016-one-shot-render-sentinel-fix.md),
  recorded in `kairos-gitops` ADR 0030.
- Unverified until the Proxmox dry run: that k3s accepts the bootstrap token
  without extra flags, that `/cacerts` returns the CA, and that yip writes
  the payload bytes unchanged.

## Rationale

One commit per repository makes an install repeatable and keeps the list, the
kustomization and the payloads consistent. Reading the list instead of a
directory keeps drafts out. The gate costs one API call and replaces a join
failure deep inside k3s with a message before the disk is touched.
