#!/usr/bin/env bash
#
# build-iso.sh — build the generic installer ISO for one cluster.
#
# Branches are stages, directories are environments (ADR 0012):
#   main  -> live configuration; the target cluster must be given explicitly
#   dev   -> staging; defaults to the k8s-dev cluster, any cluster overridable
#            (e.g. `build-iso.sh dev k8s-prod` tests prod config before merge)
# Builds from any other branch are refused: an ISO must never point at a
# branch that disappears after a merge.
#
# Produces build/iso/kairos-<version>-<arch>-<distro>-<branch>-<cluster>.iso:
#   - iso/bootstrap.yaml as the baked cloud-config
#   - a rootfs overlay with the dispatch trigger (/system/oem)
#   - an ISO overlay with dispatch.sh, dispatch.env, a static sops binary
#     and the cluster's age key
#
# Versions come from kairos-gitops (ADR 0020): its main branch is resolved to
# one commit; the image (and from it Kairos, Hadron and k3s) is the target of
# the cluster's single upgrade round at that commit, Cilium is rendered from
# the cluster's app, and the Argo CD pin is read from its version patch. A
# missing piece fails the build.
#
# Only tools missing from the hadron image are bundled: curl ships with
# hadron, sops and yq do not. yq (mikefarah/yq) does the dispatcher's YAML
# reading — 11-cluster.yaml is data, not something to parse with sed.
#
# WARNING: the resulting ISO embeds the private cluster age key. Treat the
# image as secret material (ADR 0008).
#
# Usage:
#   scripts/build-iso.sh <branch> [cluster]
#
#   branch   main or dev
#   cluster  name of a clusters/<name>/ directory; required for main,
#            defaults to k8s-dev for dev
#
# Environment overrides:
#   ARCH              target architecture: amd64 or arm64 (default: the
#                     upgrade round's architecture)
#   AURORABOOT_IMAGE  AuroraBoot builder image (default: pinned in this script)
#   AGE_KEY_FILE      cluster age key (default: .keys/<cluster>.agekey)
#   SOPS_VERSION      sops release to bundle (default: latest — resolved at
#                     build time so fixes arrive automatically; pin for
#                     reproducible builds)
#   YQ_VERSION        yq release to bundle (default: latest, same tradeoff)
#
# Build machine needs git, kustomize, helm, yq and curl.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
    echo "build-iso: FATAL: ${1}" >&2
    exit 1
}

# --- Branch (stage) and cluster (environment), ADR 0012 -----------------------

[[ $# -ge 1 ]] || fail "usage: build-iso.sh <branch> [cluster]"

branch="${1}"
cluster="${2:-}"

case "${branch}" in
    main)
        [[ -n "${cluster}" ]] \
            || fail "main builds require an explicit cluster (usage: build-iso.sh main <cluster>)"
        ;;
    dev)
        cluster="${cluster:-k8s-dev}"
        ;;
    *) fail "ISO builds are only supported from main or dev (got '${branch}')" ;;
esac

available_clusters() {
    local dir
    for dir in "${repo_root}/clusters"/*/; do
        [[ -d "${dir}" ]] && printf '%s ' "$(basename "${dir}")"
    done
}

[[ -d "${repo_root}/clusters/${cluster}" ]] \
    || fail "unknown cluster '${cluster}' — available: $(available_clusters)"

# --- Preconditions (tools) ----------------------------------------------------

for tool in git kustomize helm yq curl; do
    command -v "${tool}" > /dev/null 2>&1 || fail "${tool} not found"
done

# --- kairos-gitops at one commit (ADR 0020) -----------------------------------

gitops_repo="$(yq eval '.values.gitops-repo' "${repo_root}/clusters/${cluster}/config/11-cluster.yaml")"
[[ -n "${gitops_repo}" && "${gitops_repo}" != "null" ]] \
    || fail "gitops-repo missing in clusters/${cluster}/config/11-cluster.yaml"
gitops_slug="${gitops_repo#https://github.com/}"
gitops_slug="${gitops_slug%.git}"
[[ "${gitops_slug}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
    || fail "gitops-repo '${gitops_repo}' is not a github.com repository URL"

gitops_sha="$(git ls-remote "${gitops_repo}" refs/heads/main | cut -f1)"
[[ "${gitops_sha}" =~ ^[0-9a-f]{40}$ ]] || fail "cannot resolve ${gitops_repo} main"

build_dir="${repo_root}/build"
gitops_dir="${build_dir}/gitops-src"
rm -rf "${gitops_dir}"
mkdir -p "${gitops_dir}"
git -C "${gitops_dir}" init --quiet
git -C "${gitops_dir}" fetch --quiet --depth 1 "${gitops_repo}" "${gitops_sha}" \
    || fail "cannot fetch ${gitops_repo}@${gitops_sha}"
git -C "${gitops_dir}" checkout --quiet FETCH_HEAD
echo "build-iso: kairos-gitops@${gitops_sha}"

# Contract version: dispatch.sh and the cluster's install-extract.list must agree.
iso_schema="$(sed -n 's/^BOOTSTRAP_SCHEMA_VERSION=\([0-9][0-9]*\)$/\1/p' "${repo_root}/iso/dispatch.sh")"
list_file="${gitops_dir}/clusters/${cluster}/node-ops/install-extract.list"
[[ -f "${list_file}" ]] || fail "clusters/${cluster}/node-ops/install-extract.list missing in ${gitops_repo}@${gitops_sha}"
list_schema="$(sed -n 's/^#[[:space:]]*BOOTSTRAP_SCHEMA_VERSION=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "${list_file}")"
[[ -n "${iso_schema}" && "${iso_schema}" == "${list_schema}" ]] \
    || fail "BOOTSTRAP_SCHEMA_VERSION mismatch (dispatch.sh: ${iso_schema:-none}, install-extract.list: ${list_schema:-none})"

# Exactly one upgrade round per cluster (kairos-gitops ADR 0018); its image
# carries the Kairos, Hadron and k3s versions.
round_files=()
for file in "${gitops_dir}/clusters/${cluster}/upgrades/"*.yaml; do
    [[ -f "${file}" ]] || continue
    [[ "$(yq eval '.kind' "${file}")" == "NodeOpUpgrade" ]] && round_files+=("${file}")
done
[[ ${#round_files[@]} -eq 1 ]] \
    || fail "expected exactly one NodeOpUpgrade in clusters/${cluster}/upgrades/, found ${#round_files[@]}"
round_image="$(yq eval '.spec.image' "${round_files[0]}")"

image_re='^([^:]+)/hadron:(v[0-9.]+)-standard-([a-z0-9]+)-generic-v([0-9.]+)-k3s-(v[0-9.]+-k3s[0-9]+)$'
[[ "${round_image}" =~ ${image_re} ]] || fail "cannot read versions from the round image '${round_image}'"
image_registry="${BASH_REMATCH[1]}"
HADRON_VERSION="${BASH_REMATCH[2]}"
ARCH="${ARCH:-${BASH_REMATCH[3]}}"
KAIROS_VERSION="${BASH_REMATCH[4]}"
K8S_VERSION="${BASH_REMATCH[5]}"
K8S_DISTRO="k3s"
case "${ARCH}" in
    amd64 | arm64) ;;
    *) fail "unsupported ARCH '${ARCH}' (amd64 or arm64)" ;;
esac

KAIROS_IMAGE="${image_registry}/hadron:${HADRON_VERSION}-standard-${ARCH}-generic-v${KAIROS_VERSION}-${K8S_DISTRO}-${K8S_VERSION}"
AURORABOOT_IMAGE="${AURORABOOT_IMAGE:-quay.io/kairos/auroraboot:v4.8.0}"
AGE_KEY_FILE="${AGE_KEY_FILE:-${repo_root}/.keys/${cluster}.agekey}"
SOPS_VERSION="${SOPS_VERSION:-latest}"
YQ_VERSION="${YQ_VERSION:-latest}"

iso_name="kairos-${KAIROS_VERSION}-${ARCH}-${K8S_DISTRO}-${branch}-${cluster}.iso"
config_repo_slug="fam-melcher/kairos-configs"
config_repo_url="https://raw.githubusercontent.com/${config_repo_slug}"

# --- Preconditions ------------------------------------------------------------

# Pick the first container engine whose daemon actually responds; a CLI on
# PATH without a running backend is useless for the build.
detect_engine() {
    local candidate

    for candidate in docker podman nerdctl; do
        command -v "${candidate}" > /dev/null || continue
        "${candidate}" info > /dev/null 2>&1 || continue
        echo "${candidate}"
        return 0
    done

    return 1
}

[[ -r "${AGE_KEY_FILE}" ]] || fail "age key not readable: ${AGE_KEY_FILE}"

engine="$(detect_engine)" \
    || fail "no running container engine found (tried: docker, podman, nerdctl)"
echo "build-iso: container engine: ${engine}"

overlay_dir="${build_dir}/overlay/dispatch"

# The overlay is fully generated — rebuild it from scratch on every run.
rm -rf "${build_dir}/overlay"
mkdir -p "${overlay_dir}"

# --- Cilium bootstrap manifest (ADR 0019) -------------------------------------

[[ -d "${gitops_dir}/clusters/${cluster}/apps/cilium" ]] \
    || fail "no Cilium app for ${cluster} in ${gitops_repo}@${gitops_sha}"
[[ -x "${gitops_dir}/scripts/render-cilium.sh" ]] \
    || fail "scripts/render-cilium.sh missing in ${gitops_repo}@${gitops_sha}"
"${gitops_dir}/scripts/render-cilium.sh" "${cluster}" > "${overlay_dir}/cilium.yaml" \
    || fail "Cilium render failed"
[[ -s "${overlay_dir}/cilium.yaml" ]] || fail "Cilium render is empty"
chmod 0644 "${overlay_dir}/cilium.yaml"
echo "${gitops_sha}" > "${overlay_dir}/cilium.sha"
echo "build-iso: Cilium manifest rendered from ${gitops_repo}@${gitops_sha}"

# --- Argo CD bootstrap pin (ADR 0020) ----------------------------------------

argocd_version="$(yq eval '.spec.source.targetRevision' "${gitops_dir}/clusters/${cluster}/apps/argocd/version-patch.yaml")"
[[ "${argocd_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || fail "no Argo CD version in clusters/${cluster}/apps/argocd/version-patch.yaml (got '${argocd_version}')"
argocd_manifest="${build_dir}/argocd-install-${argocd_version}.yaml"
curl -fsSL "https://raw.githubusercontent.com/argoproj/argo-cd/${argocd_version}/manifests/install.yaml" \
    -o "${argocd_manifest}" || fail "cannot download the Argo CD ${argocd_version} install manifest"
{
    echo "ARGOCD_VERSION=${argocd_version}"
    echo "ARGOCD_INSTALL_SHA256=$(shasum -a 256 "${argocd_manifest}" | awk '{print $1}')"
} > "${overlay_dir}/argocd.env"
echo "build-iso: Argo CD bootstrap pinned to ${argocd_version}"

# --- Static sops binary (cached in build/, checksum-verified) -----------------

if [[ "${SOPS_VERSION}" == "latest" ]]; then
    SOPS_VERSION="$(curl -fsSL https://api.github.com/repos/getsops/sops/releases/latest \
        | yq eval '.tag_name' -)"
    [[ -n "${SOPS_VERSION}" && "${SOPS_VERSION}" != "null" ]] || fail "could not resolve latest sops release"
fi
echo "build-iso: bundling sops ${SOPS_VERSION}"

# The dispatcher and its binaries run inside the target's live system, not
# on the build host — the bundled binaries must match ARCH, not the host.
sops_asset="sops-${SOPS_VERSION}.linux.${ARCH}"
sops_url="https://github.com/getsops/sops/releases/download/${SOPS_VERSION}"

if [[ ! -f "${build_dir}/${sops_asset}" ]]; then
    echo "build-iso: downloading ${sops_asset}"
    curl -fsSL "${sops_url}/${sops_asset}" -o "${build_dir}/${sops_asset}"
fi

checksums="$(curl -fsSL "${sops_url}/sops-${SOPS_VERSION}.checksums.txt")"
expected="$(echo "${checksums}" | grep " ${sops_asset}\$" | awk '{print $1}')"
[[ -n "${expected}" ]] || fail "no checksum for ${sops_asset} in release manifest"

actual="$(shasum -a 256 "${build_dir}/${sops_asset}" | awk '{print $1}')"
[[ "${actual}" == "${expected}" ]] || fail "checksum mismatch for ${sops_asset}"

# --- Static yq binary (cached in build/, checksum-verified) -------------------

if [[ "${YQ_VERSION}" == "latest" ]]; then
    YQ_VERSION="$(curl -fsSL https://api.github.com/repos/mikefarah/yq/releases/latest \
        | yq eval '.tag_name' -)"
    [[ -n "${YQ_VERSION}" && "${YQ_VERSION}" != "null" ]] || fail "could not resolve latest yq release"
fi
echo "build-iso: bundling yq ${YQ_VERSION}"

yq_asset="yq_linux_${ARCH}"
yq_url="https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}"

if [[ ! -f "${build_dir}/${yq_asset}-${YQ_VERSION}" ]]; then
    echo "build-iso: downloading ${yq_asset}"
    curl -fsSL "${yq_url}/${yq_asset}" -o "${build_dir}/${yq_asset}-${YQ_VERSION}"
fi

# yq's checksums file lists many hash algorithms per asset in a fixed but
# undocumented-inline order; checksums_hashes_order names that order.
# Locate the SHA-256 column the same way yq's own extract-checksum.sh does
# instead of hardcoding a column number that could shift between releases.
#
# Both reference files are downloaded straight to disk and grepped as
# files, never piped through a shell variable: the checksums file is
# ~100KB, and `printf "$var" | grep -m1 ...` lets grep close the pipe
# after its first match while printf is still writing — SIGPIPE, which
# aborted the build under `set -o pipefail` (seen in practice, exit 141).
yq_hash_order_file="${build_dir}/yq-checksums_hashes_order-${YQ_VERSION}"
yq_checksums_file="${build_dir}/yq-checksums-${YQ_VERSION}"
[[ -f "${yq_hash_order_file}" ]] || curl -fsSL "${yq_url}/checksums_hashes_order" -o "${yq_hash_order_file}"
[[ -f "${yq_checksums_file}" ]] || curl -fsSL "${yq_url}/checksums" -o "${yq_checksums_file}"

sha256_line="$(grep -n -m1 '^SHA-256$' "${yq_hash_order_file}" | cut -d: -f1)"
[[ -n "${sha256_line}" ]] || fail "SHA-256 not found in yq checksums_hashes_order"
yq_checksum_col=$((sha256_line + 1))

expected="$(grep -m1 "^${yq_asset}[[:space:]]" "${yq_checksums_file}" \
    | sed 's/  */\t/g' | cut -f"${yq_checksum_col}")"
[[ -n "${expected}" ]] || fail "no SHA-256 for ${yq_asset} in yq checksums"

actual="$(shasum -a 256 "${build_dir}/${yq_asset}-${YQ_VERSION}" | awk '{print $1}')"
[[ "${actual}" == "${expected}" ]] || fail "checksum mismatch for ${yq_asset}"

# --- Assemble overlays and cloud-config ---------------------------------------

install -m 0755 "${repo_root}/iso/dispatch.sh" "${overlay_dir}/dispatch.sh"
install -m 0644 "${repo_root}/iso/bootstrap-lib.sh" "${overlay_dir}/bootstrap-lib.sh"
install -m 0755 "${build_dir}/${sops_asset}" "${overlay_dir}/sops"
install -m 0755 "${build_dir}/${yq_asset}-${YQ_VERSION}" "${overlay_dir}/yq"
install -m 0600 "${AGE_KEY_FILE}" "${overlay_dir}/cluster.agekey"

cat > "${overlay_dir}/dispatch.env" <<EOF
CONFIG_BASE_URL="${config_repo_url}/${branch}"
CLUSTER="${cluster}"
CONFIG_REPO="${config_repo_slug}"
GITOPS_REPO="${gitops_slug}"
ISO_IMAGE="${KAIROS_IMAGE}"
ISO_K3S_VERSION="${K8S_VERSION}"
GITOPS_BUILD_SHA="${gitops_sha}"
EOF

cp "${repo_root}/iso/bootstrap.yaml" "${build_dir}/bootstrap.yaml"

# The dispatch trigger must be a real file in a yip scan directory; stages
# inside the baked cloud config are not executed in the live system.
rm -rf "${build_dir}/rootfs-overlay"
mkdir -p "${build_dir}/rootfs-overlay/system/oem"
cp "${repo_root}/iso/91-dispatch.yaml" "${build_dir}/rootfs-overlay/system/oem/91-dispatch.yaml"

# --- Build the ISO ------------------------------------------------------------

# The state dir must live in a named volume: AuroraBoot chowns files to
# root while dumping the rootfs, which fails on a macOS bind mount.
state_volume="kairos-iso-state"

echo "build-iso: image=${KAIROS_IMAGE}"
echo "build-iso: cluster=${cluster} (config branch: ${branch})"
echo "build-iso: output=${iso_name}"

"${engine}" volume rm -f "${state_volume}" > /dev/null 2>&1 || true
"${engine}" volume create "${state_volume}" > /dev/null

"${engine}" run --rm --privileged \
    -v "${state_volume}:/state" \
    -v "${build_dir}:/input:ro" \
    "${AURORABOOT_IMAGE}" \
    --set "container_image=${KAIROS_IMAGE}" \
    --set "arch=${ARCH}" \
    --set "disable_http_server=true" \
    --set "disable_netboot=true" \
    --set "state_dir=/state" \
    --set "iso.overlay_iso=/input/overlay" \
    --set "iso.overlay_rootfs=/input/rootfs-overlay" \
    --cloud-config /input/bootstrap.yaml

mkdir -p "${build_dir}/iso"
"${engine}" run --rm \
    -v "${state_volume}:/state:ro" \
    -v "${build_dir}/iso:/out" \
    busybox sh -c "cp /state/*.iso /out/${iso_name}"
"${engine}" volume rm -f "${state_volume}" > /dev/null

(cd "${build_dir}/iso" && shasum -a 256 "${iso_name}" > "${iso_name}.sha256")

echo
echo "build-iso: done — ${build_dir}/iso/${iso_name}"
echo "build-iso: WARNING: the ISO contains the private ${cluster} cluster age key."
