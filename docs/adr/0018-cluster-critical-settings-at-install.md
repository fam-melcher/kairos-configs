# 0018 — Cluster-critical settings at install time

- Status: Accepted
- Date: 2026-12-09

## Context

The running cluster follows the upgrade rounds of `kairos-gitops`: Kairos
4.8.0 on Hadron v0.6.3 with k3s v1.36.6-k3s1. The ISO still built Kairos
4.1.2, Hadron v0.4.0 and k3s v1.35.5-k3s1.

k3s refuses to start a joining server whose critical arguments differ from
the cluster's (`CriticalControlArgs`, for example `secrets-encryption`,
`secrets-encryption-provider`, `flannel-backend`, `disable-network-policy`).
The cluster runs with secrets encryption (secretbox) and Cilium instead of
flannel and kube-proxy. Until now only `kairos-gitops` NodeOps wrote these
values, and a NodeOp reaches a node only after it has joined. A server
installed from the ISO could therefore not join.

Since Kairos 4.4.0, `/usr/libexec` is no longer a persistent path, but the
kubelet needs it writable. `kairos-gitops` fixes running nodes with a NodeOp
that writes `/oem/10_user_custom_mounts.yaml`.

## Problem

Which settings belong in the install config, which stay in NodeOps, and how
does a fresh node end up consistent with the running cluster?

## Considered Alternatives

1. **Keep everything in NodeOps.** One place, but a new server can never join,
   because the NodeOps run too late.
2. **Duplicate all NodeOp content in the install config.** Joins work, but
   every setting has two writers that can drift.
3. **Split by when the setting is needed.** Critical args and anything needed
   before the first k3s start go into the install config; the rest stays in
   NodeOps. Chosen.

## Decision

Settings that k3s compares on join, and anything needed before the first k3s
start, go into the install config. Everything else stays in `kairos-gitops`
NodeOps only, so each setting has one source.

In the install config (this repo):

- `configs/roles/10-server-init.yaml` and `10-server-join.yaml`: initramfs
  stages writing `96-secrets-encryption.yaml` and `97-cilium.yaml` under
  `/etc/rancher/k3s/config.yaml.d/`. The content is byte-identical to what the
  NodeOps `k3s-secrets-encryption` and `k3s-cilium` write.
- `configs/base/00-base.yaml`: `install.ephemeral_mounts: ["/usr/libexec"]`.
  kairos-agent then writes an equivalent `/oem/10_user_custom_mounts.yaml`,
  with the value unquoted; the NodeOp's preflight accepts both forms
  (`kairos-gitops` ADR 0019).

In NodeOps only (`kairos-gitops`): OIDC, pod security, hardening, the
secrets-encryption `/oem` marker write, and the persistent upgrade rounds.

The ISO's image follows the current `kairos-gitops` upgrade round, so a fresh
node is already on the target version and the persistent upgrade round skips
it.

## Consequences

- A freshly installed server can join the running cluster.
- Building a new cluster (the first server, `10-server-init.yaml`) is not
  supported yet: k3s starts without Flannel and kube-proxy, and Cilium only
  arrives through Argo CD, whose pods need a CNI. A one-shot Cilium apply before
  Argo CD follows separately.
- A fresh node still gets one NodeOp reboot (OIDC, pod security, hardening,
  the secrets-encryption `/oem` marker write). Accepted, same as before.
- Bumping the image in `scripts/build-iso.sh` is part of every upgrade round.
- The two writers of the drop-in files must stay identical.
- Kairos 4.4 and later bring install-time changes the node now inherits: CIS
  hardening defaults (account lockout including root after 5 failed logins,
  umask 027, auditd) and `/tmp` and `/dev/shm` mounted `noexec`. Checked: the
  dispatcher runs from the ISO and its `mktemp` files are data only; no binary
  runs from `/tmp`.
- Since Kairos 4.7.0, AuroraBoot is released from the Kairos monorepo with the
  same version, so the builder image follows `KAIROS_VERSION`.

## Rationale

The join check is the only hard constraint, and it applies before NodeOps can
run. Limiting the install config to what that check and the first k3s start
need keeps the duplication small and the rest in one place.
