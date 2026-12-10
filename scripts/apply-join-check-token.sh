#!/usr/bin/env bash
#
# apply-join-check-token.sh — create the join skew gate's Secret and RBAC in a
# running cluster (ADR 0020).
#
# Usage:
#   scripts/apply-join-check-token.sh <cluster> <kube-context>
#
# Only genesis creates these objects. A cluster that was initialised before
# the gate existed needs this once. The token is decrypted into a variable,
# never written to disk and never printed. The objects match the ones in
# configs/roles/16-argocd.yaml.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
    echo "apply-join-check-token: FATAL: ${1}" >&2
    exit 1
}

for tool in sops kubectl; do
    command -v "${tool}" > /dev/null 2>&1 || fail "${tool} not found"
done

[[ $# -eq 2 ]] || fail "usage: apply-join-check-token.sh <cluster> <kube-context>"
cluster="${1}"
context="${2}"
secret_file="${repo_root}/clusters/${cluster}/secrets/join-check-token.sops.yaml"

[[ -r "${secret_file}" ]] || fail "${secret_file} not readable (run scripts/add-join-check-token.sh ${cluster} first)"
if [[ -z "${SOPS_AGE_KEY_FILE:-}" && -r "${repo_root}/.keys/${cluster}.agekey" ]]; then
    export SOPS_AGE_KEY_FILE="${repo_root}/.keys/${cluster}.agekey"
fi

token="$(sops decrypt --input-type yaml --output-type yaml --extract '["token"]' "${secret_file}")" \
    || fail "cannot decrypt ${secret_file}"
[[ "${token}" =~ ^[0-9a-f]{6}\.[0-9a-f]{16}$ ]] || fail "the token is not <6 hex>.<16 hex>"

kubectl --context "${context}" apply --server-side -f - << EOF
apiVersion: v1
kind: Secret
metadata:
  name: bootstrap-token-${token%%.*}
  namespace: kube-system
type: bootstrap.kubernetes.io/token
stringData:
  token-id: "${token%%.*}"
  token-secret: "${token#*.}"
  usage-bootstrap-authentication: "true"
  auth-extra-groups: system:bootstrappers:join-check
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: join-check
rules:
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: join-check
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: join-check
subjects:
  - apiGroup: rbac.authorization.k8s.io
    kind: Group
    name: system:bootstrappers:join-check
EOF
