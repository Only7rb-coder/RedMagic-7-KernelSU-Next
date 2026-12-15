# RedMagic 7 / 7 Pro (`NX709J`) GKI 2.0 Custom Kernel CI

Automated GitHub Actions pipeline building a ready-to-flash **AnyKernel3** GKI 2.0 (`android12-5.10`) kernel for **Nubia RedMagic 7 / 7 Pro** (`NX709J` / `NX679J`, Qualcomm SM8450 Snapdragon 8 Gen 1) with **KernelSU-Next**, **full SUSFS v2.4.x**, **built-in NoMount**, **Baseband Guard**, and strict **GKI ABI CRC gating**.

## Architecture & Source Selection

- **Target Hardware**: `NX709J` (RedMagic 7 Pro) and `NX679J` (RedMagic 7), both Qualcomm SM8450 (Snapdragon 8 Gen 1) launched on Android 12 under Google's mandatory **GKI 2.0** (`android12-5.10`, `KMI_GENERATION=9`, `5.10.x-android12-9`).
- **Why Official AOSP GKI (`android12-5.10`) Instead of a Partial Vendor Drop**:
  - Nubia/ZTE has not maintained a complete, standalone buildable `NX709J` kernel repository.
  - On GKI 2.0 devices, all hardware-specific vendor drivers (**Wi-Fi `qca_cld3`, camera ISP, under-display fingerprint, shoulder triggers, RGB LEDs, and internal cooling fan / thermal control**) live in `vendor_boot` and `vendor_dlkm` as out-of-tree modules compiled against Google's `android12-5.10` KMI symbol table.
  - This pipeline syncs Google's authoritative AOSP manifest (`https://android.googlesource.com/kernel/manifest`, branch `common-android12-5.10-<OS_PATCH_LEVEL>`) using Google's exact pinned AOSP Clang toolchain (`build/build.sh`), applies all patches without mutating exported GKI structs, and enforces `scripts/check_abi.sh` (`Module.symvers` vs `android/abi_gki_aarch64.xml` — **0 CRC drift**). Flashing the resulting AnyKernel3 zip touches only `boot` (`Image`), preserving 100% of stock Nubia vendor modules.

## Integrated Feature Stack

1. **KernelSU-Next (`pershoot/KernelSU-Next`, `dev-susfs`, built-in `CONFIG_KSU=y`)**:
   - Upstream `KernelSU-Next/KernelSU-Next` `dev` transitioned SUSFS to LKM/guard mode; `@pershoot`'s `dev-susfs` branch (maintained by the core KernelSU-Next maintainer) provides native built-in `CONFIG_KSU_SUSFS` hooks with deterministic `KSU_VERSION` pinning (`30000 + commit_count` at `merge-base(HEAD, origin/dev)`) so the official KernelSU-Next Manager matches cleanly.
   - *KPM Note*: KernelSU-Next does not include KernelPatch (`CONFIG_KPM`); KPM is specific to `SukiSU-Ultra` / `APatch`.
2. **Full SUSFS (`simonpunk/susfs4ksu`, `gki-android12-5.10`, v2.4.x)**:
   - Enables `SUS_PATH`, `SUS_MOUNT`, `SUS_KSTAT`, `SPOOF_UNAME`, `HIDE_KSU_SUSFS_SYMBOLS`, `SPOOF_CMDLINE_OR_BOOTCONFIG`, `OPEN_REDIRECT`, `SUS_MAP`, `PRIORITY_UID_FILTER`, and `ENABLE_LOG`.
   - Applies automated `android12-5.10` compatibility shims (`scripts/susfs_compat.py`): `i_user_ns()` -> `&init_user_ns`, `__maybe_unused` credential helpers, `<trace/hooks/*.h>` context restore, sublevel `<= 117` `fdinfo.c` reshape (`5.10.66`/`5.10.101`), `fanotify_fdinfo()` 3-arg arity fix, and `VMA_PAD_START` fallback.
3. **NoMount Built-in (`maxsteeel/nomount`, `CONFIG_NOMOUNT=y`)**:
   - In-RAM VFS path-redirection subsystem compiled directly into the kernel (`fs/nomount`) alongside `CONFIG_KEYS=y`, `CONFIG_OVERLAY_FS=y`, `CONFIG_TMPFS_XATTR=y`, `CONFIG_TMPFS_POSIX_ACL=y`.
   - Eliminates `/proc/mounts` pollution when paired with the NoMount metamodule.
4. **Hardening & Detection Resistance**:
   - **Baseband Guard (`vc-teahouse/Baseband-guard`)**: Built-in LSM (`CONFIG_BBG=y`, `selinux,baseband_guard`) protecting baseband/critical partitions without weakening SELinux.
   - **`/proc/config.gz` Stock Spoofing**: Embeds the official stock AOSP GKI 5.10 `.config` via `kernel/Makefile` `config_data`, hiding `CONFIG_KSU`/`CONFIG_KSU_SUSFS`/`CONFIG_NOMOUNT`/`CONFIG_BBG` from config readers.
   - **Ptrace Leak Fix** (`gki_ptrace.patch`) and **Unicode Bypass Fix** (`unicode_bypass_fix_6.1-.patch`).
   - **Clean Localversion**: Strips `-dirty`, preserves a stock-looking GKI `android12-9` release string by default, and stamps reproducible upstream AOSP commit timestamps (`KBUILD_BUILD_USER=build-user`, `KBUILD_BUILD_HOST=build-host`).
5. **Performance & Networking (ABI-Safe)**:
   - **Thin LTO** (`LTO=thin` with 16 GB runner swap)
   - **BBR** default TCP congestion control (`CONFIG_DEFAULT_BBR=y`), `FQ`, `FQ_CoDel`, `CAKE`
   - **WireGuard** (`CONFIG_WIREGUARD=y`), IPSet, TTL/HL netfilter targets

## Repository Layout

```text
.
├── .github/workflows/build.yml      # GitHub Actions CI + Release publisher
├── config.env                       # NX709J device profile & component refs
├── configs/
│   ├── legacy-fragment.config       # build.sh POST_DEFCONFIG_CMDS fragment hook
│   └── nx709j_features.fragment     # Modular Kconfig feature definitions
└── scripts/
    ├── setup_sources.sh             # AOSP GKI repo sync + GLIBC/sublevel fixes
    ├── apply_patches.sh             # KSUN + SUSFS + NoMount + BBG + hardening
    ├── susfs_compat.py              # android12-5.10 SUSFS compatibility shims
    ├── append_fragment.py           # Idempotent Kconfig fragment merger & pruner
    ├── check_abi.sh                 # Strict Module.symvers vs abi_gki_aarch64.xml gate
    └── package_anykernel.sh         # AnyKernel3 packager + release README + optional boot.img
```

## Quick Start (Fork & Build via GitHub Actions)

### 1. Create or Fork the Repository
Push this repository to your GitHub account (or fork an existing copy):

```bash
git init && git branch -M main
git add .
git commit -m "init: NX709J GKI 5.10 KSUN + SUSFS + NoMount pipeline"
gh repo create redmagic7-nx709j-kernel --public --source=. --push
```

### 2. Enable GitHub Actions & Release Write Permissions
1. Open the **Actions** tab and enable workflows if prompted.
2. Go to **Settings -> Actions -> General -> Workflow permissions**, select **Read and write permissions**, and save.
3. *(Optional)* To enable the Monday weekly LTS rebuild cron, add a repository variable under **Settings -> Secrets and variables -> Actions -> Variables**: `ENABLE_SCHEDULED_BUILDS` = `true`.

### 3. Match Your Stock Kernel Sublevel (Optional)
Run `adb shell uname -r` on your `NX709J`. The default `OS_PATCH_LEVEL="lts"` in `config.env` builds the latest `android12-5.10` LTS (`5.10.269+`) with full `android12-9` KMI compatibility. To pin the exact stock sublevel instead, edit `OS_PATCH_LEVEL` in `config.env` or pass `os_patch_level` at dispatch time:

| Stock `uname -r` prefix | `os_patch_level` value |
| --- | --- |
| `5.10.66-android12-9` | `2022-01` |
| `5.10.101-android12-9` | `2022-05` |
| `5.10.136-android12-9` | `2022-11` |
| `5.10.168-android12-9` | `2023-05` |
| `5.10.177-android12-9` | `2023-07` |
| `5.10.198-android12-9` | `2024-01` |
| `5.10.269-android12-9` | `2026-10` |
| Latest LTS | `lts` |

### 4. Trigger the Build
- **Web UI**: **Actions -> Build RedMagic 7 (NX709J) Kernel -> Run workflow**.
- **GitHub CLI**:
  ```bash
  gh workflow run build.yml \
    -f os_patch_level=lts \
    -f enable_susfs=true \
    -f enable_nomount=true \
    -f enable_bbg=true \
    -f enable_networking=true \
    -f publish_release=true
  ```
- Optional: pass `-f stock_boot_img_url=https://...` to automatically generate a repacked `*-boot.img` alongside `RedMagic7-KSUN-SUSFS-NoMount-<version>-<date>.zip`.

### 5. Flash & Post-Flash Setup
1. Back up your stock `boot.img` (`boot_a`/`boot_b`).
2. Download `RedMagic7-KSUN-SUSFS-NoMount-<version>-<date>.zip` from **Releases** (or **Actions -> Artifacts**).
3. Flash via **Kernel Flasher** or custom recovery (or repack stock `boot.img` with the zip's `Image` via `magiskboot` and run `fastboot flash boot new-boot.img`).
4. Install **KernelSU-Next Manager** from [KernelSU-Next Releases](https://github.com/KernelSU-Next/KernelSU-Next/releases).
5. Install the **SUSFS userspace module** ([sidex15/susfs4ksu-module](https://github.com/sidex15/susfs4ksu-module/releases)) and the **NoMount metamodule** ([maxsteeel/nomount](https://github.com/maxsteeel/nomount/releases)) in KernelSU-Next Manager, then reboot.
6. Verify with `su -c ksu_susfs show version` and `su -c nm version`.
