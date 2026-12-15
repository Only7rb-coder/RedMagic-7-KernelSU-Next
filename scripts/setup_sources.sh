#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORKSPACE="${GITHUB_WORKSPACE:-${REPO_ROOT}/work}"

# shellcheck source=../config.env
source "${REPO_ROOT}/config.env"

# Allow workflow_dispatch overrides
OS_PATCH_LEVEL="${INPUT_OS_PATCH_LEVEL:-${OS_PATCH_LEVEL}}"
LOCALVERSION_BRAND="${INPUT_LOCALVERSION_BRAND-${LOCALVERSION_BRAND}}"

retry() {
  local n=0
  until [ "$n" -ge 5 ]; do
    "$@" && return 0
    n=$((n + 1))
    echo "[!] Retry ${n}/5 failed for: $*" >&2
    sleep 5
  done
  return 1
}

export_meta() {
  local key="$1" val="$2"
  printf '%s=%q\n' "$key" "$val" >> "${WORKSPACE}/build-meta.env"
  if [ -n "${GITHUB_ENV:-}" ]; then
    echo "${key}=${val}" >> "${GITHUB_ENV}"
  fi
}

mkdir -p "${WORKSPACE}/kernel" "${WORKSPACE}/git-repo" "${WORKSPACE}/build-reports"
: > "${WORKSPACE}/build-meta.env"

git config --global user.name "github-actions[bot]"
git config --global user.email "github-actions[bot]@users.noreply.github.com"

echo "[*] Installing Google repo tool..."
retry curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "${WORKSPACE}/git-repo/repo"
chmod +x "${WORKSPACE}/git-repo/repo"
export PATH="${WORKSPACE}/git-repo:${PATH}"
if [ -n "${GITHUB_PATH:-}" ]; then
  echo "${WORKSPACE}/git-repo" >> "${GITHUB_PATH}"
fi

echo "[*] Cloning WildKernels/kernel_patches (${KERNEL_PATCHES_REF})..."
rm -rf "${WORKSPACE}/kernel_patches"
retry git clone --depth=1 -b "${KERNEL_PATCHES_REF}" "${KERNEL_PATCHES_REPO}" "${WORKSPACE}/kernel_patches"
export_meta KERNEL_PATCHES_COMMIT "$(git -C "${WORKSPACE}/kernel_patches" rev-parse HEAD)"

echo "[*] Cloning AnyKernel3 (${ANYKERNEL3_BRANCH})..."
rm -rf "${WORKSPACE}/AnyKernel3"
retry git clone --depth=1 -b "${ANYKERNEL3_BRANCH}" "${ANYKERNEL3_REPO}" "${WORKSPACE}/AnyKernel3"
export_meta ANYKERNEL3_COMMIT "$(git -C "${WORKSPACE}/AnyKernel3" rev-parse HEAD)"

FORMATTED_BRANCH="${KERNEL_FAMILY}-${OS_PATCH_LEVEL}"
echo "[*] Syncing AOSP GKI manifest: common-${FORMATTED_BRANCH}"

cd "${WORKSPACE}/kernel"

init_repo() {
  repo init -u "${KERNEL_MANIFEST_URL}" -b "common-${FORMATTED_BRANCH}" --depth=1 || return 1
  local remote_branch manifest_path deprecated tag_fallback latest_tag
  remote_branch="$(git ls-remote "${KERNEL_COMMON_URL}" "${FORMATTED_BRANCH}" || true)"
  manifest_path=".repo/manifests/default.xml"
  deprecated=false
  tag_fallback=""

  if grep -q "deprecated" <<< "${remote_branch}"; then
    sed -i "s|\"${FORMATTED_BRANCH}\"|\"deprecated/${FORMATTED_BRANCH}\"|g" "${manifest_path}"
    echo "[!] Branch ${FORMATTED_BRANCH} is under deprecated/; manifest updated."
    deprecated=true
  fi

  if [ "${deprecated}" = "false" ] && [ -z "${remote_branch}" ]; then
    latest_tag="$(git ls-remote "${KERNEL_COMMON_URL}" "refs/tags/${FORMATTED_BRANCH}_r*" 2>/dev/null \
      | awk '{print $2}' | grep -v '\^{}$' | sed 's|refs/tags/||' \
      | awk -F'_r' '{print $NF+0, $0}' | sort -n | tail -n 1 | cut -d' ' -f2- || true)"
    if [ -n "${latest_tag}" ]; then
      echo "[!] Branch head retired upstream; falling back to immutable tag ${latest_tag}."
      sed -i "/path=\"common\"/ s|revision=\"${FORMATTED_BRANCH}\"|revision=\"refs/tags/${latest_tag}\"|" "${manifest_path}"
      tag_fallback="${latest_tag}"
    else
      echo "[!] WARNING: neither head nor tag found for ${FORMATTED_BRANCH}" >&2
    fi
  fi
  SYNC_TAG_FLAGS="--no-tags"
  if [ -n "${tag_fallback}" ]; then
    SYNC_TAG_FLAGS=""
  fi
  return 0
}

export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=http.lowSpeedLimit
export GIT_CONFIG_VALUE_0=1024
export GIT_CONFIG_KEY_1=http.lowSpeedTime
export GIT_CONFIG_VALUE_1=60

MAX_RETRIES=5
RETRY_DELAYS=(15 30 60 120 240)
attempt=1

while [ "${attempt}" -le "${MAX_RETRIES}" ]; do
  echo "[*] repo sync attempt ${attempt}/${MAX_RETRIES}..."
  if init_repo; then
    if timeout 20m repo sync -c --current-branch --no-clone-bundle ${SYNC_TAG_FLAGS} \
        --jobs-checkout="$(nproc)" -j16; then
      echo "[+] Kernel manifest sync succeeded on attempt ${attempt}."
      break
    fi
  fi
  if [ "${attempt}" -eq "${MAX_RETRIES}" ]; then
    echo "ERROR: repo sync failed after ${MAX_RETRIES} attempts." >&2
    exit 1
  fi
  delay="${RETRY_DELAYS[$((attempt - 1))]}"
  echo "[!] Cleaning partial workspace and retrying in ${delay}s..."
  find "${WORKSPACE}/kernel" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  sleep "${delay}"
  attempt=$((attempt + 1))
done

COMMON_DIR="${WORKSPACE}/kernel/common"
[ -f "${COMMON_DIR}/Makefile" ] || { echo "ERROR: ${COMMON_DIR}/Makefile missing" >&2; exit 1; }

SUBLEVEL="$(awk -F= '/^SUBLEVEL[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "${COMMON_DIR}/Makefile")"
KERNEL_SOURCE_COMMIT="$(git -C "${COMMON_DIR}" rev-parse HEAD)"
COMMIT_EPOCH="$(git -C "${COMMON_DIR}" log -1 --format=%ct)"
COMMIT_TS="$(LC_ALL=C date -u -d "@${COMMIT_EPOCH}" '+%a %b %d %H:%M:%S UTC %Y')"
KMI_GEN="$(awk -F= '/^KMI_GENERATION=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "${COMMON_DIR}/build.config.common" "${COMMON_DIR}/build.config.constants" 2>/dev/null || true)"
KMI_GEN="${KMI_GEN:-9}"

echo "[+] Synced Linux ${KERNEL_VERSION}.${SUBLEVEL} (${KERNEL_FAMILY}-${KMI_GEN}, commit ${KERNEL_SOURCE_COMMIT:0:12})"
export_meta KERNEL_SUBLEVEL "${SUBLEVEL}"
export_meta KERNEL_FULL_VERSION "${KERNEL_VERSION}.${SUBLEVEL}"
export_meta KERNEL_KMI_GEN "${KMI_GEN}"
export_meta KERNEL_SOURCE_COMMIT "${KERNEL_SOURCE_COMMIT}"
export_meta OS_PATCH_LEVEL_RESOLVED "${OS_PATCH_LEVEL}"
export_meta SOURCE_DATE_EPOCH "${COMMIT_EPOCH}"
export_meta KBUILD_BUILD_TIMESTAMP "${COMMIT_TS}"
export_meta KBUILD_BUILD_USER "${KBUILD_BUILD_USER}"
export_meta KBUILD_BUILD_HOST "${KBUILD_BUILD_HOST}"

# == Host GLIBC >= 2.38 build fix for android12-5.10 resolve_btfids ==
GLIBC_VER="$(ldd --version 2>/dev/null | head -n1 | awk '{print $NF}')"
echo "[*] Host GLIBC version: ${GLIBC_VER}"
if [ "$(printf '%s\n' "2.38" "${GLIBC_VER}" | sort -V | head -n1)" = "2.38" ]; then
  BTF_MK="${COMMON_DIR}/tools/bpf/resolve_btfids/Makefile"
  if [ -f "${BTF_MK}" ] && grep -q '\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)' "${BTF_MK}"; then
    sed -i '/\$(Q)\$(MAKE) -C \$(SUBCMD_SRC) OUTPUT=\$(abspath \$(dir \$@))\/ \$(abspath \$@)/s//$(Q)$(MAKE) -C $(SUBCMD_SRC) EXTRA_CFLAGS="$(CFLAGS)" OUTPUT=$(abspath $(dir $@))\/ $(abspath $@)/' "${BTF_MK}"
    echo "[+] Applied GLIBC >= 2.38 EXTRA_CFLAGS fix to tools/bpf/resolve_btfids/Makefile"
  fi
fi

# == Sublevel-specific upstream compile fix (5.10.226 mmap.c) ==
if [ "${SUBLEVEL}" = "226" ] && [ -f "${COMMON_DIR}/mm/mmap.c" ]; then
  if grep -q 'vm_flags_clear(new_vma, VM_PAD_MASK);' "${COMMON_DIR}/mm/mmap.c"; then
    sed -i 's/\s*vm_flags_clear(new_vma, VM_PAD_MASK);/                new_vma->vm_flags \&= ~VM_PAD_MASK;/' "${COMMON_DIR}/mm/mmap.c"
    echo "[+] Applied 5.10.226 mm/mmap.c VM_PAD_MASK fix"
  fi
fi

echo "[+] Source setup complete."
