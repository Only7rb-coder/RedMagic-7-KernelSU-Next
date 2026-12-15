#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORKSPACE="${GITHUB_WORKSPACE:-${REPO_ROOT}/work}"
KERNEL_ROOT="${WORKSPACE}/kernel"
COMMON_DIR="${KERNEL_ROOT}/common"
FRAG_DEST="${COMMON_DIR}/nx709j_defconfig.fragment"
FEATURES_SRC="${REPO_ROOT}/configs/nx709j_features.fragment"

# shellcheck source=../config.env
source "${REPO_ROOT}/config.env"
# shellcheck source=/dev/null
[ -f "${WORKSPACE}/build-meta.env" ] && source "${WORKSPACE}/build-meta.env"

# Allow workflow_dispatch overrides
ENABLE_SUSFS="${INPUT_ENABLE_SUSFS:-${ENABLE_SUSFS}}"
ENABLE_NOMOUNT="${INPUT_ENABLE_NOMOUNT:-${ENABLE_NOMOUNT}}"
ENABLE_BBG="${INPUT_ENABLE_BBG:-${ENABLE_BBG}}"
ENABLE_SPOOF_CONFIG_GZ="${INPUT_ENABLE_SPOOF_CONFIG_GZ:-${ENABLE_SPOOF_CONFIG_GZ}}"
ENABLE_PTRACE_FIX="${INPUT_ENABLE_PTRACE_FIX:-${ENABLE_PTRACE_FIX}}"
ENABLE_UNICODE_FIX="${INPUT_ENABLE_UNICODE_FIX:-${ENABLE_UNICODE_FIX}}"
ENABLE_NETWORKING="${INPUT_ENABLE_NETWORKING:-${ENABLE_NETWORKING}}"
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

append_section() {
  python3 "${SCRIPT_DIR}/append_fragment.py" "${FEATURES_SRC}" \
    --dest "${FRAG_DEST}" --section "$1" --label "$1"
}

check_no_rejects() {
  local rej
  rej="$(find "${COMMON_DIR}" -name '*.rej' -print -quit)"
  if [ -n "${rej}" ]; then
    echo "ERROR: patch rejects detected under ${COMMON_DIR}:" >&2
    find "${COMMON_DIR}" -name '*.rej' -print >&2
    exit 1
  fi
}

: > "${FRAG_DEST}"

# ==============================================================================
# 1. Spoof /proc/config.gz with official stock GKI 5.10 config (best-effort)
# ==============================================================================
if [ "${ENABLE_SPOOF_CONFIG_GZ}" = "true" ]; then
  echo "[*] Fetching stock GKI 5.10 prebuilt config to spoof /proc/config.gz..."
  TMP_CFG="$(mktemp -d)"
  STOCK_OK=false
  for ref in "refs/heads/main" "refs/heads/android12-release"; do
    url="https://android.googlesource.com/kernel/prebuilts/${KERNEL_VERSION}/arm64/+/${ref}/kernel-${KERNEL_VERSION}-gz?format=TEXT"
    if curl -fsSL --retry 3 --retry-delay 5 --max-time 300 "${url}" | base64 -d > "${TMP_CFG}/kernel.gz" \
        && [ -s "${TMP_CFG}/kernel.gz" ]; then
      if sh "${COMMON_DIR}/scripts/extract-ikconfig" "${TMP_CFG}/kernel.gz" > "${TMP_CFG}/stock_defconfig" \
          && head -n 5 "${TMP_CFG}/stock_defconfig" | grep -q "Kernel Configuration"; then
        cp "${TMP_CFG}/stock_defconfig" "${COMMON_DIR}/arch/arm64/configs/stock_defconfig"
        if grep -qF '$(obj)/config_data: $(KCONFIG_CONFIG) FORCE' "${COMMON_DIR}/kernel/Makefile"; then
          sed -i 's|$(obj)/config_data: $(KCONFIG_CONFIG) FORCE|$(obj)/config_data: arch/arm64/configs/stock_defconfig FORCE|' \
            "${COMMON_DIR}/kernel/Makefile"
          STOCK_OK=true
          echo "[+] /proc/config.gz will report stock GKI 5.10 config ($(wc -l < "${TMP_CFG}/stock_defconfig") lines)"
        fi
        break
      fi
    fi
  done
  rm -rf "${TMP_CFG}"
  if [ "${STOCK_OK}" != "true" ]; then
    echo "::warning title=stock-config::Could not spoof /proc/config.gz; continuing with build config"
  fi
  export_meta SPOOF_CONFIG_GZ_APPLIED "${STOCK_OK}"
fi

# ==============================================================================
# 2. Integrate KernelSU-Next (pershoot/KernelSU-Next dev-susfs, built-in)
# ==============================================================================
echo "[*] Integrating KernelSU-Next (${KSU_REPO} @ ${KSU_COMMIT:-${KSU_BRANCH}})..."
cd "${KERNEL_ROOT}"
rm -rf KernelSU-Next

if [ -n "${KSU_COMMIT}" ]; then
  retry git clone "${KSU_REPO}" KernelSU-Next
  git -C KernelSU-Next checkout --detach "${KSU_COMMIT}"
else
  retry git clone -b "${KSU_BRANCH}" "${KSU_REPO}" KernelSU-Next
fi

# Ensure full history so KSU_VERSION matches KernelSU-Next Manager expectations
if [ -f KernelSU-Next/.git/shallow ]; then
  retry git -C KernelSU-Next fetch --unshallow --tags origin
fi
git -C KernelSU-Next fetch --tags origin dev 2>/dev/null || true

KSU_ACTUAL_COMMIT="$(git -C KernelSU-Next rev-parse HEAD)"
KSU_BASE_COMMIT="$(git -C KernelSU-Next merge-base HEAD refs/remotes/origin/dev 2>/dev/null || echo "${KSU_ACTUAL_COMMIT}")"
KSU_COMMIT_COUNT="$(git -C KernelSU-Next rev-list --count "${KSU_BASE_COMMIT}")"
KSU_VERSION_CODE=$((30000 + KSU_COMMIT_COUNT))
KSU_VERSION_TAG="$(git -C KernelSU-Next describe --tags --abbrev=0 "${KSU_BASE_COMMIT}" 2>/dev/null || git -C KernelSU-Next describe --tags --always)"

echo "[+] KernelSU-Next commit=${KSU_ACTUAL_COMMIT:0:12} base=${KSU_BASE_COMMIT:0:12} version=${KSU_VERSION_CODE} tag=${KSU_VERSION_TAG}"

KSU_KBUILD="${KERNEL_ROOT}/KernelSU-Next/kernel/Kbuild"
if [ -f "${KSU_KBUILD}" ]; then
  if grep -q 'BASE_BRANCH' "${KSU_KBUILD}" && ! grep -q '^# CI: deterministic KSU_VERSION' "${KSU_KBUILD}"; then
    {
      echo ''
      echo '# CI: deterministic KSU_VERSION'
      echo "KSU_VERSION := ${KSU_VERSION_CODE}"
      echo "KSU_VERSION_TAG := \"${KSU_VERSION_TAG}\""
    } >> "${KSU_KBUILD}"
  fi
  # Soften mrproper parse-time guard (no .config exists during build.sh mrproper)
  if grep -q 'KernelSU requires either CONFIG_KPROBES' "${KSU_KBUILD}"; then
    sed -i 's/$(error "KernelSU requires either CONFIG_KPROBES=y or CONFIG_KSU_SUSFS=y")/$(warning "KernelSU requires either CONFIG_KPROBES=y or CONFIG_KSU_SUSFS=y")/' "${KSU_KBUILD}"
    echo "[+] Softened Kbuild mrproper guard"
  fi
fi

ln -sfn "$(realpath --relative-to="${COMMON_DIR}/drivers" "${KERNEL_ROOT}/KernelSU-Next/kernel")" \
  "${COMMON_DIR}/drivers/kernelsu"
grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "${COMMON_DIR}/drivers/Makefile" \
  || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "${COMMON_DIR}/drivers/Makefile"
grep -q 'source "drivers/kernelsu/Kconfig"' "${COMMON_DIR}/drivers/Kconfig" \
  || sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' "${COMMON_DIR}/drivers/Kconfig"

append_section ksu
export_meta KSU_COMMIT "${KSU_ACTUAL_COMMIT}"
export_meta KSU_BASE_COMMIT "${KSU_BASE_COMMIT}"
export_meta KSU_VERSION_CODE "${KSU_VERSION_CODE}"
export_meta KSU_VERSION_TAG "${KSU_VERSION_TAG}"

# ==============================================================================
# 3. Integrate Full SUSFS (susfs4ksu gki-android12-5.10, v2.4.x)
# ==============================================================================
if [ "${ENABLE_SUSFS}" = "true" ]; then
  echo "[*] Integrating SUSFS (${SUSFS_REPO} @ ${SUSFS_BRANCH})..."
  rm -rf "${WORKSPACE}/susfs4ksu"
  retry git clone -b "${SUSFS_BRANCH}" "${SUSFS_REPO}" "${WORKSPACE}/susfs4ksu"
  if [ -n "${SUSFS_COMMIT}" ]; then
    git -C "${WORKSPACE}/susfs4ksu" checkout "${SUSFS_COMMIT}"
  fi

  cd "${WORKSPACE}/susfs4ksu"
  SUSFS_ACTUAL_COMMIT="$(git rev-parse HEAD)"

  # Cherry-pick pershoot's KernelSU-Next coexistence commits when not already upstream
  if [ -n "${SUSFS_PERSHOOT_PICKS:-}" ]; then
    # shellcheck disable=SC2086
    retry git fetch "${SUSFS_PERSHOOT_REPO}" ${SUSFS_PERSHOOT_PICKS} || true
    for sha in ${SUSFS_PERSHOOT_PICKS}; do
      if git merge-base --is-ancestor "${sha}" HEAD 2>/dev/null; then
        echo "[=] Pershoot SUSFS pick ${sha:0:12} already in history"
        continue
      fi
      if git cherry-pick --no-commit "${sha}" 2>/dev/null; then
        git commit -m "susfs: cherry-pick pershoot ${sha:0:12}" >/dev/null 2>&1 || true
        echo "[+] Cherry-picked pershoot SUSFS commit ${sha:0:12}"
      else
        git cherry-pick --abort 2>/dev/null || git reset --hard HEAD
        echo "[!] Pershoot pick ${sha:0:12} skipped (superseded/merged upstream)"
      fi
    done
  fi

  cd "${COMMON_DIR}"
  cp -f "${WORKSPACE}/susfs4ksu/kernel_patches/fs/"* "${COMMON_DIR}/fs/"
  cp -f "${WORKSPACE}/susfs4ksu/kernel_patches/include/linux/"* "${COMMON_DIR}/include/linux/"
  SUSFS_PATCH="50_add_susfs_in_gki-${KERNEL_FAMILY}.patch"
  cp -f "${WORKSPACE}/susfs4ksu/kernel_patches/${SUSFS_PATCH}" "${COMMON_DIR}/${SUSFS_PATCH}"

  # Pre-patch android12-5.10 compatibility fixes
  python3 "${SCRIPT_DIR}/susfs_compat.py" guard-priority-helpers "${COMMON_DIR}/fs/susfs.c"
  python3 "${SCRIPT_DIR}/susfs_compat.py" idmap-compat "${COMMON_DIR}"
  python3 "${SCRIPT_DIR}/susfs_compat.py" fake-sublevel "${COMMON_DIR}" "${KERNEL_SUBLEVEL}"
  python3 "${SCRIPT_DIR}/susfs_compat.py" restore-context "${COMMON_DIR}/${SUSFS_PATCH}" "${COMMON_DIR}"
  python3 "${SCRIPT_DIR}/susfs_compat.py" statx-compat "${COMMON_DIR}/${SUSFS_PATCH}" "${COMMON_DIR}"

  echo "[*] Applying ${SUSFS_PATCH}..."
  patch -p1 < "${COMMON_DIR}/${SUSFS_PATCH}"
  check_no_rejects

  # Post-patch android12-5.10 compatibility fixes
  python3 "${SCRIPT_DIR}/susfs_compat.py" fanotify-arity "${COMMON_DIR}"
  python3 "${SCRIPT_DIR}/susfs_compat.py" vma-pad-fallback "${COMMON_DIR}"

  SUSFS_VER="$(awk -F'"' '/^#define[[:space:]]+SUSFS_VERSION/{print $2; exit}' "${COMMON_DIR}/include/linux/susfs.h" || echo unknown)"
  echo "[+] SUSFS ${SUSFS_VER} (${SUSFS_ACTUAL_COMMIT:0:12}) applied cleanly"

  append_section susfs
  export_meta SUSFS_COMMIT "${SUSFS_ACTUAL_COMMIT}"
  export_meta SUSFS_VERSION "${SUSFS_VER}"
fi

# ==============================================================================
# 4. Integrate Baseband Guard (LSM)
# ==============================================================================
if [ "${ENABLE_BBG}" = "true" ]; then
  echo "[*] Integrating Baseband Guard (${BBG_REPO} @ ${BBG_REF})..."
  cd "${KERNEL_ROOT}"
  rm -rf Baseband-guard
  retry git clone -b "${BBG_REF}" "${BBG_REPO}" Baseband-guard
  BBG_COMMIT="$(git -C Baseband-guard rev-parse HEAD)"

  bash "${KERNEL_ROOT}/Baseband-guard/setup.sh" "${BBG_COMMIT}"
  sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' \
    "${COMMON_DIR}/security/Kconfig"
  grep -q "baseband_guard" "${COMMON_DIR}/security/Kconfig" \
    || { echo "ERROR: baseband_guard missing in security/Kconfig" >&2; exit 1; }

  append_section bbg
  export_meta BBG_COMMIT "${BBG_COMMIT}"
  echo "[+] Baseband Guard (${BBG_COMMIT:0:12}) integrated"
fi

# ==============================================================================
# 5. Apply Ptrace Leak Fix & Unicode Bypass Fix
# ==============================================================================
cd "${COMMON_DIR}"
if [ "${ENABLE_PTRACE_FIX}" = "true" ]; then
  echo "[*] Applying GKI ptrace leak fix..."
  patch -p1 -F 3 --forward < "${WORKSPACE}/kernel_patches/gki_ptrace.patch"
  check_no_rejects
fi

if [ "${ENABLE_UNICODE_FIX}" = "true" ]; then
  echo "[*] Applying Unicode bypass fix (kernel < 6.1)..."
  patch -p1 --forward < "${WORKSPACE}/kernel_patches/common/unicode_bypass_fix_6.1-.patch"
  check_no_rejects
fi

# ==============================================================================
# 6. Integrate NoMount Built-in (CONFIG_NOMOUNT=y)
# ==============================================================================
if [ "${ENABLE_NOMOUNT}" = "true" ]; then
  echo "[*] Integrating NoMount (${NOMOUNT_REPO} @ ${NOMOUNT_REF})..."
  cd "${COMMON_DIR}"
  rm -rf "${COMMON_DIR}/NoMount"
  retry git clone --no-checkout "${NOMOUNT_REPO}" "${COMMON_DIR}/NoMount"
  retry git -C "${COMMON_DIR}/NoMount" fetch --depth=1 origin "${NOMOUNT_REF}"
  git -C "${COMMON_DIR}/NoMount" checkout --detach FETCH_HEAD
  NOMOUNT_COMMIT="$(git -C "${COMMON_DIR}/NoMount" rev-parse HEAD)"

  bash "${COMMON_DIR}/NoMount/kernel/setup.sh" "${NOMOUNT_COMMIT}"
  [ -L "${COMMON_DIR}/fs/nomount" ] || { echo "ERROR: fs/nomount symlink missing" >&2; exit 1; }

  append_section nomount
  export_meta NOMOUNT_COMMIT "${NOMOUNT_COMMIT}"
  echo "[+] NoMount (${NOMOUNT_COMMIT:0:12}) integrated built-in"
fi

# ==============================================================================
# 7. Networking (BBR + WireGuard + FQ/FQ_CoDel/CAKE + IPSet)
# ==============================================================================
if [ "${ENABLE_NETWORKING}" = "true" ]; then
  append_section networking
fi

# ==============================================================================
# 8. Prune undeclared Kconfig symbols & clean localversion (-dirty stripped)
# ==============================================================================
python3 "${SCRIPT_DIR}/append_fragment.py" --prune --dest "${FRAG_DEST}" --tree "${COMMON_DIR}"

echo "[*] Final merged Kconfig fragment (${FRAG_DEST}):"
cat "${FRAG_DEST}"

cd "${COMMON_DIR}"
sed -i 's/-dirty//g' scripts/setlocalversion

if [ -n "${LOCALVERSION_BRAND}" ]; then
  echo "[*] Applying optional localversion brand: ${LOCALVERSION_BRAND}"
  if grep -q 'scm_version}"' scripts/setlocalversion; then
    sed -i '$d' scripts/setlocalversion
    echo "echo \"-${ANDROID_VERSION}-${KERNEL_KMI_GEN}-${LOCALVERSION_BRAND}\"" >> scripts/setlocalversion
  else
    sed -i '$d' scripts/setlocalversion
    echo "echo \"-${LOCALVERSION_BRAND}\"" >> scripts/setlocalversion
  fi
  chmod +x scripts/setlocalversion
else
  echo "[+] Keeping clean stock GKI localversion string (no custom brand suffix)"
fi

# Commit modified tree so setlocalversion never flags dirty
git add -A
git commit -m "nx709j: integrate KSUN + SUSFS + NoMount + hardening" >/dev/null 2>&1 || true

echo "[+] All patches and configs applied cleanly."
