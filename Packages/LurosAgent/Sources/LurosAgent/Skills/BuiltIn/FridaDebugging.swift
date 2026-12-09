extension BuiltInSkills {
    static let fridaDebugging = SkillDocument(
        name: "luros-frida-debugging",
        description: "On-device Frida debugging and frida-python installation for jailbroken iOS: check prerequisites, install the iOS-retargeted frida Python binding matching the installed frida-server version, and attach safely under roothide, rootless and Frida 17.",
        body: #"""
        # On-device Frida debugging

        Attach to an iOS app directly from this device through the local
        `frida-server` (`127.0.0.1:27042`) and bootstrap `python3`. This skill
        installs only the `frida` Python binding; missing system packages are
        installed by the user in their package manager.

        ## Rules

        - Never store a resolved `.jbroot-…` path; derive paths from `/usr/…`,
          `$TMPDIR` or Python at run time (luros-bootstrap-paths).
        - Never run `apt`, `dpkg` or `sudo` to install or remove packages.
        - Spell every shell variable in a recursive `rm` as `${name:?}`.
        - Ask the user for explicit go-ahead before the `root: true` step that
          copies files into the system `dist-packages` directory outside the
          project.

        ## 1. Check prerequisites

        Run as mobile (`/usr/sbin` is not on the default `PATH`, so call
        `/usr/sbin/frida-server` by full path):

        ```sh
        test -x /usr/sbin/frida-server && /usr/sbin/frida-server --version || echo "MISSING: Frida"
        icli proc list | grep -i frida-server || echo "WARN: frida-server not running"
        which python3 && python3 --version || echo "MISSING: python3"
        which ldid || echo "MISSING: ldid"
        python3 -c "import frida; print('frida', frida.__version__, frida.__file__)" 2>&1 || true
        ```

        - When a system package is missing, stop and ask the user to install it
          in their package manager (Sileo or Irisin) from the repositories
          below, without recommending or specifying a version:
          - **Frida** (tell the user to install **Frida**, not `frida-server`;
            package id `re.frida.server`): `https://build.frida.re` or
            `https://huayuarc.github.io`.
          - **python3** / **ldid**: on roothide
            `https://roothide.github.io/procursus` (suite
            `iphoneos-arm64e/1900`, component `main`); on rootless
            `https://apt.procurs.us/` (suite `1900`, component `main`).
        - When `import frida` succeeds and its version matches
          `/usr/sbin/frida-server --version`, skip to section 3.

        ## 2. Install frida-python

        PyPI publishes no iOS wheel for `frida`, and the roothide sandbox
        blocks `mmap()` of native extensions from mobile-writable locations
        (`~/.local`, `$TMPDIR`, project directories). Fetch the
        `macosx_11_0_arm64` wheel matching `/usr/sbin/frida-server --version`,
        retarget its Mach-O to iOS, sign it with `ldid -S`, and place it in the
        bootstrap's root-owned system `dist-packages` directory (already on
        `sys.path`, so `import frida` works without modifying `sys.path`).

        ### 2.1 Stage and sign (mobile)

        Read this skill's file `frida_ios_stage.py` (`luros_skill_read` with
        `file: "frida_ios_stage.py"`), write it to
        `${TMPDIR:?}/frida_ios_stage.py`, and run it as mobile (writes only to
        `$TMPDIR` and `~/.local`):

        ```sh
        python3 "${TMPDIR:?}/frida_ios_stage.py" --target "${TMPDIR:?}/frida-stage"
        ```

        Pass `--index-url <mirror>` if PyPI is unreachable. The script reads
        `/usr/sbin/frida-server --version`, bootstraps `pip` via
        `ensurepip --user` and installs `typing_extensions` when needed on
        Python < 3.11, retargets `LC_BUILD_VERSION` to iOS 12.0, strips
        `/Versions/[A-Z]/` from framework paths, rewrites `AppKit` to weak
        `UIKit`, marks `AppKit` imports and `_NSZeroRect` as weak, and signs
        `_frida.abi3.so` with `ldid -S`.

        ### 2.2 Install into system dist-packages (root, explicit consent required)

        Resolve the target directory on `sys.path`:

        ```sh
        python3 -c "import os,sys; print(next(p for p in sys.path if p.startswith(('/usr/local/lib/','/usr/lib/')) and 'dist-packages' in p and os.path.isdir(p)))"
        ```

        Tell the user the exact destination path and whether an existing
        `frida` installation there will be replaced. Only after explicit
        consent, run with `root: true`:

        ```sh
        set -eu
        S="${TMPDIR:?}/frida-stage"
        D=$(python3 -c "import os,sys; print(next(p for p in sys.path if p.startswith(('/usr/local/lib/','/usr/lib/')) and 'dist-packages' in p and os.path.isdir(p)))")
        test -d "$S/frida" && test -d "${D:?}"
        rm -rf "${D:?}/frida" "${D:?}"/frida-*.dist-info
        cp -R "$S/frida" "$D/frida"
        cp -R "$S"/frida-*.dist-info "$D/"
        chown -R root:wheel "$D/frida" "$D"/frida-*.dist-info
        chmod -R go-w "$D/frida" "$D"/frida-*.dist-info
        ```

        Clean up temporary staging files as mobile:

        ```sh
        rm -rf "${TMPDIR:?}/frida-stage" "${TMPDIR:?}/frida_ios_stage.py"
        ```

        ### 2.3 Verify (mobile)

        ```sh
        python3 -c "import frida; d=frida.get_device_manager().add_remote_device('127.0.0.1:27042'); print(frida.__version__, frida.__file__, 'procs:', len(d.enumerate_processes()))"
        ```

        ## 3. Attach and debug

        - **Keep the target in the foreground**: a suspended background app
          causes `attach` to time out (`frida.TransportError: timeout was
          reached`). Launch with `icli app launch <bundle-id>` and verify with
          `icli app frontmost`; if multiple focal apps cause `app did not
          become frontmost`, return to the Home Screen first.
        - **Resolve PID by bundle ID**: read `pid` from `icli app running` by
          `bundle_id` rather than matching executable basenames, which can
          collide across apps.
        - **Frida 17 runtime changes**:
          - The `ObjC` and `Swift` bridges are no longer bundled in the core
            runtime; referencing `ObjC` at top level throws before
            `rpc.exports` is assigned (`RPCException: unable to find method`).
            Load `frida-objc-bridge` explicitly when ObjC reflection is needed.
          - `Module.getExportByName` was removed; use
            `Module.getGlobalExportByName` or `Module.findGlobalExportByName`.
        - **Mach port guard crashes**: if `attach` succeeds but calling
          `NativeFunction`, `Interceptor` or memory reads closes the session
          (`frida.TransportError: the connection is closed`), inspect the
          target crash report (`luros_crash_list` / `luros_crash_read`) for
          `EXC_GUARD` (`GUARD_TYPE_MACH_PORT`) in
          `thread_swap_exception_ports`.
        - **Keep scripts temporary**: run debug scripts from `$TMPDIR` rather
          than writing into the project repository; call `session.detach()` and
          verify the target process remains alive.

        Minimal connectivity probe:

        ```python
        import json, subprocess, frida

        bundle_id = "<bundle-id>"
        apps = json.loads(subprocess.check_output(["icli", "app", "running"]))["apps"]
        pid = next(a["pid"] for a in apps if a["bundle_id"] == bundle_id)

        dev = frida.get_device_manager().add_remote_device("127.0.0.1:27042")
        session = dev.attach(pid)
        script = session.create_script("""
        var addr = Module.getGlobalExportByName('getpid');
        var fn = new NativeFunction(addr, 'int', []);
        var hits = 0;
        var listener = Interceptor.attach(addr, { onEnter: function () { hits++; } });
        var r = fn();
        listener.detach();
        rpc.exports = {
          probe: function () {
            return {
              pid: r,
              hits: hits,
              main: Process.mainModule.name,
              magic: Process.mainModule.base.readU32().toString(16),
              modules: Process.enumerateModules().length
            };
          }
        };
        """)
        script.load()
        print(script.exports_sync.probe())
        session.detach()
        ```
        """#,
        files: ["frida_ios_stage.py": fridaIOSStageScript]
    )

    static let fridaIOSStageScript = #"""
    #!/usr/bin/env python3
    """Download matching macOS arm64 frida wheel, retarget Mach-O to iOS, sign with ldid, stage into --target."""
    import argparse, glob, os, re, shutil, struct, subprocess, sys, tempfile, zipfile

    UIKIT = b"/System/Library/Frameworks/UIKit.framework/UIKit"
    WEAK_NAMES = {"_NSZeroRect"}
    DYLIB_CMDS = {0xC, 0x20, 0x8000001F, 0x80000018, 0x80000023}
    LC_BUILD_VERSION = 0x32
    LC_DYLD_INFO, LC_DYLD_INFO_ONLY = 0x22, 0x80000022
    LC_DYLD_CHAINED_FIXUPS = 0x80000034
    LC_LOAD_WEAK_DYLIB = 0x80000018


    def uleb(b, i):
        r = s = 0
        while True:
            x = b[i]; i += 1
            r |= (x & 0x7F) << s; s += 7
            if not x & 0x80:
                return r, i


    def weaken(b, off, size, ordinals, names):
        i, end, ordinal, sym, symname, hits = off, off + size, 0, None, None, set()
        while i < end:
            op, imm, here = b[i] & 0xF0, b[i] & 0x0F, i
            i += 1
            if op == 0x10: ordinal = imm
            elif op == 0x20: ordinal, i = uleb(b, i)
            elif op == 0x30: ordinal = -1
            elif op == 0x40:
                sym = here; j = i
                while b[j]: j += 1
                symname = bytes(b[i:j]).decode()
                i = j + 1
            elif op == 0x60:
                while b[i] & 0x80: i += 1
                i += 1
            elif op in (0x70, 0x80): _, i = uleb(b, i)
            elif op in (0x90, 0xA0, 0xB0, 0xC0):
                if sym is not None and (ordinal in ordinals or symname in names):
                    hits.add(sym)
                if op == 0xA0: _, i = uleb(b, i)
                elif op == 0xC0: _, i = uleb(b, i); _, i = uleb(b, i)
            elif op == 0xD0:
                if imm == 0: _, i = uleb(b, i)
            elif op in (0x00, 0x50): pass
            else: raise SystemExit("unknown bind opcode 0x%02x at %d" % (op, here))
        for p in hits:
            b[p] |= 1
        return sorted(hits)


    def write_dylib(b, o, size, cmd, path):
        raw = path + b"\0"
        if 24 + len(raw) > size:
            raise SystemExit("no room for " + path.decode())
        struct.pack_into("<I", b, o, cmd)
        b[o + 24:o + size] = raw.ljust(size - 24, b"\0")


    def patch_macho(b):
        magic, cpu = struct.unpack_from("<Ii", b, 0)
        if magic != 0xFEEDFACF or cpu != 0x0100000C:
            raise SystemExit("expected a thin arm64 Mach-O")
        cmds, off = [], 32
        for _ in range(struct.unpack_from("<I", b, 16)[0]):
            cmd, size = struct.unpack_from("<II", b, off)
            cmds.append((cmd, off, size)); off += size
        ordinal, weak_ords, info, log = 0, set(), None, []
        for cmd, o, size in cmds:
            if cmd == LC_BUILD_VERSION:
                struct.pack_into("<II", b, o + 8, 2, 0x000C0000)
                log.append("platform -> iOS 12.0")
            elif cmd in DYLIB_CMDS:
                ordinal += 1
                name = bytes(b[o + 24:o + size]).split(b"\0")[0].decode()
                if "/AppKit.framework/" in name:
                    weak_ords.add(ordinal)
                    write_dylib(b, o, size, LC_LOAD_WEAK_DYLIB, UIKIT)
                    log.append("%s -> UIKit (weak, ordinal %d)" % (name, ordinal))
                else:
                    new = re.sub(r"(\.framework)/Versions/[A-Za-z]/", r"\1/", name)
                    if new != name:
                        write_dylib(b, o, size, cmd, new.encode())
                        log.append("%s -> %s" % (name, new))
            elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY):
                info = o
            elif cmd == LC_DYLD_CHAINED_FIXUPS:
                raise SystemExit("wheel uses chained fixups; update patch_macho")
        if info is not None:
            bo, bs, _, _, lo, ls = struct.unpack_from("<IIIIII", b, info + 16)
            hits = weaken(b, bo, bs, weak_ords, WEAK_NAMES) + weaken(b, lo, ls, weak_ords, WEAK_NAMES)
            log.append("weak imports: %d symbols" % len(hits))
        return log


    def server_version():
        for p in (shutil.which("frida-server"), "/usr/sbin/frida-server"):
            if p and os.path.exists(p):
                return subprocess.check_output([p, "--version"], text=True).strip()
        raise SystemExit("frida-server not found; pass --version")


    def ensure_pip_and_deps(index_url):
        pip = [sys.executable, "-m", "pip"]
        if subprocess.call(pip + ["--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL):
            subprocess.check_call([sys.executable, "-m", "ensurepip", "--user"])
        if sys.version_info < (3, 11):
            try:
                import typing_extensions  # noqa: F401
            except ImportError:
                cmd = pip + ["install", "--user", "typing_extensions"]
                if index_url: cmd += ["-i", index_url]
                subprocess.check_call(cmd)


    def download_wheel(version, index_url):
        out = tempfile.mkdtemp(prefix="frida-wheel-")
        v = sys.version_info
        cmd = [sys.executable, "-m", "pip", "download", "frida==" + version, "--no-deps",
               "--only-binary=:all:", "--platform", "macosx_11_0_arm64",
               "--python-version", "%d%d" % (v.major, v.minor),
               "--implementation", "cp", "--abi", "abi3", "-d", out]
        if index_url: cmd += ["-i", index_url]
        subprocess.check_call(cmd)
        return out, glob.glob(os.path.join(out, "frida-*.whl"))[0]


    def main():
        ap = argparse.ArgumentParser()
        ap.add_argument("--version", help="default: /usr/sbin/frida-server --version")
        ap.add_argument("--index-url", help="optional PyPI mirror URL")
        ap.add_argument("--target", required=True)
        a = ap.parse_args()
        ensure_pip_and_deps(a.index_url)
        ver = a.version or server_version()
        dl_dir, whl = download_wheel(ver, a.index_url)
        try:
            target = os.path.abspath(a.target)
            if os.path.isdir(target): shutil.rmtree(target)
            os.makedirs(target, exist_ok=True)
            zipfile.ZipFile(whl).extractall(target)
            so = os.path.join(target, "frida", "_frida.abi3.so")
            b = bytearray(open(so, "rb").read())
            for line in patch_macho(b): print("patch:", line)
            open(so, "wb").write(b)
            os.chmod(so, 0o755)
            subprocess.check_call(["ldid", "-S", so])
            print("staged ok:", target, "version:", ver)
        finally:
            shutil.rmtree(dl_dir, ignore_errors=True)


    if __name__ == "__main__":
        main()
    """#
}
