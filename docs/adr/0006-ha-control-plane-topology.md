# 0006 — HA control plane topology with kube-vip

- Status: Accepted
- Date: 2026-07-19

## Context

The cluster shall consist of control plane nodes only (currently planned:
four). K3s servers are schedulable by default, so every node carries both
the control plane and workloads. The Kubernetes API must stay reachable
under one stable address when individual nodes fail.

## Problem

How are the all-server topology and a highly available API endpoint
implemented?

## Considered Alternatives

1. **Dedicated workers + separate control plane** — classic split; rejected
   by requirement (all nodes shall be control planes).
2. **DNS round-robin / client-side failover** — no health awareness, stale
   entries during outages, kubeconfig juggling.
3. **External load balancer (haproxy/keepalived on separate hardware)** —
   another machine to operate; single point of failure unless doubled.
4. **kube-vip in ARP mode on the control planes themselves** — floating VIP
   via leader election (Kubernetes lease), gratuitous ARP on failover, no
   extra hardware.
5. **Kairos p2p mode with native `kubevip:` block** — provider-kairos
   deploys kube-vip automatically, but only in the p2p coordination path
   (`internal/role/p2p/master.go`; verified in source — the non-p2p
   `oneTimeBootstrap` path never deploys kube-vip). Requires EdgeVPN
   coordination, a `network_token` secret, and dynamic role assignment —
   conflicting with the explicit per-node role assignment of ADR 0004.

## Decision

- All nodes are K3s servers with embedded etcd. Exactly one node per
  cluster runs `--cluster-init` (`configs/roles/10-server-init.yaml`); all
  others join through the VIP (`10-server-join.yaml`). Which fragment a
  node gets is decided by the installer at install time — see
  [ADR 0011](0011-zero-init-bootstrap.md); it is not encoded in node
  state. (Amended 2026-07-22; originally one node's `fragments.list`
  referenced the init role permanently.)
- kube-vip (option 4) runs in ARP mode as a DaemonSet on all control plane
  nodes, deployed through the K3s auto-deploy manifest directory
  (`configs/roles/15-kube-vip.yaml`).
- VIP: `192.168.1.11`, outside the DHCP pool. Set as `--tls-san` on every
  server so the API certificate covers it.
- kube-vip handles the control plane VIP only (`svc_enable: false`);
  LoadBalancer services are a separate, later decision.

## Consequences

- Losing the VIP-holding node moves the VIP to another server within
  seconds; joins and kubeconfigs never reference a node IP.
- ARP mode requires all nodes in the same L2 segment.
- **Even node count caveat**: four etcd members tolerate exactly one
  failure — the same as three. A fifth node (or accepting the limit) is a
  conscious follow-up decision.
- kube-vip version is pinned in the manifest and must be bumped
  deliberately.

## Rationale

kube-vip is the standard answer for a self-contained HA control plane
without extra hardware. The manifest-based deployment matches kube-vip's
official K3s documentation, keeps role assignment explicit, and avoids
adopting the p2p stack solely for its side effect of installing kube-vip.

## Amendment 2026-12-09

kube-vip reaches the API server through the in-cluster Service address by
default. With kube-proxy disabled, only Cilium translates that address. If
Cilium fails, kube-vip loses its lease and the VIP drops, just when it is
needed for repair. The Service also balances across all servers, so the VIP
can stay on a node whose own API server is down.

kube-vip now gets `KUBERNETES_SERVICE_HOST=127.0.0.1` and
`KUBERNETES_SERVICE_PORT=6443`, so it checks only its own node's API server.
This works because the pod runs with `hostNetwork: true` and the k3s serving
certificate includes 127.0.0.1.

## Amendment 2026-12-11

The manifest is no longer rendered here. The `kube-vip-boot-render` NodeOp in
`kairos-gitops` (its ADR 0030) writes the cloud-config that renders it at
every boot, and the installer stages that NodeOp's payload
([ADR 0020](0020-install-extract-schema-and-skew-gate.md)).
`configs/cluster/15-kube-vip.yaml` is removed; the earlier references to
`15-kube-vip.yaml` above describe the state before this change.
