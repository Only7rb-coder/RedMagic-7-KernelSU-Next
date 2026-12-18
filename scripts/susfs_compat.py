#!/usr/bin/env python3
"""Compatibility & stealth helpers for SUSFS v2.4.x / BBG / NoMount on android12-5.10.

Subcommands (all idempotent and anchor-checked):
  guard-priority-helpers <fs/susfs.c>
      Marks susfs_switch_to_ksu_domain() and susfs_restore_creds() __maybe_unused
      so -Werror,-Wunused-function never fails builds when callers vary.

  log-rl-fallback <fs/susfs.c> [--default-off]
      Adds missing SUSFS_LOGI_RL/SUSFS_LOGE_RL stubs to the #else branch of
      CONFIG_KSU_SUSFS_ENABLE_LOG and optionally initializes susfs_is_log_enabled
      to DEFINE_STATIC_KEY_FALSE so boot dmesg stays clean (runtime toggle via
      `ksu_susfs enable_log 1` continues to work normally).

  idmap-compat <kernel_common_dir>
      Rewrites i_uid_into_mnt(i_user_ns(...), ...) to i_uid_into_mnt(&init_user_ns, ...)
      when include/linux/fs.h lacks i_user_ns() (all 5.10 kernels).

  fake-sublevel <kernel_common_dir> <sublevel_int>
      Applies context alignment for older android12-5.10 sublevels:
        - sublevel <= 43:  fs/proc/base.c min_t(size_t, ...)
        - sublevel <= 117: fs/notify/fdinfo.c inotify_mark_user_mask() reshape

  restore-context <patch_file> <kernel_common_dir>
      Re-inserts missing `#include <trace/hooks/*.h>` context lines expected by
      hunk #1 of the SUSFS patch and creates empty stub headers if absent.

  statx-compat <patch_file> <kernel_common_dir>
      Adapts SUSFS fs/stat.c vfs_statx() hunk when kernel >= 5.10.276 backports
      `if (error) goto out_path;` between vfs_getattr() and stat->mnt_id.

  fanotify-arity <kernel_common_dir>
      Widens fanotify_fdinfo() to 3 arguments whenever SUSFS widened show_fdinfo().

  vma-pad-fallback <kernel_common_dir>
      Defines a no-padding VMA_PAD_START(vma) fallback in fs/proc/task_mmu.c on
      older 5.10 sublevels that predate Google's page-size migration macros.

  hide-bbg-lsm <security/security.c>
      Omits "baseband_guard" from lsm_names (/sys/kernel/security/lsm) inside
      lsm_append() while leaving all Baseband Guard LSM hooks 100% active.

  hide-extra-symbols <scripts/kallsyms.c>
      Adds prefix filtering in is_ignored_symbol() so ksu_/susfs_/nomount/nm_/
      bbg_/baseband_guard symbols never leak into /proc/kallsyms.
"""

import pathlib
import re
import sys


def die(msg: str) -> None:
    sys.exit(f"ERROR: {msg}")


def cmd_guard_priority_helpers(susfs_c: pathlib.Path) -> None:
    if not susfs_c.exists():
        die(f"{susfs_c}: not found")
    src = susfs_c.read_text(encoding="utf-8")
    replacements = [
        (
            "static struct cred *susfs_switch_to_ksu_domain(void) {",
            "static struct cred * __maybe_unused susfs_switch_to_ksu_domain(void) {",
        ),
        (
            "static void susfs_restore_creds(struct cred *orig_cred) {",
            "static void __maybe_unused susfs_restore_creds(struct cred *orig_cred) {",
        ),
    ]
    changed = 0
    for old, new in replacements:
        if new in src:
            continue
        if old in src:
            src = src.replace(old, new, 1)
            changed += 1
    if changed:
        susfs_c.write_text(src, encoding="utf-8")
        print(f"[+] susfs.c: marked {changed} credential helper(s) __maybe_unused")
    else:
        print("[=] susfs.c: credential helpers already compatible")


def cmd_log_rl_fallback(susfs_c: pathlib.Path, default_off: bool) -> None:
    if not susfs_c.exists():
        die(f"{susfs_c}: not found")
    src = susfs_c.read_text(encoding="utf-8")
    changed = False

    else_block_old = (
        "#else\n"
        "#define SUSFS_LOGI(fmt, ...) \n"
        "#define SUSFS_LOGE(fmt, ...) \n"
        "#endif"
    )
    else_block_old_notrail = (
        "#else\n"
        "#define SUSFS_LOGI(fmt, ...)\n"
        "#define SUSFS_LOGE(fmt, ...)\n"
        "#endif"
    )
    else_block_new = (
        "#else\n"
        "#define SUSFS_LOGI(fmt, ...)\n"
        "#define SUSFS_LOGE(fmt, ...)\n"
        "#define SUSFS_LOGI_RL(fmt, ...)\n"
        "#define SUSFS_LOGE_RL(fmt, ...)\n"
        "#endif"
    )
    if else_block_new not in src:
        if else_block_old in src:
            src = src.replace(else_block_old, else_block_new, 1)
            changed = True
            print("[+] susfs.c: added SUSFS_LOGI_RL/SUSFS_LOGE_RL #else stubs")
        elif else_block_old_notrail in src:
            src = src.replace(else_block_old_notrail, else_block_new, 1)
            changed = True
            print("[+] susfs.c: added SUSFS_LOGI_RL/SUSFS_LOGE_RL #else stubs")

    if default_off:
        key_true = "DEFINE_STATIC_KEY_TRUE(susfs_is_log_enabled);"
        key_false = "DEFINE_STATIC_KEY_FALSE(susfs_is_log_enabled);"
        if key_true in src:
            src = src.replace(key_true, key_false, 1)
            changed = True
            print("[+] susfs.c: initialized susfs_is_log_enabled to FALSE (clean boot dmesg)")
        elif key_false in src:
            print("[=] susfs.c: susfs_is_log_enabled already FALSE")

    if changed:
        susfs_c.write_text(src, encoding="utf-8")


def cmd_idmap_compat(tree: pathlib.Path) -> None:
    fs_h = tree / "include/linux/fs.h"
    if fs_h.exists() and "i_user_ns" in fs_h.read_text(encoding="utf-8", errors="replace"):
        print("[=] include/linux/fs.h provides i_user_ns(); no rewrite needed")
        return

    susfs_c = tree / "fs/susfs.c"
    if not susfs_c.exists():
        die(f"{susfs_c}: not found")
    src = susfs_c.read_text(encoding="utf-8")
    if "i_user_ns" not in src:
        print("[=] fs/susfs.c has no i_user_ns reference")
        return

    call_re = re.compile(r"i_uid_into_mnt\(i_user_ns\(([^()]*)\),")
    out, count = call_re.subn(r"i_uid_into_mnt(&init_user_ns,", src)
    if count == 0:
        die("i_user_ns found in fs/susfs.c but expected i_uid_into_mnt() call shape did not match")
    if "i_user_ns" in out:
        die(f"{out.count('i_user_ns')} i_user_ns reference(s) remain after rewrite")
    susfs_c.write_text(out, encoding="utf-8")
    print(f"[+] fs/susfs.c: rewrote {count} i_uid_into_mnt(i_user_ns(...)) call(s) to &init_user_ns")


def reshape_fdinfo_c(path: pathlib.Path) -> None:
    src = path.read_text(encoding="utf-8")
    fdinfo_decl = re.compile(
        r"^static void inotify_fdinfo\(struct seq_file \*m, struct fsnotify_mark \*mark\)$",
        re.M,
    )
    if not fdinfo_decl.search(src):
        die(f"{path}: inotify_fdinfo() not found")

    mask_decl = re.compile(r"^[ \t]*u32 mask = mark->mask & IN_ALL_EVENTS;\n", re.M)
    target_call = re.compile(
        r'seq_printf\(m, "inotify wd:%x ino:%lx sdev:%x mask:%x ignored_mask:0 ",\n'
        r"[ \t]*inode_mark->wd, inode->i_ino, inode->i_sb->s_dev,\n"
        r"[ \t]*inotify_mark_user_mask\(mark\)\);"
    )
    if target_call.search(src) and not mask_decl.search(src):
        print(f"[=] {path}: already in SUSFS shape")
        return

    helper = (
        "static inline u32 inotify_mark_user_mask(struct fsnotify_mark *mark)\n"
        "{\n"
        "\treturn mark->mask & IN_ALL_EVENTS;\n"
        "}\n"
    )
    comment_re = re.compile(r"(if \(inode\) \{\n)[ \t]*/\*.*?\n[ \t]*\*/[ \t]*\n", re.S)
    call_re = re.compile(
        r'(?P<ind>[ \t]*)seq_printf\(m, "inotify wd:%x ino:%lx sdev:%x mask:%x ignored_mask:%x ",\n'
        r"(?P<cont>[ \t]*)inode_mark->wd, inode->i_ino, inode->i_sb->s_dev,\n"
        r"[ \t]*mask, mark->ignored_mask\);"
    )
    helper_decl = re.compile(
        r"^static inline u32 inotify_mark_user_mask\(struct fsnotify_mark \*mark\)$",
        re.M,
    )

    out = comment_re.sub(r"\1", src, count=1)
    out = mask_decl.sub("", out, count=1)
    out = call_re.sub(
        lambda m: (
            f'{m.group("ind")}seq_printf(m, "inotify wd:%x ino:%lx sdev:%x mask:%x ignored_mask:0 ",\n'
            f'{m.group("cont")}inode_mark->wd, inode->i_ino, inode->i_sb->s_dev,\n'
            f'{m.group("cont")}inotify_mark_user_mask(mark));'
        ),
        out,
        count=1,
    )
    if not helper_decl.search(out):
        out = fdinfo_decl.sub(lambda m: helper + "\n" + m.group(0), out, count=1)

    if not (target_call.search(out) and not mask_decl.search(out)):
        die(f"{path}: failed to reshape fdinfo.c for sublevel <= 117")
    path.write_text(out, encoding="utf-8")
    print(f"[+] {path}: reshaped inotify_fdinfo() for android12-5.10 <= 5.10.117")


def cmd_fake_sublevel(tree: pathlib.Path, sublevel: int) -> None:
    if sublevel <= 43:
        base_c = tree / "fs/proc/base.c"
        if base_c.exists():
            src = base_c.read_text(encoding="utf-8")
            out, n = re.subn(
                r"(int|size_t)\s+this_len\s*=\s*min_t\s*\(\s*\1\s*,",
                "size_t this_len = min_t(size_t,",
                src,
            )
            if n:
                base_c.write_text(out, encoding="utf-8")
                print(f"[+] fs/proc/base.c: normalized this_len type ({n} site(s))")
    if sublevel <= 117:
        fdinfo_c = tree / "fs/notify/fdinfo.c"
        if fdinfo_c.exists():
            reshape_fdinfo_c(fdinfo_c)
    if sublevel > 117:
        print(f"[=] sublevel {sublevel} > 117: no legacy 5.10 fake patches needed")


def cmd_restore_context(patch_path: pathlib.Path, tree: pathlib.Path) -> None:
    trace_inc_re = re.compile(r"^#include\s+(?P<inc><trace/hooks/[^>]+>)")
    any_inc_re = re.compile(r'^#include\s+(?P<inc>[<"][^>"]+[>"])')

    files: dict[str, list[str]] = {}
    cur: str | None = None
    hunk: list[str] = []
    in_first = False

    def flush() -> None:
        nonlocal hunk, in_first
        if cur is not None and in_first:
            incs = []
            for line in hunk:
                if line[:1] == " ":
                    m = any_inc_re.match(line[1:].strip())
                    if m:
                        incs.append(m.group("inc"))
            if incs:
                files[cur] = incs
        hunk = []
        in_first = False

    for line in patch_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith("diff --git "):
            flush()
            m = re.match(r"diff --git a/(\S+) b/", line)
            cur = m.group(1) if m else None
            continue
        if line.startswith("@@"):
            if in_first:
                flush()
                cur = None
                continue
            in_first = True
            continue
        if in_first:
            hunk.append(line)
    flush()

    restored = 0
    for rel, includes in files.items():
        if not any(trace_inc_re.match("#include " + inc) for inc in includes):
            continue
        target = tree / rel
        if not target.exists():
            continue
        lines = target.read_text(encoding="utf-8", errors="replace").splitlines(keepends=True)
        present = [ln.strip() for ln in lines]
        cursor = 0
        changed = False
        for inc in includes:
            want = f"#include {inc}"
            try:
                idx = present.index(want, cursor)
            except ValueError:
                idx = None
            if idx is not None:
                cursor = idx + 1
                continue
            if not trace_inc_re.match(want):
                continue
            lines.insert(cursor, want + "\n")
            present.insert(cursor, want)
            cursor += 1
            changed = True
            restored += 1

            header_rel = inc.strip("<>")
            header = tree / "include" / header_rel
            if not header.exists():
                header.parent.mkdir(parents=True, exist_ok=True)
                guard = "_SUSFS_CONTEXT_STUB_" + re.sub(r"\W", "_", header_rel).upper()
                header.write_text(
                    f"/* Context stub for SUSFS patch compatibility */\n"
                    f"#ifndef {guard}\n#define {guard}\n#endif\n",
                    encoding="utf-8",
                )
                print(f"[+] created stub header include/{header_rel}")
            print(f"[+] restored context {rel}: {want}")
        if changed:
            target.write_text("".join(lines), encoding="utf-8")

    if restored == 0:
        print("[=] patch include context already complete")


def cmd_fanotify_arity(tree: pathlib.Path) -> None:
    fdinfo = tree / "fs/notify/fdinfo.c"
    if not fdinfo.exists():
        return
    src = fdinfo.read_text(encoding="utf-8")
    wide_show = re.compile(
        r"static void show_fdinfo\(struct seq_file \*m, struct file \*f,\s*\n"
        r"\s*void \(\*show\)\(struct seq_file \*m,\s*\n"
        r"\s*struct fsnotify_mark \*mark,\s*\n"
        r"\s*struct file \*file\)\)"
    )
    fan_2arg = re.compile(
        r"static void fanotify_fdinfo\(struct seq_file \*m, struct fsnotify_mark \*mark\)"
    )
    fan_3arg = re.compile(
        r"static void fanotify_fdinfo\(struct seq_file \*m, struct fsnotify_mark \*mark,"
        r"\s*\n?\s*struct file \*file\)"
    )
    if not wide_show.search(src) or fan_3arg.search(src) or not fan_2arg.search(src):
        print("[=] fs/notify/fdinfo.c: fanotify_fdinfo() arity OK")
        return
    out = fan_2arg.sub(
        "static void fanotify_fdinfo(struct seq_file *m, struct fsnotify_mark *mark,\n"
        "\t\t\t     struct file *file)",
        src,
        count=1,
    )
    if not fan_3arg.search(out):
        die("failed to widen fanotify_fdinfo()")
    fdinfo.write_text(out, encoding="utf-8")
    print("[+] fs/notify/fdinfo.c: widened fanotify_fdinfo() to 3 arguments")


def cmd_vma_pad_fallback(tree: pathlib.Path) -> None:
    task_mmu = tree / "fs/proc/task_mmu.c"
    if not task_mmu.exists():
        return
    src = task_mmu.read_text(encoding="utf-8")
    if "VMA_PAD_START(" not in src:
        print("[=] fs/proc/task_mmu.c: no VMA_PAD_START reference")
        return
    if re.search(r"#include\s+<linux/pgsize_migration(_inline)?\.h>|define\s+VMA_PAD_START", src):
        print("[=] fs/proc/task_mmu.c: VMA_PAD_START already defined")
        return
    lines = src.splitlines(keepends=True)
    fallback = "#ifndef VMA_PAD_START\n#define VMA_PAD_START(vma) ((vma)->vm_end)\n#endif\n"
    lines.insert(1, fallback)
    task_mmu.write_text("".join(lines), encoding="utf-8")
    print("[+] fs/proc/task_mmu.c: added VMA_PAD_START fallback")


def cmd_statx_compat(patch_path: pathlib.Path, tree: pathlib.Path) -> None:
    """Adapt SUSFS fs/stat.c vfs_statx() hunk when kernel >= 5.10.276 backports
    `if (error) goto out_path;` between vfs_getattr() and stat->mnt_id.
    """
    stat_c = tree / "fs/stat.c"
    if not stat_c.exists() or not patch_path.exists():
        return
    stat_src = stat_c.read_text(encoding="utf-8")
    backport_pat = (
        "\terror = vfs_getattr(&path, stat, request_mask, flags);\n"
        "\tif (error)\n"
        "\t\tgoto out_path;\n"
        "\tstat->mnt_id = real_mount(path.mnt)->mnt_id;"
    )
    if backport_pat not in stat_src:
        print("[=] fs/stat.c: standard vfs_statx() context (no backport adjustment needed)")
        return

    patch_src = patch_path.read_text(encoding="utf-8")
    old_ctx = (
        " \terror = vfs_getattr(&path, stat, request_mask, flags);\n"
        "+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n"
    )
    new_ctx = (
        " \terror = vfs_getattr(&path, stat, request_mask, flags);\n"
        " \tif (error)\n"
        " \t\tgoto out_path;\n"
        "+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n"
    )
    if new_ctx in patch_src:
        print("[=] fs/stat.c patch hunk already adapted for 5.10.276+ vfs_statx()")
        return
    if old_ctx not in patch_src:
        print("[=] fs/stat.c patch hunk shape changed upstream; skipping statx-compat")
        return

    idx = patch_src.index(old_ctx)
    hdr_matches = list(re.finditer(r"^@@ -(\d+),(\d+) \+(\d+),(\d+) @@(.*)$", patch_src[:idx], re.M))
    if not hdr_matches:
        die("statx-compat: could not locate hunk header in SUSFS patch")
    m = hdr_matches[-1]
    a, b, c, d, tail = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4)), m.group(5)
    new_hdr = f"@@ -{a},{b + 2} +{c},{d + 2} @@{tail}"

    updated = (
        patch_src[:m.start()]
        + new_hdr
        + patch_src[m.end():idx]
        + new_ctx
        + patch_src[idx + len(old_ctx):]
    )
    patch_path.write_text(updated, encoding="utf-8")
    print("[+] adapted fs/stat.c SUSFS hunk for Linux 5.10.276+ vfs_statx() error check")


def cmd_hide_bbg_lsm(security_c: pathlib.Path) -> None:
    if not security_c.exists():
        die(f"{security_c}: not found")
    src = security_c.read_text(encoding="utf-8")
    marker = "/* nx709j: hide baseband_guard from /sys/kernel/security/lsm */"
    if marker in src:
        print("[=] security/security.c: baseband_guard already hidden from lsm_names")
        return

    anchor = (
        "static int lsm_append(const char *new, char **result)\n"
        "{\n"
        "\tchar *cp;\n"
    )
    replacement = (
        "static int lsm_append(const char *new, char **result)\n"
        "{\n"
        "\tchar *cp;\n"
        f"\n\t{marker}\n"
        "#ifdef CONFIG_BBG\n"
        "\tif (new && strcmp(new, \"baseband_guard\") == 0)\n"
        "\t\treturn 0;\n"
        "#endif\n"
    )
    if anchor not in src:
        die(f"{security_c}: could not locate lsm_append() anchor")
    security_c.write_text(src.replace(anchor, replacement, 1), encoding="utf-8")
    print("[+] security/security.c: hid 'baseband_guard' from /sys/kernel/security/lsm (hooks remain active)")


def cmd_hide_extra_symbols(kallsyms_c: pathlib.Path) -> None:
    if not kallsyms_c.exists():
        die(f"{kallsyms_c}: not found")
    src = kallsyms_c.read_text(encoding="utf-8")
    marker = "/* nx709j: hide ksu/susfs/nomount/bbg prefixes from /proc/kallsyms */"
    if marker in src:
        print("[=] scripts/kallsyms.c: extra symbol prefix filter already installed")
        return

    anchor = (
        "\tfor (p = ignored_symbols; *p; p++)\n"
        "\t\tif (!strcmp(name, *p))\n"
        "\t\t\treturn true;\n"
    )
    if anchor not in src:
        die(f"{kallsyms_c}: could not locate ignored_symbols loop in is_ignored_symbol()")

    injection = (
        f"\t{marker}\n"
        "\t{\n"
        "\t\tstatic const char * const nx709j_hidden_prefixes[] = {\n"
        "\t\t\t\"ksu_\",\n"
        "\t\t\t\"susfs_\",\n"
        "\t\t\t\"nomount\",\n"
        "\t\t\t\"nm_\",\n"
        "\t\t\t\"bbg_\",\n"
        "\t\t\t\"baseband_guard\",\n"
        "\t\t\t\"bb_file_permission\",\n"
        "\t\t\t\"bb_inode_setattr\",\n"
        "\t\t\t\"bb_file_ioctl\",\n"
        "\t\t\t\"bb_bprm_set_creds\",\n"
        "\t\t\t\"bb_cred_transfer\",\n"
        "\t\t\t\"bb_cred_prepare\",\n"
        "\t\t\t\"is_allowed_partition_dev_resolve\",\n"
        "\t\t\tNULL\n"
        "\t\t};\n"
        "\t\tfor (p = nx709j_hidden_prefixes; *p; p++)\n"
        "\t\t\tif (!strncmp(name, *p, strlen(*p)))\n"
        "\t\t\t\treturn true;\n"
        "\t}\n\n"
        + anchor
    )
    kallsyms_c.write_text(src.replace(anchor, injection, 1), encoding="utf-8")
    print("[+] scripts/kallsyms.c: installed ksu_/susfs_/nomount/nm_/bbg_/baseband_guard kallsyms filter")


def main() -> int:
    if len(sys.argv) < 3:
        die("missing subcommand; see module docstring")
    cmd = sys.argv[1]
    if cmd == "guard-priority-helpers":
        cmd_guard_priority_helpers(pathlib.Path(sys.argv[2]))
    elif cmd == "log-rl-fallback":
        default_off = "--default-off" in sys.argv[3:]
        cmd_log_rl_fallback(pathlib.Path(sys.argv[2]), default_off)
    elif cmd == "idmap-compat":
        cmd_idmap_compat(pathlib.Path(sys.argv[2]))
    elif cmd == "fake-sublevel":
        if len(sys.argv) != 4:
            die("usage: susfs_compat.py fake-sublevel <tree> <sublevel>")
        cmd_fake_sublevel(pathlib.Path(sys.argv[2]), int(sys.argv[3]))
    elif cmd == "restore-context":
        if len(sys.argv) != 4:
            die("usage: susfs_compat.py restore-context <patch> <tree>")
        cmd_restore_context(pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]))
    elif cmd == "statx-compat":
        if len(sys.argv) != 4:
            die("usage: susfs_compat.py statx-compat <patch> <tree>")
        cmd_statx_compat(pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]))
    elif cmd == "fanotify-arity":
        cmd_fanotify_arity(pathlib.Path(sys.argv[2]))
    elif cmd == "vma-pad-fallback":
        cmd_vma_pad_fallback(pathlib.Path(sys.argv[2]))
    elif cmd == "hide-bbg-lsm":
        cmd_hide_bbg_lsm(pathlib.Path(sys.argv[2]))
    elif cmd == "hide-extra-symbols":
        cmd_hide_extra_symbols(pathlib.Path(sys.argv[2]))
    else:
        die(f"unknown subcommand: {cmd}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
