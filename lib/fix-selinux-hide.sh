#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# fix-selinux-hide.sh -- KernelSU selinux_hide compatibility fixes for the
# MTK OKI trees (builtin / in-tree integration).
#
# Applied after "添加KernelSU" in the build workflows. Idempotent and
# defensive: every hunk checks its anchor first and is skipped when the
# KernelSU tree does not match (other KSU branches).
#
# Fixes:
#   1. patch_ro_slot: write read-only slots through fixmap instead of vmap
#      (vmap fails with -EFAULT on this kernel: 39-bit VA + KASLR + MTK MKP)
#   2. module_param: keep them only for MODULE builds so built-in kernels no
#      longer expose /sys/module/kernelsu
#   3. selinux_hide: stop patching transaction_ops->write directly (double
#      filtering); answer through write_op[SEL_CONTEXT]/[SEL_ACCESS] from a
#      pre-KSU policy copy instead
#   4. sepol_answer: tclass == 0 must return the stock default avd, not -EINVAL
#
# Usage: fix-selinux-hide.sh <kernel_workspace>
set -u

WS="${1:-kernel_workspace}"
KSU="$WS/KernelSU"
[ -d "$KSU/kernel" ] || KSU="$WS/common/drivers/kernelsu"
if [ ! -d "$KSU/kernel" ]; then
    echo "[-] fix-selinux-hide: KernelSU tree not found, skip"
    exit 0
fi

echo "[+] fix-selinux-hide: patching $KSU"

python3 - "$KSU" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])

bakasu = root / "kernel/feature/selinux_hide/selinux_hide_auto.c"
official = False
if bakasu.is_file():
    try:
        bt = bakasu.read_text(encoding="utf-8", errors="ignore")
        official = ("security_compute_av_user_with_policy" in bt or
                    "ksu_security_compute_av_user" in bt)
    except Exception:
        official = False
changed = []

# ---------------------------------------------------------------- 1. fixmap
vmp = root / "kernel/hook/vmap_patch.h"
if vmp.is_file():
    s = vmp.read_text(encoding="utf-8", errors="ignore")
    if "ksu_phys_from_virt" not in s and "patch_ro_slot_vmap" in s:
        if "#include <asm/fixmap.h>" not in s:
            s = s.replace(
                "#define __KSU_H_VMAP_PATCH\n",
                "#define __KSU_H_VMAP_PATCH\n"
                "#include <linux/mm.h>\n"
                "#include <linux/smp.h>\n"
                "#include <asm/fixmap.h>\n"
                "#include <asm/cacheflush.h>\n",
                1,
            )
        start = s.find("nodiscard static int patch_ro_slot_vmap(")
        if start != -1:
            brace = s.find("{", start)
            depth = 0
            i = brace
            while i < len(s):
                if s[i] == "{":
                    depth += 1
                elif s[i] == "}":
                    depth -= 1
                    if depth == 0:
                        break
                i += 1
            new = '''static unsigned long ksu_phys_from_virt(unsigned long addr)
{
\tstruct mm_struct *mm = &init_mm;
\tpgd_t *pgd;
\tp4d_t *p4d;
\tpud_t *pud;
\tpmd_t *pmd;
\tpte_t *pte;

\tpgd = pgd_offset(mm, addr);
\tif (pgd_none(*pgd) || pgd_bad(*pgd))
\t\treturn 0;
\tp4d = p4d_offset(pgd, addr);
\tif (p4d_none(*p4d) || p4d_bad(*p4d))
\t\treturn 0;
#if defined(p4d_leaf)
\tif (p4d_leaf(*p4d))
\t\treturn __p4d_to_phys(*p4d) + (addr & ~P4D_MASK);
#endif
\tpud = pud_offset(p4d, addr);
\tif (pud_none(*pud) || pud_bad(*pud))
\t\treturn 0;
#if defined(pud_leaf)
\tif (pud_leaf(*pud))
\t\treturn __pud_to_phys(*pud) + (addr & ~PUD_MASK);
#endif
\tpmd = pmd_offset(pud, addr);
#if defined(pmd_leaf)
\tif (pmd_leaf(*pmd))
\t\treturn __pmd_to_phys(*pmd) + (addr & ~PMD_MASK);
#endif
\tif (pmd_none(*pmd) || pmd_bad(*pmd))
\t\treturn 0;
\tpte = pte_offset_kernel(pmd, addr);
\tif (!pte || !pte_present(*pte))
\t\treturn 0;
\treturn __pte_to_phys(*pte) + (addr & ~PAGE_MASK);
}

nodiscard static int patch_ro_slot_vmap(uintptr_t slot_ptr, uintptr_t new_ptr)
{
\tunsigned long phys;
\tvoid *map;
\tint ret;

\tif (!slot_ptr || !new_ptr)
\t\treturn -EINVAL;

\tphys = ksu_phys_from_virt((unsigned long)slot_ptr);
\tif (!phys)
\t\treturn -ENOENT;

\tmap = set_fixmap_offset(FIX_TEXT_POKE0, phys);
\tret = (int)copy_to_kernel_nofault(map, &new_ptr, sizeof(uintptr_t));
\tclear_fixmap(FIX_TEXT_POKE0);
\tif (!ret) {
\t\tdcache_clean_inval_poc((unsigned long)slot_ptr,
\t\t\t\t       (unsigned long)slot_ptr + sizeof(uintptr_t));
\t\tkick_all_cpus_sync();
\t\tif (*(volatile uintptr_t *)slot_ptr != new_ptr)
\t\t\tret = -EFAULT;
\t}
\treturn ret;
}'''
            s = s[:start] + new + s[i + 1:]
            vmp.write_text(s, encoding="utf-8")
            changed.append("fixmap patch_ro_slot")

# ------------------------------- 7. keep DWARF for gendwarfksyms (6.12+)
cf = root / "kernel/kbuild-config/cflags.mk"
if cf.is_file():
    s = cf.read_text(encoding="utf-8", errors="ignore")
    if "-g0 -fno-unwind-tables" in s:
        s = s.replace("-g0 -fno-unwind-tables", "-g -fno-unwind-tables", 1)
        cf.write_text(s, encoding="utf-8")
        changed.append("cflags.mk keep DWARF")
# --------------------------------- 6. util.h avc_has_perm guard for 6.12+
uh = root / "kernel/include/util.h"
if uh.is_file():
    s = uh.read_text(encoding="utf-8", errors="ignore")
    guard = ("#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0) && "
             "defined(KSU_COMPAT_HAS_SELINUX_STATE)\n"
             "#undef KSU_COMPAT_HAS_SELINUX_STATE\n"
             "#endif\n")
    if "avc_has_perm() carried a struct selinux_state" in s and "KERNEL_VERSION(6, 12, 0) && defined(KSU_COMPAT_HAS_SELINUX_STATE)" not in s:
        marker = "#if defined(KSU_COMPAT_HAS_SELINUX_STATE)\n#define ksu_avc_has_perm_compat"
        s = s.replace(marker, guard + marker, 1)
        uh.write_text(s, encoding="utf-8")
        changed.append("util.h 6.12 avc guard")
# ------------------------------------------------- 2. module_param hiding
param_files = {
    "kernel/policy/feature.c",
    "kernel/core/module.c",
    "kernel/preinit/preinit.c",
    "kernel/feature/module_blacklist.c",
    "kernel/extension/extension.c",
    "kernel/manager/apk_sign.c",
}
n_params = 0
for rel in param_files:
    p = root / rel
    if not p.is_file():
        continue
    lines = p.read_text(encoding="utf-8", errors="ignore").split("\n")
    if any("#ifdef MODULE" in l for l in lines):
        continue
    out, i = [], 0
    while i < len(lines):
        ln = lines[i]
        if ln.strip().startswith("module_param"):
            j = i - 1
            ops_start = None
            while j >= 0 and i - j <= 60:
                if "struct kernel_param_ops" in lines[j]:
                    k = j
                    while k < i and "};" not in lines[k]:
                        k += 1
                    if k < i:
                        ops_start = j
                    break
                j -= 1
            blk = ops_start if ops_start is not None else i
            out.append("#ifdef MODULE")
            out.extend(lines[blk:i + 1])
            out.append("#endif")
            n_params += 1
            i += 1
            continue
        out.append(ln)
        i += 1
    p.write_text("\n".join(out), encoding="utf-8")
if n_params:
    changed.append(f"module_param x{n_params}")

# ------------------------------------------- 3. stop double transaction hook
sh = root / "kernel/feature/selinux_hide.c"
if sh.is_file():
    s = sh.read_text(encoding="utf-8", errors="ignore")
    orig = s
    s = s.replace(
        """\tint ret = patch_ro_slot((uintptr_t)&fops->write,
\t\t\t\t(uintptr_t)ksu_sel_write_validatetrans);""",
        """\tint ret = 0;
\t(void)ksu_sel_write_validatetrans; /* answered via write_op */""",
    )
    s = s.replace(
        """\tint ret = patch_ro_slot((uintptr_t)&fops->write, (uintptr_t)ksu_selinux_transaction_write);""",
        """\tint ret = 0;
\t(void)ksu_selinux_transaction_write; /* answered via write_op */""",
    )
    if s != orig:
        sh.write_text(s, encoding="utf-8")
        changed.append("selinux_hide: no fops hook")

# --------------------------------------------- 4. backup-policy answering
ans = root / "kernel/feature/sepol_answer.c"
unity = root / "kernel/core/unity.h"
if official and not unity.is_file():
    print("[+] fix-selinux-hide: BakaSU official write_op answering detected, no selinux patch needed")
if not official and unity.is_file() and not ans.is_file():
    ans.write_text('''// SPDX-License-Identifier: GPL-2.0-only
/* Answer selinuxfs /context and /access from the pre-KSU policy copy.
 * Ported from upstream KernelSU kernel/feature/selinux_hide.c. */
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/sched.h>
#include "ss/context.h"
#include "ss/policydb.h"
#include "ss/sidtab.h"
#include "ss/services.h"

extern struct selinux_policy *backup_sepolicy;

enum { KSU_SEL_CONTEXT = 5, KSU_SEL_ACCESS = 6 };
typedef ssize_t (*ksu_write_op_fn)(struct file *, char *, size_t);

static ksu_write_op_fn *ksu_write_op;
static ksu_write_op_fn ksu_orig_ctx, ksu_orig_acc;
static int (*stc_fn)(struct policydb *, struct sidtab *, const char *, struct context *, u32);
static int (*cts_fn)(struct policydb *, struct context *, char **, u32 *);
static void (*cav_fn)(struct policydb *, struct context *, struct context *, u16,
\t\t      struct av_decision *, struct extended_perms *);

static bool ksu_ans_app(void)
{
\treturn backup_sepolicy && backup_sepolicy->sidtab && current_uid().val >= 10000;
}

static __nocfi ssize_t ksu_ans_context(struct file *file, char *buf, size_t size)
{
\tchar *tmp, *canon = NULL;
\tstruct context ctx;
\tu32 len = 0;
\tint rc;

\tif (!ksu_ans_app() || !stc_fn || !cts_fn)
\t\treturn ksu_orig_ctx(file, buf, size);
\tif (!size || size > PAGE_SIZE - 64)
\t\treturn -EINVAL;

\ttmp = kmemdup_nul(buf, size, GFP_KERNEL);
\tif (!tmp)
\t\treturn -ENOMEM;
\tcontext_init(&ctx);
\trc = stc_fn(&backup_sepolicy->policydb, backup_sepolicy->sidtab, tmp, &ctx, SECSID_NULL);
\tkfree(tmp);
\tif (rc) { context_destroy(&ctx); return rc; }
\trc = cts_fn(&backup_sepolicy->policydb, &ctx, &canon, &len);
\tcontext_destroy(&ctx);
\tif (rc) return rc;
\trc = -ERANGE;
\tif (len <= PAGE_SIZE - 64) { memcpy(buf, canon, len); rc = len; }
\tkfree(canon);
\treturn rc;
}

static __nocfi ssize_t ksu_ans_access(struct file *file, char *buf, size_t size)
{
\tchar *scon = NULL, *tcon = NULL;
\tstruct context sctx, tctx;
\tstruct av_decision avd;
\tu16 tclass;
\tssize_t rc;

\tif (!ksu_ans_app() || !stc_fn || !cav_fn)
\t\treturn ksu_orig_acc(file, buf, size);

\tscon = kzalloc(size + 1, GFP_KERNEL);
\ttcon = kzalloc(size + 1, GFP_KERNEL);
\tif (!scon || !tcon) { rc = -ENOMEM; goto out; }
\trc = -EINVAL;
\tif (sscanf(buf, "%s %s %hu", scon, tcon, &tclass) != 3)
\t\tgoto out;

\tcontext_init(&sctx);
\tcontext_init(&tctx);
\trc = stc_fn(&backup_sepolicy->policydb, backup_sepolicy->sidtab, scon, &sctx, SECSID_NULL);
\tif (rc) goto out_ctx;
\trc = stc_fn(&backup_sepolicy->policydb, backup_sepolicy->sidtab, tcon, &tctx, SECSID_NULL);
\tif (rc) goto out_ctx;

\t/* tclass == 0 must return the stock default avd, not -EINVAL */
\tmemset(&avd, 0, sizeof(avd));
\tavd.auditdeny = 0xffffffff;
\tif (tclass)
\t\tcav_fn(&backup_sepolicy->policydb, &sctx, &tctx, tclass, &avd, NULL);
\tavd.seqno = 1;
\trc = scnprintf(buf, PAGE_SIZE - 64, "%x %x %x %x %u %x",
\t\t       avd.allowed, 0xffffffff, avd.auditallow, avd.auditdeny,
\t\t       avd.seqno, avd.flags);
out_ctx:
\tcontext_destroy(&sctx);
\tcontext_destroy(&tctx);
out:
\tkfree(scon); kfree(tcon);
\treturn rc;
}

void ksu_sepol_answer_init(void)
{
\tif (!backup_sepolicy) { pr_warn("sepol_answer: no backup policy\\n"); return; }
\tksu_write_op = (ksu_write_op_fn *)kallsyms_lookup_retry("write_op");
\tstc_fn = (void *)kallsyms_lookup_retry("string_to_context_struct");
\tcts_fn = (void *)kallsyms_lookup_retry("context_struct_to_string");
\tcav_fn = (void *)kallsyms_lookup_retry("context_struct_compute_av");
\tif (!ksu_write_op || !stc_fn || !cts_fn || !cav_fn) {
\t\tpr_warn("sepol_answer: missing syms\\n");
\t\treturn;
\t}
\tksu_orig_ctx = ksu_write_op[KSU_SEL_CONTEXT];
\tksu_orig_acc = ksu_write_op[KSU_SEL_ACCESS];
\tif (patch_ro_slot((uintptr_t)&ksu_write_op[KSU_SEL_CONTEXT], (uintptr_t)ksu_ans_context))
\t\tpr_err("sepol_answer: ctx poke failed\\n");
\telse if (patch_ro_slot((uintptr_t)&ksu_write_op[KSU_SEL_ACCESS], (uintptr_t)ksu_ans_access))
\t\tpr_err("sepol_answer: acc poke failed\\n");
\telse
\t\tpr_info("sepol_answer: installed (ctx=%px acc=%px)\\n", ksu_orig_ctx, ksu_orig_acc);
}
''', encoding="utf-8")
    changed.append("sepol_answer.c")

if unity.is_file():
    s = unity.read_text(encoding="utf-8", errors="ignore")
    if "feature/sepol_answer.c" not in s and 'feature/selinux_hide.c' in s:
        s = s.replace('#include "feature/selinux_hide.c"',
                      '#include "feature/selinux_hide.c"\n#include "feature/sepol_answer.c"', 1)
        unity.write_text(s, encoding="utf-8")
        changed.append("unity.h include")

rules = root / "kernel/selinux/rules.c"
if rules.is_file() and not official:
    s = rules.read_text(encoding="utf-8", errors="ignore")
    orig = s
    if "struct selinux_policy *backup_sepolicy;" not in s:
        s = "struct selinux_policy *backup_sepolicy;\nvoid ksu_sepol_answer_init(void);\n\n" + s
    if "backup_sepolicy = ksu_dup_sepolicy" not in s:
        old = ("\told_pol = rcu_dereference_protected(selinux_state.policy, "
               "lockdep_is_held(&selinux_state.policy_mutex));\n\tpol = ksu_dup_sepolicy(old_pol);")
        new = ("\told_pol = rcu_dereference_protected(selinux_state.policy, "
               "lockdep_is_held(&selinux_state.policy_mutex));\n"
               "\tif (!backup_sepolicy) {\n"
               "\t\tbackup_sepolicy = ksu_dup_sepolicy(old_pol);\n"
               "\t\tif (IS_ERR(backup_sepolicy)) {\n"
               "\t\t\tbackup_sepolicy = NULL;\n"
               "\t\t} else {\n"
               "\t\t\tbackup_sepolicy->sidtab = kzalloc(sizeof(*backup_sepolicy->sidtab), GFP_KERNEL);\n"
               "\t\t\tif (!backup_sepolicy->sidtab ||\n"
               "\t\t\t    policydb_load_isids(&backup_sepolicy->policydb, backup_sepolicy->sidtab)) {\n"
               "\t\t\t\tksu_destroy_sepolicy(backup_sepolicy);\n"
               "\t\t\t\tbackup_sepolicy = NULL;\n"
               "\t\t\t} else {\n"
               "\t\t\t\tpr_info(\"sepol_answer: backup policy ready\\n\");\n"
               "\t\t\t}\n"
               "\t\t}\n"
               "\t}\n"
               "\tpol = ksu_dup_sepolicy(old_pol);")
        if old in s:
            s = s.replace(old, new, 1)
    if "ksu_sepol_answer_init();" not in s:
        idx = s.find("void apply_kernelsu_rules(void)")
        if idx != -1:
            b = s.find("{", idx)
            d, j = 0, b
            while j < len(s):
                if s[j] == "{":
                    d += 1
                elif s[j] == "}":
                    d -= 1
                    if d == 0:
                        break
                j += 1
            s = s[:j] + "\tksu_sepol_answer_init();\n" + s[j:]
    if s != orig:
        rules.write_text(s, encoding="utf-8")
        changed.append("rules.c backup policy")

print("[+] fix-selinux-hide applied:", ", ".join(changed) if changed else "nothing to do")
PY


# --------------------------- 8. SUSFS task_mmu warning cleanup
TM="$KSU/../common/fs/proc/task_mmu.c"
[ -f "$TM" ] || TM="$KSU/../../fs/proc/task_mmu.c"
if [ -f "$TM" ]; then
python3 - "$TM" <<'PYEOF'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
lines = p.read_text(errors="ignore").split("\n")

def block_end(start_idx):
    i = start_idx
    while i < len(lines) and "{" not in lines[i]:
        i += 1
    depth = 0
    j = i
    while j < len(lines):
        depth += lines[j].count("{") - lines[j].count("}")
        if depth == 0 and j > i:
            return j
        j += 1
    return None

out, i, removed = [], 0, 0
while i < len(lines):
    ln = lines[i]
    if ln.startswith("static void show_vma_header_prefix_fake("):
        e = block_end(i)
        if e is not None:
            removed += 1; i = e + 1; continue
    if ln.strip() == "else" and i + 1 < len(lines) and "dentry = file->f_path.dentry;" in lines[i + 1]:
        k = i + 1
        while k < len(lines) and not lines[k].strip().startswith("if (dentry)"):
            k += 1
        if k < len(lines):
            e = block_end(k)
            if e is not None:
                removed += 1; i = e + 1; continue
    if ln.strip() == "struct dentry *dentry;" or ln.strip() == "bypass:":
        removed += 1; i += 1; continue
    out.append(ln); i += 1
if removed:
    p.write_text("\n".join(out))
    print("[+] fix-selinux-hide: task_mmu warnings cleaned (%d blocks)" % removed)
PYEOF
fi

echo "[+] fix-selinux-hide: done"
