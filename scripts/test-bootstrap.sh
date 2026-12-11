#!/usr/bin/env bash
#
# test-bootstrap.sh — offline tests of iso/bootstrap-lib.sh (ADR 0020).
#
# Usage:
#   scripts/test-bootstrap.sh [path-to-kairos-gitops-checkout]
#
# The skew gate cases are self-contained. With a kairos-gitops checkout the
# extraction is run against its real install-extract.list files too (the
# lib's fetch() is replaced by a local copy).

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gitops_dir="${1:-}"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

command -v yq > /dev/null 2>&1 || { echo "test-bootstrap: yq not found" >&2; exit 1; }

# Used by the sourced lib.
# shellcheck disable=SC2034
yq="$(command -v yq)"
# shellcheck disable=SC2034
BOOTSTRAP_SCHEMA_VERSION=1
failures=0

# The lib calls fail() from the dispatcher, which exits; run each case in a
# subshell and look at its status.
fail() {
    echo "FAIL-MSG: ${1}" >&2
    exit 1
}
fetch() {
    cp "${FETCH_ROOT}/${1#"${FETCH_PREFIX}"/}" "${2}"
}
# shellcheck source=/dev/null
. "${repo_root}/iso/bootstrap-lib.sh"

expect() { # <name> <want: ok|fail> <command...>
    local name="${1}" want="${2}" got=ok
    shift 2
    ("$@") > "${work}/out" 2>&1 || got=fail
    if [[ "${got}" == "${want}" ]]; then
        echo "ok   ${name}$([[ "${want}" == fail ]] && printf ' (%s)' "$(grep -m1 FAIL-MSG "${work}/out" | cut -c1-90)")"
    else
        echo "FAIL ${name} (wanted ${want})"
        sed 's/^/     /' "${work}/out"
        failures=$((failures + 1))
    fi
}

node() { # <version> <ready> <heartbeat-iso>
    printf '{"status":{"nodeInfo":{"kubeletVersion":"%s"},"conditions":[{"type":"Ready","status":"%s","lastHeartbeatTime":"%s"}]}}' "${1}" "${2}" "${3}"
}
nodes() { # node-json...
    local IFS=,
    printf '{"items":[%s]}' "$*" > "${work}/nodes.json"
}

now="$(date -u +%s)"
fresh="$(date -u -r "$((now - 60))" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -d "@$((now - 60))" +%Y-%m-%dT%H:%M:%SZ)"
stale="$(date -u -r "$((now - 7200))" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -d "@$((now - 7200))" +%Y-%m-%dT%H:%M:%SZ)"
gate() { skew_gate "${work}/nodes.json" "${1}" "${now}" 900; }

nodes "$(node v1.36.6+k3s1 True "${fresh}")" "$(node v1.36.6+k3s1 True "${fresh}")"
expect "skew: same minor" ok gate v1.36.6-k3s1
expect "skew: one newer" ok gate v1.37.2-k3s1
expect "skew: one older" ok gate v1.35.10-k3s1
expect "skew: two older" fail gate v1.34.1-k3s1
expect "skew: two newer" fail gate v1.38.0-k3s1

nodes "$(node v1.35.10+k3s1 True "${fresh}")" "$(node v1.36.6+k3s1 False "${stale}")"
expect "skew: mid-round, iso on the new minor" ok gate v1.36.6-k3s1
expect "skew: mid-round, iso two above the min" fail gate v1.37.2-k3s1

nodes "$(node v1.36.6+k3s1 True "${stale}")"
expect "skew: only stale heartbeats" fail gate v1.36.6-k3s1
nodes "$(node v1.36.6+k3s1 False "${fresh}")"
expect "skew: no Ready node" fail gate v1.36.6-k3s1
nodes
expect "skew: empty node list" fail gate v1.36.6-k3s1

if [[ -n "${gitops_dir}" ]]; then
    FETCH_ROOT="${gitops_dir}"
    FETCH_PREFIX="https://example.invalid/g"
    export FETCH_ROOT FETCH_PREFIX
    for dir in "${gitops_dir}"/clusters/*/node-ops; do
        cluster="$(basename "$(dirname "${dir}")")"
        out="${work}/extract-${cluster}"
        expect "extract: ${cluster}" ok extract_nodeops "${FETCH_PREFIX}" "${cluster}" "${out}"
        for file in "${out}"/*.yaml; do
            [[ -f "${file}" ]] || continue
            [[ "$(head -n 1 "${file}")" == "#cloud-config" ]] || { echo "FAIL ${file} not cloud-config"; failures=$((failures + 1)); }
        done
    done

    # Broken copies of a real tree must abort.
    mkdir -p "${work}/bad"
    cp -R "${gitops_dir}/clusters" "${work}/bad/clusters"
    FETCH_ROOT="${work}/bad"
    cluster_dir="${work}/bad/clusters/k8s-prod/node-ops"

    sed -i.bak 's/BOOTSTRAP_SCHEMA_VERSION=1/BOOTSTRAP_SCHEMA_VERSION=2/' "${cluster_dir}/install-extract.list"
    expect "extract: schema mismatch aborts" fail extract_nodeops "${FETCH_PREFIX}" k8s-prod "${work}/o1"
    mv "${cluster_dir}/install-extract.list.bak" "${cluster_dir}/install-extract.list"

    echo "not-in-kustomization.yaml" >> "${cluster_dir}/install-extract.list"
    cp "${cluster_dir}/k3s-cilium.yaml" "${cluster_dir}/not-in-kustomization.yaml"
    expect "extract: entry outside resources aborts" fail extract_nodeops "${FETCH_PREFIX}" k8s-prod "${work}/o2"
    cp "${gitops_dir}/clusters/k8s-prod/node-ops/install-extract.list" "${cluster_dir}/install-extract.list"

    sed -i.bak "s/<< 'EOF'/<< EOF/" "${cluster_dir}/k3s-cilium.yaml"
    expect "extract: unquoted heredoc aborts" fail extract_nodeops "${FETCH_PREFIX}" k8s-prod "${work}/o3"
    mv "${cluster_dir}/k3s-cilium.yaml.bak" "${cluster_dir}/k3s-cilium.yaml"

    sed -i.bak 's/#cloud-config/#not-config/' "${cluster_dir}/k3s-cilium.yaml"
    expect "extract: payload without #cloud-config aborts" fail extract_nodeops "${FETCH_PREFIX}" k8s-prod "${work}/o4"
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "test-bootstrap: ${failures} failure(s)"
    exit 1
fi
echo "test-bootstrap: all passed"
