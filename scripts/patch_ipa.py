#!/usr/bin/env python3
"""
K.K Automated IPA Dylib Injector & Packager
Injects KK.dylib (@rpath/KK.dylib) into a decrypted KakaoTalk .ipa,
preserves entitlements and re-signs with ldid (when available on macOS/Linux),
and outputs a ready-to-install sideload / TrollStore .ipa.
"""

import argparse
import os
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
FAT_MAGIC_64 = 0xCAFEBABF
FAT_CIGAM_64 = 0xBFBAFECA

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_RPATH = 0x8000001C
LC_ENCRYPTION_INFO_64 = 0x2C


def inject_load_dylib_slice(buf: bytearray, slice_off: int, slice_size: int, install_name: str, weak: bool = False) -> bool:
    magic = struct.unpack_from("<I", buf, slice_off)[0]
    if magic != MH_MAGIC_64:
        return False

    _, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from(
        "<IIIIIIII", buf, slice_off
    )

    off = slice_off + 32
    min_sect_off = slice_size
    existing_dylibs = set()
    rpaths = set()

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, off)
        if cmd == LC_SEGMENT_64:
            segname = bytes(buf[off + 8 : off + 24]).split(b"\x00", 1)[0].decode("latin1")
            nsects = struct.unpack_from("<I", buf, off + 64)[0]
            for s in range(nsects):
                s_off = off + 72 + s * 80
                sect_size = struct.unpack_from("<Q", buf, s_off + 40)[0]
                sect_fileoff = struct.unpack_from("<I", buf, s_off + 48)[0]
                if segname == "__TEXT" and sect_fileoff > 0 and sect_size > 0:
                    if sect_fileoff < min_sect_off:
                        min_sect_off = sect_fileoff
        elif cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            str_off = struct.unpack_from("<I", buf, off + 8)[0]
            raw = bytes(buf[off + str_off : off + cmdsize]).split(b"\x00", 1)[0].decode("utf-8", "replace")
            existing_dylibs.add(raw)
        elif cmd == LC_RPATH:
            str_off = struct.unpack_from("<I", buf, off + 8)[0]
            raw = bytes(buf[off + str_off : off + cmdsize]).split(b"\x00", 1)[0].decode("utf-8", "replace")
            rpaths.add(raw)
        elif cmd == LC_ENCRYPTION_INFO_64:
            cryptid = struct.unpack_from("<I", buf, off + 16)[0]
            if cryptid != 0:
                raise RuntimeError(
                    f"Target binary is still FairPlay-encrypted (cryptid={cryptid}). Provide a decrypted IPA."
                )
        off += cmdsize

    if install_name in existing_dylibs:
        print(f"[patch_ipa] Load command '{install_name}' already present in slice @ 0x{slice_off:x}.")
        return True

    extra_cmds = bytearray()
    added_ncmds = 0

    # Ensure @executable_path/Frameworks rpath exists if @rpath/ is used
    if install_name.startswith("@rpath/") and "@executable_path/Frameworks" not in rpaths:
        rpath_bytes = b"@executable_path/Frameworks\x00"
        rpath_cmdsize = (12 + len(rpath_bytes) + 7) & ~7
        rpath_cmd = bytearray(rpath_cmdsize)
        struct.pack_into("<III", rpath_cmd, 0, LC_RPATH, rpath_cmdsize, 12)
        rpath_cmd[12 : 12 + len(rpath_bytes)] = rpath_bytes
        extra_cmds.extend(rpath_cmd)
        added_ncmds += 1

    name_bytes = install_name.encode("utf-8") + b"\x00"
    dylib_cmdsize = (24 + len(name_bytes) + 7) & ~7
    dylib_cmd = bytearray(dylib_cmdsize)
    cmd_type = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
    struct.pack_into(
        "<IIIIII",
        dylib_cmd,
        0,
        cmd_type,
        dylib_cmdsize,
        24,          # name offset
        2,           # timestamp
        0x00010000,  # current_version 1.0.0
        0x00010000,  # compatibility_version 1.0.0
    )
    dylib_cmd[24 : 24 + len(name_bytes)] = name_bytes
    extra_cmds.extend(dylib_cmd)
    added_ncmds += 1

    insert_rel = 32 + sizeofcmds
    if insert_rel + len(extra_cmds) > min_sect_off:
        raise RuntimeError(
            f"Insufficient Mach-O header padding: need {len(extra_cmds)} bytes, available {min_sect_off - insert_rel} bytes."
        )

    insert_abs = slice_off + insert_rel
    buf[insert_abs : insert_abs + len(extra_cmds)] = extra_cmds
    struct.pack_into("<II", buf, slice_off + 16, ncmds + added_ncmds, sizeofcmds + len(extra_cmds))
    print(
        f"[patch_ipa] Injected '{install_name}' into Mach-O 64-bit slice @ 0x{slice_off:x} "
        f"(ncmds: {ncmds} -> {ncmds + added_ncmds}, sizeofcmds: {sizeofcmds} -> {sizeofcmds + len(extra_cmds)})."
    )
    return True


def inject_load_dylib_file(macho_path: str, install_name: str = "@rpath/KK.dylib", weak: bool = False) -> None:
    with open(macho_path, "rb") as f:
        buf = bytearray(f.read())

    if len(buf) < 32:
        raise RuntimeError(f"File too small to be a Mach-O binary: {macho_path}")

    magic_be = struct.unpack_from(">I", buf, 0)[0]
    magic_le = struct.unpack_from("<I", buf, 0)[0]

    patched_any = False
    if magic_le == MH_MAGIC_64:
        patched_any = inject_load_dylib_slice(buf, 0, len(buf), install_name, weak=weak)
    elif magic_be in (FAT_MAGIC, FAT_MAGIC_64) or magic_le in (FAT_CIGAM, FAT_CIGAM_64):
        is_64 = magic_be == FAT_MAGIC_64 or magic_le == FAT_CIGAM_64
        nfat_arch = struct.unpack_from(">I", buf, 4)[0]
        cur = 8
        for _ in range(nfat_arch):
            if is_64:
                _, _, arch_off, arch_size, _ = struct.unpack_from(">IIQQI", buf, cur)
                cur += 32
            else:
                _, _, arch_off, arch_size, _ = struct.unpack_from(">IIIII", buf, cur)
                cur += 20
            if inject_load_dylib_slice(buf, arch_off, arch_size, install_name, weak=weak):
                patched_any = True
    else:
        raise RuntimeError(f"Unsupported Mach-O magic 0x{magic_le:08x} in {macho_path}")

    if not patched_any:
        raise RuntimeError(f"No 64-bit Mach-O slices were patched in {macho_path}")

    with open(macho_path, "wb") as f:
        f.write(buf)


def zip_payload_preserving_modes(payload_parent_dir: str, output_ipa: str) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(output_ipa)), exist_ok=True)
    with zipfile.ZipFile(output_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        payload_root = os.path.join(payload_parent_dir, "Payload")
        for dirpath, dirnames, filenames in os.walk(payload_root):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, payload_parent_dir).replace("\\", "/")
            # Write directory entry
            dir_info = zipfile.ZipInfo(rel_dir.rstrip("/") + "/")
            dir_info.external_attr = (0o40755 << 16) | 0x10
            zf.writestr(dir_info, b"")

            for fn in filenames:
                full_path = os.path.join(dirpath, fn)
                rel_path = os.path.relpath(full_path, payload_parent_dir).replace("\\", "/")
                st = os.lstat(full_path)
                if stat.S_ISLNK(st.st_mode):
                    link_target = os.readlink(full_path)
                    zi = zipfile.ZipInfo(rel_path)
                    zi.create_system = 3  # Unix
                    zi.external_attr = (0o120777 << 16)
                    zf.writestr(zi, link_target.encode("utf-8"))
                else:
                    zi = zipfile.ZipInfo.from_file(full_path, rel_path)
                    zi.create_system = 3  # Unix
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    mode = stat.S_IMODE(st.st_mode) or 0o644
                    zi.external_attr = ((0o100000 | mode) << 16)
                    with open(full_path, "rb") as rf:
                        zf.writestr(zi, rf.read())


def patch_ipa(
    input_ipa: str,
    dylib_path: str,
    output_ipa: str,
    remove_extensions: bool = False,
    custom_app_name: str = "",
    custom_bundle_id: str = "",
    weak: bool = False,
) -> str:
    if not os.path.isfile(input_ipa):
        raise FileNotFoundError(f"Input IPA not found: {input_ipa}")
    if not os.path.isfile(dylib_path):
        raise FileNotFoundError(f"Dylib not found: {dylib_path}")

    with tempfile.TemporaryDirectory(prefix="kk_ipa_") as tmp_dir:
        extract_dir = os.path.join(tmp_dir, "work")
        os.makedirs(extract_dir, exist_ok=True)

        print(f"[patch_ipa] Extracting {input_ipa} ...")
        ditto_bin = shutil.which("ditto")
        bsdtar_bin = shutil.which("bsdtar")
        if sys.platform == "darwin" and ditto_bin:
            # Apple's native ditto handles symlinks & permissions without macOS /usr/bin/unzip symlink errors
            subprocess.run([ditto_bin, "-x", "-k", os.path.abspath(input_ipa), extract_dir], check=True)
        elif bsdtar_bin and os.name != "nt":
            subprocess.run([bsdtar_bin, "-xf", os.path.abspath(input_ipa), "-C", extract_dir], check=True)
        else:
            with zipfile.ZipFile(input_ipa, "r") as zf:
                for info in zf.infolist():
                    target_path = os.path.join(extract_dir, info.filename)
                    mode = (info.external_attr >> 16) & 0xFFFF
                    if info.is_dir():
                        os.makedirs(target_path, exist_ok=True)
                    elif stat.S_ISLNK(mode):
                        os.makedirs(os.path.dirname(target_path), exist_ok=True)
                        link_dest = zf.read(info.filename).decode("utf-8")
                        if hasattr(os, "symlink"):
                            try:
                                os.symlink(link_dest, target_path)
                                continue
                            except OSError:
                                pass
                        with open(target_path, "wb") as lf:
                            lf.write(link_dest.encode("utf-8"))
                    else:
                        os.makedirs(os.path.dirname(target_path), exist_ok=True)
                        with zf.open(info, "r") as src, open(target_path, "wb") as dst:
                            shutil.copyfileobj(src, dst)
                        if mode:
                            try:
                                os.chmod(target_path, mode & 0o7777)
                            except OSError:
                                pass

        payload_dir = os.path.join(extract_dir, "Payload")
        apps = [d for d in os.listdir(payload_dir) if d.endswith(".app")]
        if not apps:
            raise RuntimeError("Invalid IPA: no Payload/*.app directory found.")
        app_dir = os.path.join(payload_dir, apps[0])

        info_plist_path = os.path.join(app_dir, "Info.plist")
        with open(info_plist_path, "rb") as pf:
            plist = plistlib.load(pf)

        orig_bundle_id = plist.get("CFBundleIdentifier", "com.iwilab.KakaoTalk")
        exec_name = plist.get("CFBundleExecutable", "KakaoTalk")
        app_version = plist.get("CFBundleShortVersionString", "unknown")
        app_exec_path = os.path.join(app_dir, exec_name)
        if not os.path.isfile(app_exec_path):
            raise RuntimeError(f"Main executable not found: {app_exec_path}")

        plist_changed = False
        if custom_app_name:
            plist["CFBundleDisplayName"] = custom_app_name
            plist["CFBundleName"] = custom_app_name
            plist_changed = True
        if custom_bundle_id:
            plist["CFBundleIdentifier"] = custom_bundle_id
            plist_changed = True
        if "UISupportedDevices" in plist:
            del plist["UISupportedDevices"]
            plist_changed = True
        if plist_changed:
            with open(info_plist_path, "wb") as pf:
                plistlib.dump(plist, pf, fmt=plistlib.FMT_BINARY)

        # Always remove Watch/ companion apps: WatchKit apps cannot be sideloaded on personal/SideStore/BariStore
        # certificates and trigger 'InvalidCompanionAppBundleIdentifier' during installation.
        for watch_sub in ("Watch", "WatchKit", "com.apple.WatchPlaceholder"):
            watch_path = os.path.join(app_dir, watch_sub)
            if os.path.isdir(watch_path):
                shutil.rmtree(watch_path)
                print(f"[patch_ipa] Removed {watch_sub}/ to prevent InvalidCompanionAppBundleIdentifier sideload errors.")

        if remove_extensions:
            for sub in ("PlugIns", "Extensions", "AppClips"):
                sub_path = os.path.join(app_dir, sub)
                if os.path.isdir(sub_path):
                    shutil.rmtree(sub_path)
                    print(f"[patch_ipa] Removed {sub}/ for free Apple ID sideload compatibility.")
        elif custom_bundle_id and custom_bundle_id != orig_bundle_id:
            # Keep extension bundle IDs aligned with custom_bundle_id if PlugIns/ are retained
            plugins_dir = os.path.join(app_dir, "PlugIns")
            if os.path.isdir(plugins_dir):
                for entry in os.listdir(plugins_dir):
                    ext_plist_path = os.path.join(plugins_dir, entry, "Info.plist")
                    if os.path.isfile(ext_plist_path):
                        with open(ext_plist_path, "rb") as epf:
                            epl = plistlib.load(epf)
                        ebid = epl.get("CFBundleIdentifier", "")
                        if ebid.startswith(orig_bundle_id + "."):
                            epl["CFBundleIdentifier"] = custom_bundle_id + ebid[len(orig_bundle_id) :]
                            with open(ext_plist_path, "wb") as epf:
                                plistlib.dump(epl, epf, fmt=plistlib.FMT_BINARY)

        # Extract entitlements BEFORE patching Mach-O bytes, then inject LC_LOAD_DYLIB & sign
        frameworks_dir = os.path.join(app_dir, "Frameworks")
        os.makedirs(frameworks_dir, exist_ok=True)
        dylib_name = os.path.basename(dylib_path)
        dylib_dest = os.path.join(frameworks_dir, dylib_name)
        shutil.copy2(dylib_path, dylib_dest)

        for exe in (app_exec_path, dylib_dest):
            try:
                os.chmod(exe, 0o755)
            except OSError:
                pass

        ent_cache = os.path.join(tmp_dir, "orig_ent.xml")
        ldid_bin = shutil.which("ldid")
        if ldid_bin:
            res = subprocess.run([ldid_bin, "-e", app_exec_path], capture_output=True)
            if res.returncode == 0 and res.stdout.strip():
                with open(ent_cache, "wb") as ef:
                    ef.write(res.stdout)

        install_name = f"@rpath/{dylib_name}"
        inject_load_dylib_file(app_exec_path, install_name=install_name, weak=weak)

        # Remove stale App Store bundle seal (_CodeSignature) since main binary & Frameworks/ changed
        codesig_dir = os.path.join(app_dir, "_CodeSignature")
        if os.path.isdir(codesig_dir):
            shutil.rmtree(codesig_dir)

        if ldid_bin:
            subprocess.run([ldid_bin, "-S", dylib_dest], check=True)
            if os.path.isfile(ent_cache):
                subprocess.run([ldid_bin, f"-S{ent_cache}", app_exec_path], check=True)
                print("[patch_ipa] Re-signed KK.dylib and main executable (preserved entitlements) via ldid.")
            else:
                subprocess.run([ldid_bin, "-S", app_exec_path], check=True)
                print("[patch_ipa] Re-signed KK.dylib and main executable via ldid.")

        otool_bin = shutil.which("otool")
        if otool_bin and sys.platform == "darwin":
            otool_out = subprocess.check_output([otool_bin, "-L", app_exec_path], text=True)
            if install_name not in otool_out:
                raise RuntimeError(f"otool verification failed: '{install_name}' not found in {app_exec_path}")
            print(f"[patch_ipa] Verified '{install_name}' load command via otool -L.")

        if not output_ipa:
            output_ipa = os.path.join("dist", f"KakaoTalk_v{app_version}_KK.ipa")

        print(f"[patch_ipa] Packaging patched IPA -> {output_ipa} ...")
        # Prefer system 'zip -qry' on macOS/Linux for fastest native symlink handling, fallback to Python zip
        zip_bin = shutil.which("zip")
        if zip_bin and os.name != "nt":
            abs_out = os.path.abspath(output_ipa)
            os.makedirs(os.path.dirname(abs_out), exist_ok=True)
            if os.path.exists(abs_out):
                os.remove(abs_out)
            subprocess.run([zip_bin, "-qry", abs_out, "Payload"], cwd=extract_dir, check=True)
        else:
            zip_payload_preserving_modes(extract_dir, output_ipa)

        size_mb = os.path.getsize(output_ipa) / (1024 * 1024)
        print(f"[patch_ipa] Done! Created {output_ipa} ({size_mb:.1f} MiB)")
        return output_ipa


def main() -> None:
    parser = argparse.ArgumentParser(description="Inject KK.dylib into decrypted KakaoTalk IPA.")
    parser.add_argument("--ipa", required=True, help="Path to decrypted base KakaoTalk .ipa")
    parser.add_argument("--dylib", required=True, help="Path to built KK.dylib")
    parser.add_argument("--output", default="", help="Output path for patched .ipa")
    parser.add_argument(
        "--remove-extensions",
        action="store_true",
        help="Remove PlugIns/ and Watch/ extensions (useful for free Apple ID 3-App-ID sideload limit)",
    )
    parser.add_argument("--app-name", default="", help="Optional custom CFBundleDisplayName")
    parser.add_argument("--bundle-id", default="", help="Optional custom CFBundleIdentifier")
    parser.add_argument("--weak", action="store_true", help="Use LC_LOAD_WEAK_DYLIB instead of LC_LOAD_DYLIB")
    args = parser.parse_args()

    patch_ipa(
        input_ipa=args.ipa,
        dylib_path=args.dylib,
        output_ipa=args.output,
        remove_extensions=args.remove_extensions,
        custom_app_name=args.app_name,
        custom_bundle_id=args.bundle_id,
        weak=args.weak,
    )


if __name__ == "__main__":
    main()
