# RedMagic 7 / 7 Pro (`NX709J` / `NX679J`) GKI 2.0 Custom Kernel CI

Automated GitHub Actions pipeline building a ready-to-flash **AnyKernel3** GKI 2.0 (`android12-5.10`) kernel for **Nubia RedMagic 7 / 7 Pro** (`NX709J` / `NX679J`, Qualcomm SM8450 Snapdragon 8 Gen 1) with **100% stock kernel identity**, **KernelSU-Next**, **full SUSFS v2.4.x**, **built-in NoMount**, **Baseband Guard**, and strict **GKI ABI CRC + binary identity gating**.

## Architecture & Source Selection

- **Target Hardware**: `NX709J` (RedMagic 7 Pro) and `NX679J` (RedMagic 7), both Qualcomm SM8450 (Snapdragon 8 Gen 1) launched on Android 12 under Google's mandatory **GKI 2.0** (`android12-5.10`, `KMI_GENERATION=9`, `5.10.x-android12-9`).
- **Official AOSP GKI (`android12-5.10`) + Vendor Module Preservation**:
  - On GKI 2.0 devices, all hardware-specific vendor drivers (**Wi-Fi `qca_cld3`, camera ISP, under-display fingerprint, shoulder triggers, RGB LEDs, and internal cooling fan / thermal control**) live in `vendor_boot` and `vendor_dlkm` as out-of-tree modules compiled against Google's `android12-5.10` KMI symbol table.
  - This pipeline syncs Google's authoritative AOSP manifest (`https://android.googlesource.com/kernel/manifest`, branch `common-android12-5.10-<OS_PATCH_LEVEL>`) using Google's exact pinned AOSP Clang toolchain (`build/build.sh`), applies all patches without mutating exported GKI structs, and enforces `scripts/check_abi.sh` (`Module.symvers` vs `android/abi_gki_aarch64.xml` — **0 missing exports, 0 CRC drift**). Flashing the resulting AnyKernel3 zip uses pure GKI `split_boot` + `flash_boot` to replace only `Image` inside `boot`, leaving stock ramdisk and vendor partitions untouched.

## 100% Stock Kernel Identity (Always Enforced)

Regardless of which feature toggles are enabled or disabled, the pipeline locks every kernel identity surface to match pure stock Google/Nubia GKI 2.0:

- **`uname -r`**: Exact stock format `5.10.<sublevel>-android12-9-00001-g<upstream12hex>-ab<build_number>` (or verbatim `STOCK_UNAME_RELEASE` matching your stock `adb shell uname -r`). Written via `common/.scmversion` + `BUILD_NUMBER` with `CONFIG_LOCALVERSION=""`, `CONFIG_LOCALVERSION_AUTO=y`, no local `git commit` in `common/`, and `-dirty` / `+` stripped.
- **`uname -v` / `/proc/version`**: `KBUILD_BUILD_USER=build-user`, `KBUILD_BUILD_HOST=build-host`, `KBUILD_BUILD_VERSION=1`, and the exact upstream AOSP Google commit UTC timestamp formatted with GNU `date` space-padded `%e` (or explicit `STOCK_BUILD_TIMESTAMP`) — never the CI runner's wall-clock time. Re-exported in `POST_DEFCONFIG_CMDS` so AOSP `build/_setup_env.sh` cannot clobber it.
- **`/proc/config.gz`**: Generated directly from the **clean, unpatched** synced AOSP `common` tree (`gki_defconfig`) using the exact manifest-pinned AOSP Clang toolchain before any patches are applied, guaranteeing exact sublevel + Clang version alignment and zero leaks of `CONFIG_KSU`, `CONFIG_KSU_SUSFS`, `CONFIG_NOMOUNT`, `CONFIG_BBG`, `baseband_guard`, `CONFIG_LTO_CLANG_THIN`, `CONFIG_DEFAULT_BBR`, or `CONFIG_WIREGUARD`.
- **Runtime Anti-Fingerprint Hardening**:
  - Omits `baseband_guard` from `/sys/kernel/security/lsm` (`security/security.c:lsm_append`) while keeping all BBG LSM hooks active.
  - Strips `ksu_*`, `susfs_*`, `nomount*`, `nm_*`, `bbg_*`, and `baseband_guard*` symbols from `/proc/kallsyms` (`scripts/kallsyms.c`).
  - Silences BBG/NoMount boot banners in `dmesg` and initializes SUSFS `susfs_is_log_enabled` to false (runtime `ksu_susfs enable_log 1` still works).
- **Binary Verification Gate**: CI inspects the linked `Image` banner, decompresses embedded `IKCFG_ST..IKCFG_ED`, and audits `.tmp_vmlinux.kallsyms2.S`, failing the build on any mismatch or leak.

## Integrated Feature Stack

1. **KernelSU-Next (`pershoot/KernelSU-Next`, `dev-susfs`, built-in `CONFIG_KSU=y`)**:
   - Deterministic `KSU_VERSION` (`30000 + commit_count` at `merge-base(HEAD, origin/dev)`) and un-double-quoted `KSU_VERSION_TAG` injected cleanly in `Kbuild` before `ccflags-y`.
   - Unused Samsung-only compat hooks (`CONFIG_KSU_SAMSUNG_*`) disabled on SM8450.
2. **Full SUSFS (`simonpunk/susfs4ksu`, `gki-android12-5.10`, v2.4.x)**:
   - Cherry-picks `@pershoot`'s two required coexistence commits (`6387756d64b3` and `161c058fed55`) with strict verification.
   - Enables `SUS_PATH`, `SUS_MOUNT`, `SUS_KSTAT`, `SPOOF_UNAME`, `HIDE_KSU_SUSFS_SYMBOLS`, `SPOOF_CMDLINE_OR_BOOTCONFIG`, `OPEN_REDIRECT`, `SUS_MAP`, `PRIORITY_UID_FILTER`, and `ENABLE_LOG` (quiet at boot).
   - Full `android12-5.10` compatibility shims in `scripts/susfs_compat.py` (`idmap-compat`, `guard-priority-helpers`, `log-rl-fallback`, `restore-context`, `statx-compat` for `5.10.276+`, `fake-sublevel` for `<= 5.10.117`, `fanotify-arity`, `vma-pad-fallback`).
   - Cleanly disables `CONFIG_KSU_SUSFS` when `enable_susfs=false`.
3. **NoMount Built-in (`maxsteeel/nomount`, `CONFIG_NOMOUNT=y`)**:
   - In-RAM VFS path-redirection subsystem (`fs/nomount`) with `CONFIG_KEYS=y`, `CONFIG_OVERLAY_FS=y`, `CONFIG_TMPFS_XATTR=y`, `CONFIG_TMPFS_POSIX_ACL=y`.
4. **Baseband Guard (`vc-teahouse/Baseband-guard`, `CONFIG_BBG=y`)**:
   - Built-in LSM (`selinux,baseband_guard`) with `/sys/kernel/security/lsm` and `dmesg` stealth.
5. **Hardening & ABI-Clean Performance/Networking**:
   - Ptrace leak fix (`gki_ptrace.patch`) and Unicode bypass fix (`unicode_bypass_fix_6.1-.patch`).
   - Thin LTO (`LTO=thin` with 16 GB swap), BBR default TCP congestion control, `FQ`/`FQ_CoDel`/`CAKE`, WireGuard, IPSet, TTL/HL netfilter targets.

## Quick Start (Trigger Build via GitHub Actions)

### Match Your Exact Stock Kernel (Optional)
Run `adb shell uname -r` and `adb shell uname -v` on your `NX679J`/`NX709J`. By default, `OS_PATCH_LEVEL="lts"` produces a pure stock AOSP GKI identity matching the latest `android12-5.10-lts` commit and official Google build ID. To mirror an exact stock firmware string verbatim:

```bash
gh workflow run build.yml \
  -f os_patch_level=2022-05 \
  -f stock_uname_release="5.10.101-android12-9-00001-g2a3b4c5d6e7f-ab8871234" \
  -f stock_build_timestamp="Thu May 19 09:42:11 UTC 2022" \
  -f enable_susfs=true \
  -f enable_nomount=true \
  -f enable_bbg=true \
  -f enable_networking=true \
  -f publish_release=true
```

Or run with defaults for latest LTS + 100% stock AOSP GKI identity:

```bash
gh workflow run build.yml -f publish_release=true
```
