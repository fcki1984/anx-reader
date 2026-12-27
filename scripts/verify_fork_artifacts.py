"""Check the signed 2.0.17 upgrade contract and inventory the exact CI outputs."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import zipfile

ABIS = {"arm64-v8a", "armeabi-v7a", "x86_64"}
CERTIFICATE = "8d1d12774f4f86a24c4b040581d7b4a1b4cc4e363e0d782acbda17d3f61a17df"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_version(archive, prefix, version, build):
    contents = archive.read(f"{prefix}/flutter_assets/pubspec.yaml").decode()
    expected = f"version: {version}+{build}"
    require(expected in contents.splitlines(), f"{archive.filename} missing {expected}")


def check_signer(apk, info):
    lines = info.splitlines()
    require("Verified using v2 scheme (APK Signature Scheme v2): true" in lines,
            f"{apk} lacks a verified APK v2 signature")
    require("Number of signers: 1" in lines, f"{apk} needs exactly one signer")
    # Build Tools 37 names the scheme instead of numbering the v2 signer.
    prefixes = ("Signer #1 certificate SHA-256 digest: ", "V2 Signer: certificate SHA-256 digest: ")
    digests = [line[len(prefix):] for line in lines for prefix in prefixes if line.startswith(prefix)]
    require(digests == [CERTIFICATE], f"{apk} lacks a unique match for the 2.0.17 certificate")


def verify_apk(apk, abi, version, build, sdk):
    info = subprocess.check_output(
        [sdk / "apksigner", "verify", "--verbose", "--print-certs", apk], text=True
    )
    check_signer(apk, info)
    badging = subprocess.check_output([sdk / "aapt2", "dump", "badging", apk], text=True)
    package = dict(re.findall(r"(\w+)='([^']*)'", badging.splitlines()[0]))
    require(package.get("name") == "com.anxcye.anx_reader"
            and package.get("versionName") == version
            and package.get("versionCode") == str(build),
            f"{apk} incompatible package/version: {badging.splitlines()[0]}")
    require("application-debuggable" not in badging.splitlines(), f"{apk} is debuggable")
    expected = ABIS if abi == "universal" else {abi}
    with zipfile.ZipFile(apk) as archive:
        check_version(archive, "assets", version, build)
        for library in ("libapp.so", "libflutter.so", "libpdfium.so"):
            actual = {name.split("/")[1] for name in archive.namelist()
                      if name.startswith("lib/") and name.endswith("/" + library)}
            require(actual == expected, f"{apk} has {library} for {actual}, expected {expected}")
    subprocess.run(["bash", Path(__file__).with_name("check_android_media_resources.sh"),
                    apk, sdk / "aapt2"], check=True)
    print(f"{apk.name} verified package, ABI, {version}+{build}, signer {CERTIFICATE}")


def verify_windows(portable, installer, version, build):
    with installer.open("rb") as stream:
        require(stream.read(2) == b"MZ", f"{installer} is not a Windows executable")
    with zipfile.ZipFile(portable) as archive:
        check_version(archive, "data", version, build)
        for name in ("anx_reader.exe", "data/app.so", "pdfium.dll", "flutter_windows.dll"):
            require(archive.getinfo(name).file_size > 0, f"{portable} missing {name}")
        require(archive.testzip() is None, f"{portable} failed CRC verification")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("version")
    parser.add_argument("build", type=int)
    parser.add_argument("--all", action="store_true", help="Require the Windows pair too")
    args = parser.parse_args()
    require(6865 < args.build <= 65535, "Build must upgrade 2.0.17 and fit Windows metadata")
    apks = {f"Anx-Reader-android-{args.version}-{abi}.apk": abi for abi in ABIS | {"universal"}}
    expected = set(apks)
    windows = f"Anx-Reader-windows-{args.version}"
    if args.all:
        expected.update({windows + ".zip", windows + ".exe"})
    found = {f.name for f in args.directory.iterdir() if f.is_file()}
    require(found == expected, f"Unexpected/missing artifacts: {found ^ expected}")
    sdk = Path(os.environ["ANDROID_HOME"]) / "build-tools"
    tools = max((d for d in sdk.iterdir() if re.fullmatch(r"\d+\.\d+\.\d+", d.name)),
                key=lambda d: tuple(map(int, d.name.split("."))))
    for name, abi in sorted(apks.items()):
        verify_apk(args.directory / name, abi, args.version, args.build, tools)
    if args.all:
        verify_windows(args.directory / (windows + ".zip"), args.directory / (windows + ".exe"),
                       args.version, args.build)
    for name in sorted(expected):
        with (args.directory / name).open("rb") as stream:
            print(f"{hashlib.file_digest(stream, 'sha256').hexdigest()}  {name}")


if __name__ == "__main__":
    main()
