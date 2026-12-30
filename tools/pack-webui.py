#!/usr/bin/env python3
"""把 WASM 工作台目录打成 rawfile/webui.zip（确定性、无多余目录条目）。

用法：
    python3 tools/pack-webui.py <src-dir> <out-zip>

src-dir 通常是 work/build/web，内含：
    full.html  wasm_exec.js  motty-full.wasm  motty-full.wasm.gz  motty-full.wasm.br  lockup-dark.png
zip 内**根目录即这些文件**（宿主解包后 `${webDir}/full.html` 必须存在）。

确定性：固定时间戳/顺序，便于对同一输入产出稳定哈希。
"""
import os
import sys
import zipfile

FIXED_TIME = (2020, 1, 1, 0, 0, 0)


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    src, out = sys.argv[1], sys.argv[2]
    if not os.path.isdir(src):
        print(f"源目录不存在：{src}", file=sys.stderr)
        return 1
    if not os.path.isfile(os.path.join(src, "full.html")):
        print(f"警告：{src}/full.html 不存在（宿主解包会判失败）", file=sys.stderr)

    files = []
    for root, _dirs, names in os.walk(src):
        for n in names:
            p = os.path.join(root, n)
            files.append((p, os.path.relpath(p, src).replace(os.sep, "/")))
    files.sort(key=lambda x: x[1])

    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for p, rel in files:
            zi = zipfile.ZipInfo(rel, date_time=FIXED_TIME)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = 0o644 << 16
            with open(p, "rb") as fh:
                zf.writestr(zi, fh.read())
    print(f"已写入 {out}（{len(files)} 个条目）")


if __name__ == "__main__":
    sys.exit(main())
