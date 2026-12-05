#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
#
# fix-susfs-6.12.sh -- repair the SUSFS gki patch for kernel 6.12.69
#
# The upstream 50_add_susfs_in_gki-android16-6.12.patch contains a hunk that is
# meant to hide sus_map entries from /proc/<pid>/smaps. On 6.12.69 that hunk
# applies with fuzz into __show_smap(), which has no `vma` in scope:
#
#     fs/proc/task_mmu.c:1360: error: use of undeclared identifier 'vma'
#
# The check belongs in show_smap(), which does have `vma`. This script moves it
# there. Idempotent: does nothing when the tree is already repaired or when the
# misplaced block is absent (other kernel versions).
#
# Usage: fix-susfs-6.12.sh <kernel workspace dir, the one holding common/>
set -u

WS="${1:-kernel_workspace}"
TM="$WS/common/fs/proc/task_mmu.c"
[ -f "$TM" ] || TM="$WS/fs/proc/task_mmu.c"
if [ ! -f "$TM" ]; then
    echo "[-] fix-susfs-6.12: task_mmu.c not found, skip"
    exit 0
fi

python3 - "$TM" <<'PY'
import pathlib
import sys

p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8", errors="ignore")
orig = s

BAD = """#ifdef CONFIG_KSU_SUSFS_SUS_MAP
\tif (vma->vm_file) {
\t\tif (SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))
\t\t\treturn 0;
\t}
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP
"""

if BAD in s:
    s = s.replace(BAD, "", 1)

GOOD = """#ifdef CONFIG_KSU_SUSFS_SUS_MAP
\tif (vma->vm_file && SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))
\t\treturn 0;
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP
"""

anchor = """static int show_smap(struct seq_file *m, void *v)
{
\tstruct vm_area_struct *vma = v;
"""
if anchor in s and GOOD not in s:
    s = s.replace(anchor, anchor + "\n" + GOOD, 1)

if s != orig:
    p.write_text(s, encoding="utf-8")
    print("[+] fix-susfs-6.12: task_mmu.c repaired")
else:
    print("[+] fix-susfs-6.12: nothing to do")
PY

echo "[+] fix-susfs-6.12: done"
