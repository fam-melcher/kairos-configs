#!/bin/sh
#
# bootstrap-lib.sh — install-time bootstrap helpers for dispatch.sh (ADR 0020).
#
# Sourced, never executed. The caller provides fail(), fetch() and ${yq};
# BOOTSTRAP_SCHEMA_VERSION is set by dispatch.sh. Kept apart from dispatch.sh
# so scripts/test-bootstrap.sh can exercise it without a live system.

# shellcheck disable=SC2154  # yq is set by the caller

# resolve_sha <owner/repo> <branch> — one commit lookup, prints the full SHA.
# Everything else is then fetched from raw URLs at that SHA, so one install
# never mixes two states of a repository.
resolve_sha() {
    _attempt=1
    while [ "${_attempt}" -le 3 ]; do
        _sha="$(curl -fsSL -H 'Accept: application/vnd.github.sha' \
            "https://api.github.com/repos/${1}/commits/${2}" 2> /dev/null)" || _sha=""
        if printf '%s' "${_sha}" | grep -Eq '^[0-9a-f]{40}$'; then
            printf '%s\n' "${_sha}"
            return 0
        fi
        _attempt=$((_attempt + 1))
        sleep 5
    done
    return 1
}

# extract_nodeops <gitops-raw-url-at-sha> <cluster> <out-dir>
#
# Stages the cloud-config payload of every NodeOp named in the cluster's
# install-extract.list into <out-dir>/<NN>-<name>.yaml. Any problem is fatal
# and nothing has been copied to /oem yet. upgrades/ is never read.
extract_nodeops() {
    _base="${1}/clusters/${2}/node-ops"
    _out="${3}"
    _work="$(mktemp -d)"
    _heredoc_re="^cat > /host/oem/[0-9][0-9]-[a-z0-9-]+\\.yaml << 'EOF'\$"
    _count=0

    fetch "${_base}/install-extract.list" "${_work}/list" \
        || fail "failed to fetch install-extract.list"
    fetch "${_base}/kustomization.yaml" "${_work}/kustomization.yaml" \
        || fail "failed to fetch the node-ops kustomization"

    _version="$(sed -n 's/^#[[:space:]]*BOOTSTRAP_SCHEMA_VERSION=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "${_work}/list" | head -1)"
    [ -n "${_version}" ] || fail "install-extract.list has no BOOTSTRAP_SCHEMA_VERSION header"
    [ "${_version}" = "${BOOTSTRAP_SCHEMA_VERSION}" ] \
        || fail "schema mismatch: this ISO speaks ${BOOTSTRAP_SCHEMA_VERSION}, kairos-gitops asks for ${_version} — rebuild the ISO"

    _resources="$("${yq}" eval '.resources[]' "${_work}/kustomization.yaml")" \
        || fail "node-ops kustomization is not valid YAML"

    mkdir -p "${_out}"
    while IFS= read -r _entry; do
        case "${_entry}" in '' | '#'*) continue ;; esac
        printf '%s' "${_entry}" | grep -Eq '^[a-z0-9][a-z0-9.-]*\.yaml$' \
            || fail "install-extract.list: bad entry '${_entry}'"
        printf '%s\n' "${_resources}" | grep -Fxq -- "${_entry}" \
            || fail "install-extract.list: ${_entry} is not in the kustomization resources"

        fetch "${_base}/${_entry}" "${_work}/nodeop.yaml" || fail "failed to fetch ${_entry}"
        [ "$("${yq}" eval '.kind' "${_work}/nodeop.yaml")" = "NodeOp" ] \
            || fail "${_entry} is not a NodeOp"
        [ "$("${yq}" eval '.spec.command[0] + " " + .spec.command[1]' "${_work}/nodeop.yaml")" = "sh -c" ] \
            || fail "${_entry}: spec.command must be [sh, -c, <script>]"
        _script="$("${yq}" eval '.spec.command[2]' "${_work}/nodeop.yaml")"

        [ "$(printf '%s\n' "${_script}" | grep -Ec "${_heredoc_re}")" = "1" ] \
            || fail "${_entry}: needs exactly one \"cat > /host/oem/<NN>-<name>.yaml << 'EOF'\" line"
        _target="$(printf '%s\n' "${_script}" \
            | sed -n "s|^cat > /host/oem/\\([0-9][0-9]-[a-z0-9-]*\\.yaml\\) << 'EOF'\$|\\1|p")"
        [ ! -e "${_out}/${_target}" ] || fail "${_entry}: ${_target} is written by two NodeOps"

        printf '%s\n' "${_script}" | awk -v start="cat > /host/oem/${_target} << 'EOF'" '
            state == 0 && $0 == start { state = 1; next }
            state == 1 && $0 == "EOF" { state = 2; exit }
            state == 1 { print }
            END { exit (state == 2 ? 0 : 3) }
        ' > "${_out}/${_target}" || fail "${_entry}: heredoc has no closing EOF line"

        [ "$(head -n 1 "${_out}/${_target}")" = "#cloud-config" ] \
            || fail "${_entry}: payload does not start with #cloud-config"
        [ "$("${yq}" eval '.stages | tag' "${_out}/${_target}")" = "!!map" ] \
            || fail "${_entry}: payload is not valid cloud-config with stages"

        _count=$((_count + 1))
        echo "dispatch: extracted ${_entry} -> /oem/${_target}"
    done < "${_work}/list"

    [ "${_count}" -gt 0 ] || fail "install-extract.list names no NodeOps"
    rm -rf "${_work}"
}

# k3s_minor <version> — v1.36.6+k3s1 or v1.36.6-k3s1 -> 36
k3s_minor() {
    printf '%s' "${1}" | sed -n 's/^v1\.\([0-9][0-9]*\)\..*/\1/p'
}

# skew_gate <nodes-json> <iso-k3s-version> <now-epoch> <max-heartbeat-age-s>
#
# Joining servers only. The nodes JSON lists ALL control-plane nodes (not
# only Ready ones). The ISO's k3s minor must satisfy max-1 <= iso <= min+1,
# and at least one node must be Ready with a recent heartbeat.
skew_gate() {
    _versions="$("${yq}" eval -p json -o yaml '.items[].status.nodeInfo.kubeletVersion' "${1}")" \
        || fail "skew gate: unreadable node list"
    [ -n "${_versions}" ] || fail "skew gate: the API lists no control-plane nodes"

    _iso="$(k3s_minor "${2}")"
    [ -n "${_iso}" ] || fail "skew gate: cannot read the ISO k3s version '${2}'"

    _min=""
    _max=""
    for _v in ${_versions}; do
        _m="$(k3s_minor "${_v}")"
        [ -n "${_m}" ] || fail "skew gate: cannot read node version '${_v}'"
        [ -n "${_min}" ] && [ "${_m}" -ge "${_min}" ] || _min="${_m}"
        [ -n "${_max}" ] && [ "${_m}" -le "${_max}" ] || _max="${_m}"
    done
    if [ "${_iso}" -lt $((_max - 1)) ] || [ "${_iso}" -gt $((_min + 1)) ]; then
        fail "skew gate: ISO k3s minor ${_iso} is outside max-1..min+1 of the cluster (min ${_min}, max ${_max}) — rebuild the ISO"
    fi

    _fresh=0
    for _hb in $("${yq}" eval -p json -o yaml \
        '.items[].status.conditions[] | select(.type == "Ready" and .status == "True") | .lastHeartbeatTime | to_unix' "${1}"); do
        [ $(($3 - _hb)) -le "${4}" ] && _fresh=1
    done
    [ "${_fresh}" = "1" ] \
        || fail "skew gate: no control-plane node is Ready with a heartbeat in the last ${4}s"

    echo "dispatch: skew gate passed (ISO minor ${_iso}, cluster min ${_min} max ${_max})"
}
