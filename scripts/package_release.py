#!/usr/bin/env python3
"""Build the plugin and bridge release ZIPs using only the Python standard library."""

import argparse
import hashlib
from pathlib import Path
import re
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = ROOT / "koshell.koplugin"
BRIDGE = ROOT / "koshell-bridge"
UPDATE_FILES = ROOT / "PLUGIN-UPDATE-FILES"
UPDATE_SCRIPT = ROOT / "install-plugin-update.sh"
OBSOLETE_FILES = {
    "koshell/api/image_response.lua",
    "koshell/api/images.lua",
    "koshell/ui/attachments.lua",
}
BRIDGE_FILES = (
    "README.md",
    "agent_tools.py",
    "koshell",
    "koshell-bridge.default",
    "koshell-bridge.service",
    "koshell-policy.json",
    "setup_pi.sh",
    "shell_bridge.py",
)
PLUGIN_SAMPLES = ("apikeys.lua.sample", "configuration.lua.sample")


def check_files(managed):
    if len(managed) != len(set(managed)):
        raise ValueError("duplicate path in PLUGIN-UPDATE-FILES")
    expected = {"_meta.lua", "main.lua"}
    for pattern in ("koshell/**/*.lua", "assets/**/*"):
        expected.update(
            path.relative_to(PLUGIN).as_posix()
            for path in PLUGIN.glob(pattern)
            if path.is_file()
            and path.name not in {"apikeys.lua", "configuration.lua", ".DS_Store"}
        )
    if expected & OBSOLETE_FILES:
        raise ValueError("obsolete modules are present in the plugin")
    expected |= OBSOLETE_FILES
    listed = set(managed)
    if listed != expected:
        raise ValueError(
            f"update list does not match plugin files. Missing {sorted(expected - listed)}. "
            f"Unexpected {sorted(listed - expected)}."
        )


def digest_line(name, content):
    return f"{hashlib.sha256(content).hexdigest()}  {name}\n"


def add_file(archive, name, source, checksums=None):
    if source.is_symlink():
        raise ValueError(f"unexpected symbolic link: {source}")
    content = source.read_bytes()
    mode = 0o755 if source.name in {"koshell", "setup_pi.sh", UPDATE_SCRIPT.name} else 0o644
    write_entry(archive, name, content, mode)
    if checksums is not None:
        checksums.append(digest_line(name, content))


def write_entry(archive, name, content, mode=0o644):
    entry = ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
    entry.create_system = 3
    entry.external_attr = (0o100000 | mode) << 16
    archive.writestr(entry, content, compress_type=ZIP_DEFLATED, compresslevel=9)


def package_plugin(path, managed):
    checksums = []
    with ZipFile(path, "w") as archive:
        add_file(archive, UPDATE_SCRIPT.name, UPDATE_SCRIPT, checksums)
        add_file(archive, UPDATE_FILES.name, UPDATE_FILES, checksums)
        for name in sorted(set(managed) - OBSOLETE_FILES):
            add_file(archive, f"{PLUGIN.name}/{name}", PLUGIN / name, checksums)
        for name in PLUGIN_SAMPLES:
            add_file(archive, f"{PLUGIN.name}/{name}", PLUGIN / name, checksums)
        add_file(archive, "INSTALL.md", ROOT / "docs" / "plugin-install.md", checksums)
        add_file(archive, "LICENSE", ROOT / "LICENSE", checksums)
        write_entry(archive, "PLUGIN-UPDATE-SHA256SUMS", "".join(checksums).encode("utf-8"))


def package_bridge(path):
    with ZipFile(path, "w") as archive:
        add_file(archive, f"{BRIDGE.name}/LICENSE", ROOT / "LICENSE")
        for name in BRIDGE_FILES:
            add_file(archive, f"{BRIDGE.name}/{name}", BRIDGE / name)
        for test in sorted((BRIDGE / "tests").glob("test_*.py")):
            add_file(archive, f"{BRIDGE.name}/tests/{test.name}", test)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist")
    args = parser.parse_args()

    version = re.search(r'^\s*version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)",',
                        (PLUGIN / "_meta.lua").read_text(encoding="utf-8"), re.MULTILINE)
    if version is None:
        parser.error("expected a version in koshell.koplugin/_meta.lua")
    managed = UPDATE_FILES.read_text(encoding="utf-8").splitlines()
    try:
        check_files(managed)
    except ValueError as error:
        parser.error(str(error))

    output = args.output_dir
    output.mkdir(parents=True, exist_ok=True)
    plugin_zip = output / f"koshell-koplugin-v{version[1]}.zip"
    bridge_zip = output / f"koshell-bridge-v{version[1]}.zip"
    package_plugin(plugin_zip, managed)
    package_bridge(bridge_zip)
    checksums = output / "SHA256SUMS"
    checksums.write_text(
        "".join(digest_line(path.name, path.read_bytes()) for path in (plugin_zip, bridge_zip)),
        encoding="utf-8",
    )
    for path in (plugin_zip, bridge_zip, checksums):
        print(path)


if __name__ == "__main__":
    main()
