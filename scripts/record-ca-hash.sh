#!/usr/bin/env bash
#
# record-ca-hash.sh — pin the cluster CA for the join skew gate (ADR 0020).
#
# Usage:
#   scripts/record-ca-hash.sh <cluster>
#
# Run once after genesis. Fetches the CA from the running cluster's VIP and
# writes its sha256 to clusters/<cluster>/config/ca-hash; commit the file.
# Without it a joining node accepts the API certificate unverified (the token
# can only get and list nodes) and logs that.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
    echo "record-ca-hash: FATAL: ${1}" >&2
    exit 1
}

for tool in curl yq shasum; do
    command -v "${tool}" > /dev/null 2>&1 || fail "${tool} not found"
done

[[ $# -eq 1 ]] || fail "usage: record-ca-hash.sh <cluster>"
cluster="${1}"
values="${repo_root}/clusters/${cluster}/config/11-cluster.yaml"
[[ -f "${values}" ]] || fail "unknown cluster '${cluster}'"

vip="$(yq eval '.values.vip' "${values}")"
[[ -n "${vip}" && "${vip}" != "null" ]] || fail "no vip in ${values}"

ca_file="$(mktemp)"
trap 'rm -f "${ca_file}"' EXIT
curl -ksS --connect-timeout 4 --max-time 8 "https://${vip}:6443/cacerts" -o "${ca_file}" \
    || fail "cannot fetch the CA from the cluster VIP"
grep -q 'BEGIN CERTIFICATE' "${ca_file}" || fail "the endpoint did not return a CA certificate"

shasum -a 256 "${ca_file}" | awk '{print $1}' > "${repo_root}/clusters/${cluster}/config/ca-hash"
echo "record-ca-hash: wrote clusters/${cluster}/config/ca-hash"
