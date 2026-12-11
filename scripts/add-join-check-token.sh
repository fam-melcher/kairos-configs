#!/usr/bin/env bash
#
# add-join-check-token.sh — create the read-only token of the join skew gate
# (ADR 0020) for a cluster.
#
# Usage:
#   scripts/add-join-check-token.sh <cluster>
#
# Writes clusters/<cluster>/secrets/join-check-token.sops.yaml with key
# `token` in the bootstrap token format <6 hex>.<16 hex>. The genesis node
# turns it into a Secret (group system:bootstrappers:join-check, no expiry);
# a joining node decrypts the same file with the ISO's age key. Run by
# add-cluster.sh for new clusters; run it once by hand for existing ones.
# The plaintext is piped straight into sops and never written to disk.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
    echo "add-join-check-token: FATAL: ${1}" >&2
    exit 1
}

for tool in sops openssl; do
    command -v "${tool}" > /dev/null 2>&1 || fail "${tool} not found"
done

[[ $# -eq 1 ]] || fail "usage: add-join-check-token.sh <cluster>"
cluster="${1}"
target="${repo_root}/clusters/${cluster}/secrets/join-check-token.sops.yaml"

[[ -d "${repo_root}/clusters/${cluster}/secrets" ]] || fail "unknown cluster '${cluster}'"
[[ ! -e "${target}" ]] || fail "${target} already exists"

printf 'token: %s.%s\n' "$(openssl rand -hex 3)" "$(openssl rand -hex 8)" \
    | sops encrypt --input-type yaml --output-type yaml \
        --filename-override "clusters/${cluster}/secrets/join-check-token.sops.yaml" \
        /dev/stdin > "${target}"

echo "add-join-check-token: wrote clusters/${cluster}/secrets/join-check-token.sops.yaml"
