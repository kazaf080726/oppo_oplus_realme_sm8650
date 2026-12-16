#!/usr/bin/env bash
# fix-rejects.sh <kernel_workspace> <resolved_output>
# 修复 SUSFS 补丁在旧分支上必然失败的那处 hunk（fs/proc/task_mmu.c 的 smaps_rollup Case 4）：
# 源码形态若为"单行 if 无花括号"，按 SUSFS 语义就地改成带 SUS_MAP 守卫的等价代码；
# 若目标处已有等价守卫则直接判定已解决。解决的 .rej 删除并记录到 resolved_output。
set -uo pipefail
KW="$1"; RES="${2:-/tmp/.resolved_rej}"
: > "$RES"
mapfile -t rejs < <(find "$KW/common" -name '*.rej' -not -path '*/out/*' 2>/dev/null)
for rej in "${rejs[@]}"; do
  tgt="${rej%.rej}"
  case "$tgt" in
    */fs/proc/task_mmu.c)
      if python3 - "$tgt" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p, encoding='utf-8', errors='ignore').read()
if 'bypass_orig_flow' in s and re.search(r'/\* Case 4 above \*/[\s\S]{0,300}?SUSFS_IS_INODE_SUS_MAP', s):
    print('already-guarded'); sys.exit(0)
# 形态A：单行 if 无花括号
pat = re.compile(r'(\n[ \t]*/\* Case 4 above \*/\n)([ \t]*)if \(vma->vm_end > last_vma_end\)\n([ \t]*)smap_gather_stats\(vma, &mss, last_vma_end\);\n')
m = pat.search(s)
if m:
    ind = m.group(2)
    body = (f"{ind}if (vma->vm_end > last_vma_end) {{\n"
            f"{ind}#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
            f"{ind}\tif (!vma->vm_file || !(SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file))))\n"
            f"{ind}\t\tsmap_gather_stats(vma, &mss, last_vma_end);\n"
            f"{ind}#else\n"
            f"{ind}\tsmap_gather_stats(vma, &mss, last_vma_end);\n"
            f"{ind}#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
            f"{ind}}}\n")
    open(p, 'w', encoding='utf-8', errors='ignore').write(s[:m.start(2)] + body + s[m.end():])
    print('fixed-braceless'); sys.exit(0)
# 形态B：带花括号但未加守卫
pat2 = re.compile(r'(\n[ \t]*/\* Case 4 above \*/\n)([ \t]*)if \(vma->vm_end > last_vma_end\) \{\n([ \t]*)smap_gather_stats\(vma, &mss, last_vma_end\);\n([ \t]*)last_vma_end = vma->vm_end;\n([ \t]*)\}\n')
m = pat2.search(s)
if m:
    ind = m.group(2)
    body = (f"{ind}if (vma->vm_end > last_vma_end) {{\n"
            f"{ind}#ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
            f"{ind}\tif (!vma->vm_file || !(SUSFS_IS_INODE_SUS_MAP(file_inode(vma->vm_file)))) {{\n"
            f"{ind}\t\tsmap_gather_stats(vma, &mss, last_vma_end);\n"
            f"{ind}\t\tlast_vma_end = vma->vm_end;\n"
            f"{ind}\t}}\n"
            f"{ind}#else\n"
            f"{ind}\tsmap_gather_stats(vma, &mss, last_vma_end);\n"
            f"{ind}\tlast_vma_end = vma->vm_end;\n"
            f"{ind}#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MAP\n"
            f"{ind}}}\n")
    open(p, 'w', encoding='utf-8', errors='ignore').write(s[:m.start(2)] + body + s[m.end():])
    print('fixed-braced'); sys.exit(0)
print('unresolved'); sys.exit(1)
PY
      then
        echo "$tgt" >> "$RES"
        rm -f "$rej"
        echo "[fix-rej] 已解决 $(basename "$tgt")（等价补丁已落地，删除 rej）"
      else
        echo "[fix-rej] 未解决 $(basename "$rej")，保留待人工处理"
      fi
      ;;
    *) : ;;
  esac
done

# 附加：6.12 系源码分支已内置 zstd 新版 GCC 判断，002-zstd.patch 的第 3 个 hunk 必然冗余
for rej in $(find "$KW/common" -path '*/lib/zstd/common/portability_macros.h.rej' 2>/dev/null); do
  tgt="${rej%.rej}"
  if grep -q '(__GNUC__ >= 11)' "$tgt" 2>/dev/null; then
    echo "$tgt" >> "$RES"
    rm -f "$rej"
    echo "[fix-rej] 已解决 lib/zstd/common/portability_macros.h（源码已是新版本，删除冗余 rej）"
  else
    echo "[fix-rej] 未解决 lib/zstd/common/portability_macros.h"
  fi
done

# 6.12 系：001-lz4 补丁里"删除 lz4armv8 Makefile/include"的反向 hunk 在源码已处于目标状态时会失败 → 直接判定已解决
for rej in $(find "$KW/common" -path '*/fs/f2fs/Makefile.rej' 2>/dev/null); do
  tgt="${rej%.rej}"
  if ! grep -q 'lz4armv8' "$tgt" 2>/dev/null; then
    echo "$tgt" >> "$RES"; rm -f "$rej"
    echo "[fix-rej] 已解决 fs/f2fs/Makefile（目标状态已达成：无 lz4armv8 行）"
  fi
done
for rej in $(find "$KW/common" -path '*/fs/f2fs/compress.c.rej' 2>/dev/null); do
  tgt="${rej%.rej}"
  if ! grep -q 'lz4armv8/lz4accel.h' "$tgt" 2>/dev/null; then
    echo "$tgt" >> "$RES"; rm -f "$rej"
    echo "[fix-rej] 已解决 fs/f2fs/compress.c（目标状态已达成：无 lz4armv8 include）"
  fi
done

# 通用兜底：rej 里所有"新增行"若已全部存在于目标文件 → 该补丁视为已应用（源码已内置），删 rej
for rej in $(find "$KW/common" -name '*.rej' -not -path '*/out/*' 2>/dev/null); do
  tgt="${rej%.rej}"
  [ -f "$tgt" ] || continue
  added=$(grep -E '^\+' "$rej" 2>/dev/null | grep -v '^+++' | sed 's/^+//' | sed 's/[[:space:]]*$//' | grep -v '^$' | grep -vE '^[{}();]+$' || true)
  [ -z "$added" ] && continue
  missing=0
  while IFS= read -r ln; do
    [ -z "$ln" ] && continue
    grep -qxF -- "$ln" "$tgt" 2>/dev/null || { missing=1; break; }
  done <<< "$added"
  if [ "$missing" -eq 0 ]; then
    echo "$tgt" >> "$RES"
    rm -f "$rej"
    echo "[fix-rej] 通用判定：$(basename "$tgt") 的新增内容已全部存在（源码已内置），删除 rej"
  fi
done

sort -u "$RES" -o "$RES" 2>/dev/null || true
echo "[fix-rej] resolved=$(wc -l < "$RES" 2>/dev/null || echo 0)"
