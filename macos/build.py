"""Bundle the official macOS ARM64 sing-box archive as a launchable ZIP."""

import argparse
import hashlib
import json
from pathlib import Path
import stat
import tarfile
import zipfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("sha256", help="SHA-256 from the official release asset")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if hashlib.sha256(args.archive.read_bytes()).hexdigest() != args.sha256.lower():
        parser.error("sing-box SHA-256 did not match")

    macos = Path(__file__).resolve().parent
    configuration = json.loads((macos.parent / "src" / "Tunnel.json").read_text())
    tun = configuration["inbounds"][0]
    tun["interface_name"] = "@TUN@"
    tun["route_exclude_address"] = ["@GATEWAY@/32"]
    tun.pop("strict_route", None)
    configuration["inbounds"] = [tun]
    proxy = configuration["outbounds"][0]
    proxy.update(server="@GATEWAY@", bind_interface="@WIFI@", server_port=12345)
    template = json.dumps(configuration, indent=2).replace('"server_port": 12345', '"server_port": @PORT@')

    prefix = "Happ Bridge.app/Contents/"
    with tarfile.open(args.archive, "r:gz") as release, zipfile.ZipFile(
        args.output, "w", compression=zipfile.ZIP_DEFLATED
    ) as bundle:
        def add(path, content, mode=0o644):
            entry = zipfile.ZipInfo(prefix + path)
            entry.create_system = 3
            entry.external_attr = (stat.S_IFREG | mode) << 16
            bundle.writestr(entry, content, compress_type=zipfile.ZIP_DEFLATED)

        add("Info.plist", (macos / "Info.plist").read_bytes())
        add("MacOS/HappBridge", (macos / "HappBridge").read_bytes(), 0o755)
        add("Resources/bridge.sh", (macos / "bridge.sh").read_bytes(), 0o755)
        add("Resources/tunnel.json", template.encode())
        for name in ("sing-box", "LICENSE"):
            member = release.getmember(f"sing-box-1.14.9-darwin-arm64/{name}")
            with release.extractfile(member) as content:
                add(f"Resources/{name}", content.read(), 0o755 if name == "sing-box" else 0o644)


if __name__ == "__main__":
    main()
