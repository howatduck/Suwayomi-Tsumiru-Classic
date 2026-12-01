#!/usr/bin/env python3
"""Classic post-patch transplant step.

Takes the release APK produced by `flutter build`, transplants the
apktool-rebuilt AndroidManifest.xml + classes*.dex (which carry the
patched LocalizationPlugin smali and the poc.App application class),
injects libpocshim.so, and patches libflutter.so where the ABI needs
it (arm64 + x86_64: clear the LIBC_N version requirement on the four
symbols __fwrite_chk, __write_chk, getifaddrs, freeifaddrs and add a
DT_NEEDED entry for libpocshim.so).

Usage: transplant.py SRC_APK DEC_APK OUT_RAW MODE
MODE: arm64 | arm | universal
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
SHIMS = {
    "lib/arm64-v8a/libpocshim.so": os.path.join(HERE, "shims", "libpocshim-arm64.so"),
    "lib/armeabi-v7a/libpocshim.so": os.path.join(HERE, "shims", "libpocshim-arm.so"),
    "lib/x86_64/libpocshim.so": os.path.join(HERE, "shims", "libpocshim-x86_64.so"),
}
# ABIs whose libflutter.so carries the LIBC_N symbol references.
PATCH_FLUTTER = {
    "arm64": ["lib/arm64-v8a/libflutter.so"],
    "arm": [],
    "universal": ["lib/arm64-v8a/libflutter.so", "lib/x86_64/libflutter.so"],
}
SHIM_ENTRIES = {
    "arm64": ["lib/arm64-v8a/libpocshim.so"],
    "arm": ["lib/armeabi-v7a/libpocshim.so"],
    "universal": list(SHIMS.keys()),
}
SYMBOLS = ("__fwrite_chk", "__write_chk", "getifaddrs", "freeifaddrs")


def patch_flutter(data):
    patchelf = shutil.which("patchelf")
    assert patchelf, "patchelf not found in PATH"
    p_in, p_out = "/tmp/lfu_in.so", "/tmp/lfu_out.so"
    with open(p_in, "wb") as f:
        f.write(data)
    out = subprocess.run(["readelf", "-W", "-S", p_in],
                         capture_output=True, text=True).stdout
    m = re.search(r"\.gnu\.version\s+VERSYM\s+[0-9a-fx]+\s+([0-9a-f]+)", out)
    assert m, "versym section not found"
    ver_off = int(m.group(1), 16)
    out = subprocess.run(["readelf", "-W", "--dyn-syms", p_in],
                         capture_output=True, text=True).stdout
    idxs = []
    for line in out.splitlines():
        mm = re.match(r"\s*(\d+):.*\b(" + "|".join(SYMBOLS) + r")@", line)
        if mm:
            idxs.append(int(mm.group(1)))
    assert len(idxs) == 4, f"expected 4 LIBC_N symbols, got {idxs}"
    buf = bytearray(data)
    for i in idxs:  # VER_NDX_GLOBAL == 1: drop the version requirement
        struct.pack_into("<H", buf, ver_off + i * 2, 1)
    with open(p_out, "wb") as f:
        f.write(buf)
    subprocess.run([patchelf, "--add-needed", "libpocshim.so", p_out],
                   check=True)
    with open(p_out, "rb") as f:
        return f.read()


def main():
    src, dec_path, out_raw, mode = sys.argv[1:5]
    assert mode in PATCH_FLUTTER, mode
    dec = zipfile.ZipFile(dec_path)
    replace = {n: dec.read(n) for n in dec.namelist()
               if n == "AndroidManifest.xml"
               or re.fullmatch(r"classes\d*\.dex", n)}
    print("transplant entries:", sorted(replace))
    zin = zipfile.ZipFile(src)
    zout = zipfile.ZipFile(out_raw, "w")
    for item in zin.infolist():
        n = item.filename
        if n.startswith("META-INF/") and n.endswith((".RSA", ".DSA", ".SF", ".MF")):
            continue
        if n in replace:
            zout.writestr(n, replace[n], zipfile.ZIP_DEFLATED)
        elif n in PATCH_FLUTTER[mode]:
            zout.writestr(n, patch_flutter(zin.read(n)), zipfile.ZIP_STORED)
            print("patched flutter:", n)
        else:
            zout.writestr(item, zin.read(n))
    for entry in SHIM_ENTRIES[mode]:
        with open(SHIMS[entry], "rb") as f:
            zout.writestr(entry, f.read(), zipfile.ZIP_STORED)
        print("added shim:", entry)
    zout.close()
    print("wrote", out_raw, os.path.getsize(out_raw))


if __name__ == "__main__":
    main()
