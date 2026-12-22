#!/usr/bin/env python3
"""
Bundles non-system Homebrew/local dynamic libraries into SlimShot.app/Contents/Frameworks,
rewrites all Mach-O install names & load commands to @executable_path/../Frameworks/<dylib>,
removes build-machine LC_RPATH entries, and verifies zero external Homebrew/usr-local links remain.
"""
import os
import shutil
import subprocess
import sys


def is_system_lib(path: str) -> bool:
    return path.startswith("/System/") or path.startswith("/usr/lib/")


def otool_deps(binary: str) -> list[str]:
    out = subprocess.check_output(["/usr/bin/otool", "-L", binary], text=True)
    lines = out.splitlines()[1:]
    deps = []
    for line in lines:
        s = line.strip()
        if not s:
            continue
        dep = s.split(" (compatibility version ", 1)[0].strip()
        deps.append(dep)
    return deps


def otool_rpaths(binary: str) -> list[str]:
    out = subprocess.check_output(["/usr/bin/otool", "-l", binary], text=True)
    lines = out.splitlines()
    rpaths = []
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 6, len(lines))):
                if "path " in lines[j]:
                    rp = lines[j].strip().split("path ", 1)[1].split(" (offset", 1)[0].strip()
                    rpaths.append(rp)
                    break
    return rpaths


def resolve_dep(dep: str, loader_dir: str, search_dirs: list[str]) -> str:
    if dep.startswith("@loader_path/"):
        cand = os.path.normpath(os.path.join(loader_dir, dep[len("@loader_path/"):]))
        if os.path.exists(cand):
            return os.path.realpath(cand)
    if dep.startswith("@rpath/"):
        name = dep[len("@rpath/"):]
        for d in [loader_dir] + search_dirs:
            cand = os.path.join(d, name)
            if os.path.exists(cand):
                return os.path.realpath(cand)
    if os.path.exists(dep):
        return os.path.realpath(dep)
    raise FileNotFoundError(f"Cannot resolve library dependency: {dep} (from {loader_dir})")


def main() -> int:
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} /path/to/SlimShot.app [extra_lib_dir ...]", file=sys.stderr)
        return 1

    app_dir = os.path.abspath(sys.argv[1])
    search_dirs = sys.argv[2:]
    main_bin = os.path.join(app_dir, "Contents", "MacOS", "SlimShot")
    fw_dir = os.path.join(app_dir, "Contents", "Frameworks")
    os.makedirs(fw_dir, exist_ok=True)

    # Map canonical realpath -> bundled basename
    real_to_base: dict[str, str] = {}
    # Map binary path in bundle -> original directory for @loader_path resolution
    target_orig_dir: dict[str, str] = {main_bin: os.path.dirname(main_bin)}
    queue = [main_bin]

    while queue:
        current = queue.pop(0)
        orig_dir = target_orig_dir[current]
        deps = otool_deps(current)
        for dep in deps:
            if is_system_lib(dep) or dep.startswith("@executable_path/../Frameworks/"):
                continue
            # Ignore self-ID line on dylibs
            if current != main_bin and os.path.basename(dep) == os.path.basename(current) and not os.path.exists(dep):
                continue
            real = resolve_dep(dep, orig_dir, search_dirs)
            if is_system_lib(real):
                continue
            base = os.path.basename(real)
            dest = os.path.join(fw_dir, base)
            if real not in real_to_base:
                real_to_base[real] = base
                shutil.copy2(real, dest)
                os.chmod(dest, 0o755)
                target_orig_dir[dest] = os.path.dirname(real)
                queue.append(dest)

    # Rewrite install names & dependency paths on all bundled dylibs and main executable
    all_machos = [main_bin] + [os.path.join(fw_dir, b) for b in sorted(real_to_base.values())]

    for macho in all_machos:
        orig_dir = target_orig_dir[macho]
        cmds = ["/usr/bin/install_name_tool"]
        if macho != main_bin:
            cmds += ["-id", f"@executable_path/../Frameworks/{os.path.basename(macho)}"]

        for dep in otool_deps(macho):
            if is_system_lib(dep) or dep.startswith("@executable_path/../Frameworks/"):
                continue
            try:
                real = resolve_dep(dep, orig_dir, search_dirs)
            except FileNotFoundError:
                continue
            if real in real_to_base:
                new_ref = f"@executable_path/../Frameworks/{real_to_base[real]}"
                if dep != new_ref:
                    cmds += ["-change", dep, new_ref]

        for rp in otool_rpaths(macho):
            if rp.startswith("/opt/homebrew") or rp.startswith("/usr/local") or rp.startswith("/opt/local"):
                cmds += ["-delete_rpath", rp]

        if len(cmds) > 1:
            subprocess.check_call(cmds + [macho])

    # Final verification: ensure zero external non-system references remain
    bad = []
    for macho in all_machos:
        for dep in otool_deps(macho):
            if not (is_system_lib(dep) or dep.startswith("@executable_path/../Frameworks/")):
                bad.append((os.path.basename(macho), dep))

    if bad:
        print("ERROR: Unbundled non-system dependencies remain:", bad, file=sys.stderr)
        return 2

    print(f"Bundled {len(real_to_base)} standalone dylibs into {fw_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
