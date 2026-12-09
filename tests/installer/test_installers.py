#!/usr/bin/env python3
"""End-to-end tests for install.sh (macOS/Linux) and install.ps1 (Windows).

Runs against a local loopback HTTP server serving both versioned (#97) and
legacy release asset names, a /latest redirect, and a tampered binary whose
checksum must fail without breaking the active installation.
"""

from __future__ import annotations

import hashlib
import http.server
import os
import platform
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
from pathlib import Path


def host_system() -> str:
    sys_name = platform.system()
    machine = platform.machine().lower()
    if sys_name == "Windows":
        if machine in ("amd64", "x86_64"):
            return "x86_64-windows"
        raise SystemExit(f"unsupported Windows arch: {machine}")
    os_part = {"Linux": "linux", "Darwin": "darwin"}[sys_name]
    arch_part = {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}[machine]
    return f"{arch_part}-{os_part}"


def start_server(routes: dict[str, bytes], latest_tag: str) -> tuple[socketserver.TCPServer, int]:
    all_routes = dict(routes)
    all_routes.setdefault(f"/releases/tag/{latest_tag}", b"ok\n")

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if self.path == "/releases/latest":
                self.send_response(302)
                self.send_header("Location", f"/releases/tag/{latest_tag}")
                self.end_headers()
                return
            data = all_routes.get(self.path)
            if data is not None:
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            self.send_response(404)
            self.end_headers()

        def log_message(self, *args: object) -> None:
            pass

    httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
    port = httpd.server_address[1]
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    return httpd, port


def run(cmd: list[str], env: dict[str, str], check: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if check and result.returncode != 0:
        raise AssertionError(
            f"command failed ({result.returncode}): {cmd}\nSTDOUT:\n{result.stdout}\nSTDERR:\n{result.stderr}"
        )
    return result


def test_unix(repo: Path, system: str) -> None:
    work = Path(tempfile.mkdtemp(prefix="blueprint-install-sh-"))
    httpd = None
    try:
        bin14 = b"#!/bin/sh\necho 0.14.0\n"
        bin15 = b"#!/bin/sh\necho 0.15.0\n"
        bin16_bad = b"#!/bin/sh\necho tampered\n"
        sha14 = hashlib.sha256(bin14).hexdigest()
        sha15 = hashlib.sha256(bin15).hexdigest()
        sha16_expected = hashlib.sha256(b"#!/bin/sh\necho 0.16.0\n").hexdigest()
        sh_bytes = (repo / "install.sh").read_bytes()

        routes = {
            "/releases/download/0.14.0/blueprint.sha256": f"{sha14}  blueprint-{system}\n".encode(),
            f"/releases/download/0.14.0/blueprint-{system}": bin14,
            "/releases/download/0.15.0/blueprint.sha256": f"{sha15}  blueprint-{system}-0.15.0\n".encode(),
            f"/releases/download/0.15.0/blueprint-{system}-0.15.0": bin15,
            "/releases/download/0.15.0/install.sh": sh_bytes,
            "/releases/download/0.16.0/blueprint.sha256": f"{sha16_expected}  blueprint-{system}-0.16.0\n".encode(),
            f"/releases/download/0.16.0/blueprint-{system}-0.16.0": bin16_bad,
            "/site/install.sh": sh_bytes,
        }
        httpd, port = start_server(routes, "0.15.0")

        install_dir = work / "install"
        bin_dir = work / "bin"
        env = os.environ.copy()
        env["BLUEPRINT_RELEASES_URL"] = f"http://127.0.0.1:{port}/releases"
        env["BLUEPRINT_INSTALLER_URL"] = f"http://127.0.0.1:{port}/site/install.sh"
        env["BLUEPRINT_INSTALL_DIR"] = str(install_dir)
        env["BLUEPRINT_BIN_DIR"] = str(bin_dir)

        # 1. Pipe from URL (latest -> 0.15.0 versioned asset)
        run(["sh", "-c", f"curl -sSf http://127.0.0.1:{port}/site/install.sh | sh"], env)
        assert (bin_dir / "blueprint").is_symlink()
        assert run([str(bin_dir / "blueprint")], env).stdout.strip() == "0.15.0"
        assert (bin_dir / "blueprint-install").is_symlink()

        # 2. Install legacy unversioned 0.14.0 via persisted blueprint-install
        run([str(bin_dir / "blueprint-install"), "--version", "0.14.0"], env)
        assert run([str(bin_dir / "blueprint")], env).stdout.strip() == "0.14.0"

        # 3. Tampered checksum fails without disturbing active 0.14.0
        bad = run([str(bin_dir / "blueprint-install"), "--version", "0.16.0"], env, check=False)
        assert bad.returncode != 0 and "SHA-256 mismatch" in bad.stderr
        assert run([str(bin_dir / "blueprint")], env).stdout.strip() == "0.14.0"
        assert not (install_dir / "versions" / "0.16.0").exists()

        # 4. Shut down server and verify offline switching + listing
        httpd.shutdown()
        httpd.server_close()
        httpd = None
        offline_env = env.copy()
        offline_env.pop("BLUEPRINT_RELEASES_URL", None)
        run([str(bin_dir / "blueprint-install"), "--use", "0.15.0"], offline_env)
        assert run([str(bin_dir / "blueprint")], offline_env).stdout.strip() == "0.15.0"
        listed = run([str(bin_dir / "blueprint-install"), "--list"], offline_env).stdout
        assert "* 0.15.0 (active)" in listed and "  0.14.0" in listed
        print(f"PASS install.sh on {system}")
    finally:
        if httpd is not None:
            httpd.shutdown()
            httpd.server_close()
        shutil.rmtree(work, ignore_errors=True)


def test_windows(repo: Path, system: str) -> None:
    shells = [sh for sh in ("powershell.exe", "pwsh") if shutil.which(sh)]
    assert shells, "no PowerShell executable found"

    for shell in shells:
        work = Path(tempfile.mkdtemp(prefix="blueprint-install-ps1-"))
        httpd = None
        try:
            bin14 = b"FAKE-BLUEPRINT-0.14.0"
            bin15 = b"FAKE-BLUEPRINT-0.15.0"
            bin16_bad = b"TAMPERED-BINARY"
            sha14 = hashlib.sha256(bin14).hexdigest()
            sha15 = hashlib.sha256(bin15).hexdigest()
            sha16_expected = hashlib.sha256(b"GENUINE-0.16.0").hexdigest()
            ps1_bytes = (repo / "install.ps1").read_bytes()

            routes = {
                "/releases/download/0.14.0/blueprint.sha256": f"{sha14}  blueprint-{system}.exe\n".encode(),
                f"/releases/download/0.14.0/blueprint-{system}.exe": bin14,
                "/releases/download/0.15.0/blueprint.sha256": f"{sha15}  blueprint-{system}-0.15.0.exe\n".encode(),
                f"/releases/download/0.15.0/blueprint-{system}-0.15.0.exe": bin15,
                "/releases/download/0.15.0/install.ps1": ps1_bytes,
                "/releases/download/0.16.0/blueprint.sha256": f"{sha16_expected}  blueprint-{system}-0.16.0.exe\n".encode(),
                f"/releases/download/0.16.0/blueprint-{system}-0.16.0.exe": bin16_bad,
                "/site/install.ps1": ps1_bytes,
            }
            httpd, port = start_server(routes, "0.15.0")

            install_dir = work / "install"
            env = os.environ.copy()
            env["BLUEPRINT_RELEASES_URL"] = f"http://127.0.0.1:{port}/releases"
            env["BLUEPRINT_INSTALLER_URL"] = f"http://127.0.0.1:{port}/site/install.ps1"
            env["BLUEPRINT_INSTALL_DIR"] = str(install_dir)
            env["BLUEPRINT_NO_MODIFY_PATH"] = "1"

            def ps(command: str, custom_env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
                return run(
                    [shell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command],
                    custom_env or env,
                    check=check,
                )

            def active_dir() -> Path:
                current = install_dir / "current"
                return current if current.exists() else install_dir / "bin"

            # 1. Pipe from URL (latest -> 0.15.0 versioned asset)
            ps(f"irm http://127.0.0.1:{port}/site/install.ps1 | iex")
            act = active_dir()
            assert (act / "blueprint.exe").read_bytes() == bin15
            assert (install_dir / "install.ps1").is_file()
            assert (act / "blueprint-install.ps1").is_file()
            assert (act / "blueprint-install.cmd").is_file()

            # 2. Install legacy unversioned 0.14.0 via persisted blueprint-install
            ps(f"& '{act}\\blueprint-install.ps1' -Version 0.14.0")
            assert (active_dir() / "blueprint.exe").read_bytes() == bin14

            # 3. Bad checksum fails without disturbing active 0.14.0
            bad = ps(f"& '{active_dir()}\\blueprint-install.ps1' -Version 0.16.0", check=False)
            assert bad.returncode != 0 and "SHA-256 mismatch" in bad.stderr
            assert (active_dir() / "blueprint.exe").read_bytes() == bin14
            assert not (install_dir / "versions" / "0.16.0").exists()

            # 4. Shut down server and verify offline switching + listing
            httpd.shutdown()
            httpd.server_close()
            httpd = None
            offline_env = env.copy()
            offline_env.pop("BLUEPRINT_RELEASES_URL", None)
            ps(f"& '{active_dir()}\\blueprint-install.ps1' -Use 0.15.0", custom_env=offline_env)
            assert (active_dir() / "blueprint.exe").read_bytes() == bin15
            listed = ps(f"& '{active_dir()}\\blueprint-install.ps1' -List", custom_env=offline_env).stdout
            assert "* 0.15.0 (active)" in listed and "  0.14.0" in listed

            # 5. Custom -BinDir mode
            custom_bin = work / "custom-bin"
            ps(
                f"& '{install_dir}\\install.ps1' -Use 0.14.0 -BinDir '{custom_bin}' -NoModifyPath",
                custom_env=offline_env,
            )
            assert (custom_bin / "blueprint.exe").read_bytes() == bin14
            print(f"PASS install.ps1 on {system} ({shell})")
        finally:
            if httpd is not None:
                httpd.shutdown()
                httpd.server_close()
            shutil.rmtree(work, ignore_errors=True)


def main() -> None:
    repo = Path(__file__).resolve().parents[2]
    system = host_system()
    if platform.system() == "Windows":
        test_windows(repo, system)
    else:
        test_unix(repo, system)


if __name__ == "__main__":
    main()
