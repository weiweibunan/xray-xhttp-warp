# -*- coding: utf-8 -*-
"""
Structural contract verifier for xray-xhttp-warp templates and shell scripts.
1. Enforces LF line endings on *.sh, systemd/*, config/*.template.
2. Validates JSON syntax & Xray 26.12+ schema invariants on config/*.template.
3. Self-tests the invariant checker against synthetic bad fixtures.
4. Runs real `xray run -test` on rendered templates when XRAY_BIN or xray is found
   (uses ephemeral self-signed certs generated via `xray tls cert`).
"""

import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent


def check_lf_line_endings():
    targets = (
        list(REPO_ROOT.glob("*.sh"))
        + list((REPO_ROOT / "scripts").rglob("*.sh"))
        + list((REPO_ROOT / "singbox").rglob("*.sh"))
        + list((REPO_ROOT / "systemd").glob("*"))
        + list((REPO_ROOT / "config").glob("*.template"))
        + list((REPO_ROOT / "tests").glob("*.sh"))
    )
    bad = [str(p.relative_to(REPO_ROOT)) for p in targets if p.is_file() and b"\r\n" in p.read_bytes()]
    if bad:
        raise AssertionError(f"CRLF line endings detected in: {bad}")
    return len([p for p in targets if p.is_file()])


def validate_xray_config_obj(data, label):
    for ob in data.get("outbounds", []):
        proto = str(ob.get("protocol") or "").lower()
        tag = ob.get("tag") or proto
        settings = ob.get("settings") or {}
        stream = ob.get("streamSettings") or {}
        network = str(stream.get("network") or "tcp").lower()

        if proto == "blackhole":
            raise AssertionError(f"{label} outbound[{tag}]: deprecated 'blackhole' protocol (use freedom firewall)")
        if proto in ("vless", "socks"):
            if "vnext" in settings:
                raise AssertionError(f"{label} outbound[{tag}]: removed 'settings.vnext'")
            if "servers" in settings:
                raise AssertionError(f"{label} outbound[{tag}]: removed 'settings.servers'")
        if proto == "vless" and network not in ("tcp", "raw") and settings.get("flow"):
            raise AssertionError(f"{label} outbound[{tag}]: flow forbidden with network={network}")
        if proto == "wireguard" and "domainStrategy" in settings:
            raise AssertionError(f"{label} outbound[{tag}]: dead 'settings.domainStrategy' (move to streamSettings.sockopt)")
        if network == "ws":
            ws = stream.get("wsSettings") or {}
            headers = ws.get("headers") or {}
            if any(k.lower() == "host" for k in headers):
                raise AssertionError(f"{label} outbound[{tag}]: deprecated wsSettings.headers.Host")

    for ib in data.get("inbounds", []):
        stream = ib.get("streamSettings") or {}
        network = str(stream.get("network") or "tcp").lower()
        settings = ib.get("settings") or {}
        if network not in ("tcp", "raw"):
            for cli in settings.get("clients") or []:
                if cli.get("flow"):
                    raise AssertionError(f"{label} inbound[{ib.get('tag')}]: client flow forbidden with network={network}")


def selftest_invariant_checker():
    bad_fixtures = [
        ("blackhole", {"outbounds": [{"tag": "b", "protocol": "blackhole"}]}),
        ("vnext", {"outbounds": [{"tag": "v", "protocol": "vless", "settings": {"vnext": []}}]}),
        ("socks_servers", {"outbounds": [{"tag": "s", "protocol": "socks", "settings": {"servers": []}}]}),
        ("wg_dead_ds", {"outbounds": [{"tag": "w", "protocol": "wireguard", "settings": {"domainStrategy": "ForceIPv4"}}]}),
        ("ws_flow", {"outbounds": [{"tag": "x", "protocol": "vless", "settings": {"flow": "xtls-rprx-vision"}, "streamSettings": {"network": "ws"}}]}),
        ("ws_headers_host", {"outbounds": [{"tag": "h", "protocol": "vless", "settings": {}, "streamSettings": {"network": "ws", "wsSettings": {"headers": {"Host": "a"}}}}]}),
    ]
    for name, obj in bad_fixtures:
        try:
            validate_xray_config_obj(obj, f"fixture:{name}")
        except AssertionError:
            continue
        raise AssertionError(f"Self-test failed: invariant checker missed bad fixture '{name}'")


def find_xray():
    env_bin = os.environ.get("XRAY_BIN")
    if env_bin and os.path.isfile(env_bin):
        return env_bin
    for cand in (
        shutil.which("xray"),
        shutil.which("xray.exe"),
        str(pathlib.Path.home() / ".local" / "bin" / "xray.exe"),
        str(pathlib.Path.home() / ".local" / "bin" / "xray"),
    ):
        if cand and os.path.isfile(cand):
            return cand
    return None


def generate_ephemeral_ech_key(xray_bin):
    res = subprocess.run([xray_bin, "tls", "ech"], capture_output=True, text=True, timeout=10)
    if res.returncode == 0:
        m = re.search(r"ECH server key[^:\n]*:\s*(\S+)", res.stdout + res.stderr, re.I)
        if m:
            return m.group(1).strip()
    return None


def generate_ephemeral_wg_key(xray_bin):
    res = subprocess.run([xray_bin, "x25519"], capture_output=True, text=True, timeout=10)
    if res.returncode == 0:
        m = re.search(r"(?:Private ?Key|PrivateKey)\s*:\s*(\S+)", res.stdout + res.stderr, re.I)
        if m:
            return m.group(1).strip()
    return "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="


def generate_ephemeral_cert(xray_bin, cert_path, key_path):
    res = subprocess.run(
        [xray_bin, "tls", "cert", "--domain=example.com"],
        capture_output=True,
        text=True,
        timeout=10,
    )
    if res.returncode == 0:
        out = res.stdout
        try:
            data = json.loads(out)
            cert_pem = "\n".join(data["certificate"]) + "\n"
            key_pem = "\n".join(data["key"]) + "\n"
            pathlib.Path(cert_path).write_text(cert_pem, encoding="utf-8")
            pathlib.Path(key_path).write_text(key_pem, encoding="utf-8")
            return True
        except Exception:
            pass
    return False


def render_template(raw, cert_path, key_path, wg_key, ech_key):
    text = (
        raw.replace("YOUR_UUID_HERE", "00000000-0000-4000-8000-000000000001")
        .replace("YOUR_WARP_SECRET_KEY_HERE", wg_key)
        .replace("2606:4700:110:xxxx:xxxx:xxxx:xxxx:xxxx/128", "2606:4700:110:8000::1/128")
        .replace("/etc/xray/cert/cert.crt", cert_path.replace("\\", "/"))
        .replace("/etc/xray/cert/private.key", key_path.replace("\\", "/"))
    )
    data = json.loads(text)
    if ech_key:
        for ib in data.get("inbounds", []):
            tls = (ib.get("streamSettings") or {}).get("tlsSettings")
            if tls and tls.get("echServerKeys") == "YOUR_ECH_SERVER_KEYS_HERE":
                tls["echServerKeys"] = ech_key
    else:
        for ib in data.get("inbounds", []):
            tls = (ib.get("streamSettings") or {}).get("tlsSettings")
            if tls and tls.get("echServerKeys") == "YOUR_ECH_SERVER_KEYS_HERE":
                tls.pop("echServerKeys", None)
    return data


def main():
    selftest_invariant_checker()
    lf_count = check_lf_line_endings()
    print(f"[OK] LF line-ending check passed ({lf_count} files)")

    templates = sorted((REPO_ROOT / "config").glob("*.template"))
    assert templates, "No config/*.template found"
    for tpl in templates:
        data = json.loads(tpl.read_text(encoding="utf-8"))
        validate_xray_config_obj(data, str(tpl.relative_to(REPO_ROOT)))
        print(f"[OK] Structural contract passed: {tpl.relative_to(REPO_ROOT)}")

    xray_bin = find_xray()
    if not xray_bin:
        print("[SKIP] xray binary not found; structural checks only.")
        return

    ver = subprocess.run([xray_bin, "version"], capture_output=True, text=True, timeout=10).stdout.splitlines()[0]
    print(f"[*] Validating rendered templates against: {ver}")

    with tempfile.TemporaryDirectory() as td:
        cert_path = os.path.join(td, "cert.crt")
        key_path = os.path.join(td, "private.key")
        has_cert = generate_ephemeral_cert(xray_bin, cert_path, key_path)
        wg_key = generate_ephemeral_wg_key(xray_bin)
        ech_key = generate_ephemeral_ech_key(xray_bin)

        if not has_cert:
            print("[WARN] Could not generate ephemeral cert via `xray tls cert`; disabling TLS cert file paths for syntax test.")

        for tpl in templates:
            rendered = render_template(tpl.read_text(encoding="utf-8"), cert_path, key_path, wg_key, ech_key)
            if not has_cert:
                for ib in rendered.get("inbounds", []):
                    tls = (ib.get("streamSettings") or {}).get("tlsSettings")
                    if tls:
                        tls.pop("certificates", None)
            cfg_file = os.path.join(td, f"{tpl.stem}.json")
            pathlib.Path(cfg_file).write_text(json.dumps(rendered), encoding="utf-8")
            proc = subprocess.run(
                [xray_bin, "run", "-test", "-c", cfg_file],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=20,
            )
            out = (proc.stdout or "") + (proc.stderr or "")
            if proc.returncode != 0:
                print(f"[FAIL] {tpl.name} failed xray run -test:\n{out}", file=sys.stderr)
                sys.exit(1)
            print(f"[OK] xray run -test passed: {tpl.name}")


if __name__ == "__main__":
    main()
