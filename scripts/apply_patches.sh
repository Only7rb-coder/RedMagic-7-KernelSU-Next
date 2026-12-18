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
ENABLE_SILENT_FINGERPRINTS="${INPUT_ENABLE_SILENT_FINGERPRINTS:-${ENABLE_SILENT_FINGERPRINTS:-true}}"
ENABLE_PTRACE_FIX="${INPUT_ENABLE_PTRACE_FIX:-${ENABLE_PTRACE_FIX}}"
ENABLE_UNICODE_FIX="${INPUT_ENABLE_UNICODE_FIX:-${ENABLE_UNICODE_FIX}}"
ENABLE_NETWORKING="${INPUT_ENABLE_NETWORKING:-${ENABLE_NETWORKING}}"
LOCALVERSION_BRAND="${INPUT_LOCALVERSION_BRAND-${LOCALVERSION_BRAND}}"
STOCK_UNAME_RELEASE="${INPUT_STOCK_UNAME_RELEASE-${STOCK_UNAME_RELEASE}}"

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
# 1. Spoof /proc/config.gz from the CLEAN unpatched AOSP tree (STRICT)
# ==============================================================================
# MUST run before any feature patches are added so the generated .config has:
#   - Exact matching Linux 5.10.<SUBLEVEL> header
#   - Exact matching manifest-pinned AOSP Clang version & CC_VERSION_TEXT
#   - Pure stock gki_defconfig (LTO_FULL, cubic default, stock LSM list)
#   - Zero CONFIG_KSU / CONFIG_KSU_SUSFS / CONFIG_NOMOUNT / CONFIG_BBG symbols
if [ "${ENABLE_SPOOF_CONFIG_GZ}" = "true" ]; then
  echo "[*] Generating pure stock /proc/config.gz from clean AOSP gki_defconfig..."
  TMP_CFG="$(mktemp -d)"
  trap 'rm -rf "${TMP_CFG}"' EXIT

  CLANG_REL="$(awk -F= '/^CLANG_PREBUILT_BIN=/{gsub(/[[:space:]"]/,"",$2); print $2; exit}' "${COMMON_DIR}/build.config.common" || true)"
  TOOLS_REL="$(awk -F= '/^BUILDTOOLS_PREBUILT_BIN=/{gsub(/[[:space:]"]/,"",$2); print $2; exit}' "${COMMON_DIR}/build.config.common" || true)"
  STOCK_PATH="${PATH}"
  [ -n "${TOOLS_REL}" ] && [ -d "${KERNEL_ROOT}/${TOOLS_REL}" ] && STOCK_PATH="${KERNEL_ROOT}/${TOOLS_REL}:${STOCK_PATH}"
  [ -n "${CLANG_REL}" ] && [ -d "${KERNEL_ROOT}/${CLANG_REL}" ] && STOCK_PATH="${KERNEL_ROOT}/${CLANG_REL}:${STOCK_PATH}"

  PATH="${STOCK_PATH}" make -C "${COMMON_DIR}" O="${TMP_CFG}/out" \
    ARCH=arm64 LLVM=1 LLVM_IAS=1 \
    CROSS_COMPILE=aarch64-linux-gnu- \
    CROSS_COMPILE_COMPAT=arm-linux-gnueabi- \
    "${KERNEL_DEFCONFIG}" >/dev/null

  STOCK_CFG="${TMP_CFG}/out/.config"
  [ -s "${STOCK_CFG}" ] || { echo "ERROR: Failed to generate clean stock gki_defconfig" >&2; exit 1; }

  # Match official Google certified GKI boot-5.10.img KMI trimming lines (no runner paths)
  GOOGLE_WL="/mnt/disks/build-disk/src/android/common-${KERNEL_FAMILY}-${OS_PATCH_LEVEL_RESOLVED:-lts}/out/${KERNEL_FAMILY}/common/abi_symbollist.raw"
  "${COMMON_DIR}/scripts/config" --file "${STOCK_CFG}" \
    --set-str LOCALVERSION "" \
    --enable LOCALVERSION_AUTO \
    --disable UNUSED_SYMBOLS \
    --enable TRIM_UNUSED_KSYMS \
    --set-str UNUSED_KSYMS_WHITELIST "${GOOGLE_WL}"

  # Sanity-check generated stock config before embedding
  head -n 5 "${STOCK_CFG}" | grep -q "Linux/arm64 ${KERNEL_FULL_VERSION} Kernel Configuration" \
    || { echo "ERROR: Generated stock_defconfig version header mismatch (expected ${KERNEL_FULL_VERSION})" >&2; head -n 5 "${STOCK_CFG}" >&2; exit 1; }
  if grep -Eq 'CONFIG_KSU|CONFIG_NOMOUNT|CONFIG_BBG|baseband_guard' "${STOCK_CFG}"; then
    echo "ERROR: Custom feature symbols leaked into generated stock_defconfig" >&2
    exit 1
  fi

  cp -f "${STOCK_CFG}" "${COMMON_DIR}/arch/arm64/configs/stock_defconfig"
  if ! grep -qF '$(obj)/config_data: $(KCONFIG_CONFIG) FORCE' "${COMMON_DIR}/kernel/Makefile"; then
    if ! grep -qF '$(obj)/config_data: $(srctree)/arch/arm64/configs/stock_defconfig FORCE' "${COMMON_DIR}/kernel/Makefile"; then
      echo "ERROR: Could not locate config_data rule in kernel/Makefile" >&2
      exit 1
    fi
  else
    sed -i 's|$(obj)/config_data: $(KCONFIG_CONFIG) FORCE|$(obj)/config_data: $(srctree)/arch/arm64/configs/stock_defconfig FORCE|' \
      "${COMMON_DIR}/kernel/Makefile"
  fi
  grep -qF '$(obj)/config_data: $(srctree)/arch/arm64/configs/stock_defconfig FORCE' "${COMMON_DIR}/kernel/Makefile" \
    || { echo "ERROR: kernel/Makefile config_data spoof verification failed" >&2; exit 1; }

  echo "[+] /proc/config.gz locked to clean stock Linux ${KERNEL_FULL_VERSION} GKI config ($(wc -l < "${COMMON_DIR}/arch/arm64/configs/stock_defconfig") lines)"
  rm -rf "${TMP_CFG}"
  trap - EXIT
  export_meta SPOOF_CONFIG_GZ_APPLIED "true"
else
  export_meta SPOOF_CONFIG_GZ_APPLIED "false"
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
  # Inject deterministic KSU_GIT_VERSION / KSU_GIT_TAG BEFORE `ifdef KSU_GIT_VERSION_VALID`
  # so ccflags-y receives exact integer KSU_VERSION and un-double-quoted KSU_VERSION_TAG
  # even when checking out a detached KSU_COMMIT.
  python3 - "${KSU_KBUILD}" "${KSU_COMMIT_COUNT}" "${KSU_VERSION_TAG}" <<'PY'
import pathlib, sys

kbuild = pathlib.Path(sys.argv[1])
count, tag = sys.argv[2], sys.argv[3]
src = kbuild.read_text(encoding="utf-8")
marker = "# CI: deterministic KSU_VERSION"
if marker not in src:
    anchor = "ifdef KSU_GIT_VERSION_VALID"
    if anchor not in src:
        sys.exit(f"ERROR: '{anchor}' not found in {kbuild}")
    inject = (
        f"{marker}\n"
        f"KSU_GIT_VERSION := {count}\n"
        f"KSU_GIT_TAG := {tag}\n"
        f"KSU_GIT_VERSION_VALID := 1\n\n"
    )
    src = src.replace(anchor, inject + anchor, 1)
    kbuild.write_text(src, encoding="utf-8")
    print(f"[+] Pinned deterministic KSU_VERSION={30000 + int(count)} KSU_VERSION_TAG={tag} in Kbuild")
PY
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

  # Cherry-pick pershoot's KernelSU-Next coexistence commits (fail loudly on fetch/conflict
  # unless the exact semantic change is already present upstream).
  if [ -n "${SUSFS_PERSHOOT_PICKS:-}" ]; then
    # shellcheck disable=SC2086
    retry git fetch "${SUSFS_PERSHOOT_REPO}" ${SUSFS_PERSHOOT_PICKS}
    for sha in ${SUSFS_PERSHOOT_PICKS}; do
      if git merge-base --is-ancestor "${sha}" HEAD 2>/dev/null; then
        echo "[=] Pershoot SUSFS pick ${sha:0:12} already in history"
        continue
      fi
      if git cherry-pick --no-commit "${sha}"; then
        git commit -m "susfs: cherry-pick pershoot ${sha:0:12}" >/dev/null 2>&1 || true
        echo "[+] Cherry-picked pershoot SUSFS commit ${sha:0:12}"
      else
        git cherry-pick --abort 2>/dev/null || git reset --hard HEAD
        # Verify whether the commit's semantic change is already merged upstream
        already_merged=false
        case "${sha}" in
          6387756d64b3ab9ececefc4523627a9ee05a7519)
            grep -q 'CONFIG_KSU_SUSFS_SUS_MOUNT' kernel_patches/fs/susfs.c && already_merged=true
            ;;
          161c058fed5544a6573d87124f346dadd5c4962d)
            grep -q 'is_susfs_uname_set' kernel_patches/fs/susfs.c && already_merged=true
            ;;
        esac
        if [ "${already_merged}" = "true" ]; then
          echo "[=] Pershoot pick ${sha:0:12} superseded/merged upstream"
        else
          echo "ERROR: Pershoot coexistence commit ${sha} failed to cherry-pick cleanly onto ${SUSFS_ACTUAL_COMMIT:0:12}" >&2
          exit 1
        fi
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
  if [ "${ENABLE_SILENT_FINGERPRINTS}" = "true" ]; then
    python3 "${SCRIPT_DIR}/susfs_compat.py" log-rl-fallback "${COMMON_DIR}/fs/susfs.c" --default-off
  else
    python3 "${SCRIPT_DIR}/susfs_compat.py" log-rl-fallback "${COMMON_DIR}/fs/susfs.c"
  fi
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
else
  # KernelSU-Next Kconfig declares `config KSU_SUSFS ... default y`; explicitly
  # disable it so olddefconfig never tries to compile SUSFS without linux/susfs.h.
  append_section susfs_disabled
  export_meta SUSFS_COMMIT "disabled"
  export_meta SUSFS_VERSION "disabled"
fi

# ==============================================================================
# 4. Integrate Baseband Guard (LSM) + Runtime Stealth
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

  if [ "${ENABLE_SILENT_FINGERPRINTS}" = "true" ]; then
    # Hide "baseband_guard" from /sys/kernel/security/lsm while keeping LSM hooks active
    python3 "${SCRIPT_DIR}/susfs_compat.py" hide-bbg-lsm "${COMMON_DIR}/security/security.c"
    # Silence Telegram/repo dmesg banner in bbg_init()
    BBG_C="${KERNEL_ROOT}/Baseband-guard/baseband_guard.c"
    if [ -f "${BBG_C}" ]; then
      sed -i 's/pr_info("baseband_guard power by/pr_debug("baseband_guard power by/; s/pr_info("baseband_guard repo:/pr_debug("baseband_guard repo:/; s/pr_info("baseband_guard version:/pr_debug("baseband_guard version:/' "${BBG_C}"
      echo "[+] Silenced Baseband Guard boot dmesg banner"
    fi
  fi

  append_section bbg
  export_meta BBG_COMMIT "${BBG_COMMIT}"
  echo "[+] Baseband Guard (${BBG_COMMIT:0:12}) integrated"
else
  export_meta BBG_COMMIT "disabled"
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
# 6. Integrate NoMount Built-in (CONFIG_NOMOUNT=y) + Boot Log Stealth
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

  if [ "${ENABLE_SILENT_FINGERPRINTS}" = "true" ]; then
    NM_H="${COMMON_DIR}/NoMount/kernel/src/nomount.h"
    if [ -f "${NM_H}" ]; then
      sed -i 's|printk(KERN_INFO "NoMount: "|pr_debug("NoMount: "|g' "${NM_H}"
      echo "[+] Silenced NoMount INFO dmesg messages"
    fi
  fi

  append_section nomount
  export_meta NOMOUNT_COMMIT "${NOMOUNT_COMMIT}"
  echo "[+] NoMount (${NOMOUNT_COMMIT:0:12}) integrated built-in"
else
  export_meta NOMOUNT_COMMIT "disabled"
fi

# ==============================================================================
# 7. Networking (BBR + WireGuard + FQ/FQ_CoDel/CAKE + IPSet)
# ==============================================================================
if [ "${ENABLE_NETWORKING}" = "true" ]; then
  append_section networking
fi

# ==============================================================================
# 8. Hide Extra Feature Symbols from /proc/kallsyms
# ==============================================================================
if [ "${ENABLE_SILENT_FINGERPRINTS}" = "true" ]; then
  python3 "${SCRIPT_DIR}/susfs_compat.py" hide-extra-symbols "${COMMON_DIR}/scripts/kallsyms.c"
fi

# ==============================================================================
# 9. Lock 100% Stock Kernel Identity (ALWAYS APPLIED REGARDLESS OF TOGGLES)
# ==============================================================================
# Append identity section LAST so no feature section can override LOCALVERSION.
append_section identity
python3 "${SCRIPT_DIR}/append_fragment.py" --prune --dest "${FRAG_DEST}" --tree "${COMMON_DIR}"

echo "[*] Final merged Kconfig fragment (${FRAG_DEST}):"
cat "${FRAG_DEST}"

cd "${COMMON_DIR}"

# Remove any stray localversion* files that setlocalversion would concatenate
rm -f "${COMMON_DIR}"/localversion*

# Defense-in-depth hardening of scripts/setlocalversion: strip -dirty and `+`
sed -i 's/-dirty//g; s/\${scm:++}//g' "${COMMON_DIR}/scripts/setlocalversion"
chmod +x "${COMMON_DIR}/scripts/setlocalversion"

# Compute exact .scmversion and BUILD_NUMBER (common/Makefile appends -ab$(BUILD_NUMBER))
RESOLVED_BUILD_NUMBER=""
SCM_STR=""

if [ -n "${STOCK_UNAME_RELEASE}" ]; then
  EXPECTED_PREFIX="${KERNEL_FULL_VERSION}-"
  if [[ "${STOCK_UNAME_RELEASE}" != "${EXPECTED_PREFIX}"* ]]; then
    echo "ERROR: STOCK_UNAME_RELEASE ('${STOCK_UNAME_RELEASE}') must start with '${EXPECTED_PREFIX}' matching the synced OS_PATCH_LEVEL (${OS_PATCH_LEVEL_RESOLVED})." >&2
    exit 1
  fi
  SUFFIX="${STOCK_UNAME_RELEASE#${KERNEL_FULL_VERSION}}"
  if [[ "${SUFFIX}" =~ ^(.*)-ab([0-9]+)$ ]]; then
    SCM_STR="${BASH_REMATCH[1]}"
    RESOLVED_BUILD_NUMBER="${BASH_REMATCH[2]}"
  else
    SCM_STR="${SUFFIX}"
    RESOLVED_BUILD_NUMBER=""
  fi
  echo "[+] Using exact STOCK_UNAME_RELEASE override: ${STOCK_UNAME_RELEASE}"
elif [ -n "${LOCALVERSION_BRAND}" ]; then
  SCM_STR="-${ANDROID_VERSION}-${KERNEL_KMI_GEN}-${LOCALVERSION_BRAND}"
  RESOLVED_BUILD_NUMBER=""
  echo "[!] Applying explicit LOCALVERSION_BRAND override: ${SCM_STR}"
else
  DIST_PART=""
  if [ -n "${STOCK_COMMIT_DISTANCE:-}" ]; then
    DIST_PART="-${STOCK_COMMIT_DISTANCE}"
  fi
  SCM_STR="-${ANDROID_VERSION}-${KERNEL_KMI_GEN}${DIST_PART}-g${KERNEL_SOURCE_COMMIT:0:12}"
  RESOLVED_BUILD_NUMBER="${STOCK_BUILD_NUMBER_RESOLVED:-}"
  echo "[+] Locking 100% stock AOSP GKI uname -r identity"
fi

EXPECTED_UTS_RELEASE="${KERNEL_FULL_VERSION}${SCM_STR}${RESOLVED_BUILD_NUMBER:+-ab${RESOLVED_BUILD_NUMBER}}"
if [ "${#EXPECTED_UTS_RELEASE}" -gt 64 ]; then
  echo "ERROR: Computed UTS_RELEASE '${EXPECTED_UTS_RELEASE}' exceeds Linux 64-byte uts_len limit (${#EXPECTED_UTS_RELEASE} chars)" >&2
  exit 1
fi
if [[ "${EXPECTED_UTS_RELEASE}" == *"-dirty"* ]] || [[ "${EXPECTED_UTS_RELEASE}" == *"+"* ]]; then
  echo "ERROR: Computed UTS_RELEASE contains forbidden dirty/+ token: '${EXPECTED_UTS_RELEASE}'" >&2
  exit 1
fi

# Writing common/.scmversion causes scripts/setlocalversion to emit the exact
# stock suffix without querying git, AND keeps git HEAD untouched at the genuine
# upstream AOSP commit + timestamp (NO `git commit` in common/!).
printf '%s\n' "${SCM_STR}" > "${COMMON_DIR}/.scmversion"

# Compute exact normalized UTS_VERSION that scripts/mkcompile_h will produce
NORMALIZED_TS="$(echo ${KBUILD_BUILD_TIMESTAMP})"
EXPECTED_UTS_VERSION="#${KBUILD_BUILD_VERSION:-1} SMP PREEMPT ${NORMALIZED_TS}"
EXPECTED_UTS_VERSION="${EXPECTED_UTS_VERSION:0:64}"

export_meta RESOLVED_BUILD_NUMBER "${RESOLVED_BUILD_NUMBER}"
export_meta EXPECTED_UTS_RELEASE "${EXPECTED_UTS_RELEASE}"
export_meta EXPECTED_UTS_VERSION "${EXPECTED_UTS_VERSION}"

echo "[+] Expected uname -r : ${EXPECTED_UTS_RELEASE}"
echo "[+] Expected uname -v : ${EXPECTED_UTS_VERSION}"
echo "[+] Upstream HEAD kept: $(git -C "${COMMON_DIR}" rev-parse --short=12 HEAD) (no local commit created)"
echo "[+] All patches, stealth hardening, and stock identity applied cleanly."
