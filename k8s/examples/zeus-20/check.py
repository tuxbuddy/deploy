#!/usr/bin/env python3
"""Verify the prod-home OIDC entry points. Never follow or print an authorization URL."""

import argparse
import ipaddress
import json
from pathlib import Path
import subprocess
import sys
from urllib.parse import parse_qs, urlsplit


NODE = "10.10.10.20"
PORT = 30743
ISSUER = f"https://zeus.{NODE}.nip.io:{PORT}"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def request(args, app, path, expected):
    # Ignore ~/.curlrc, proxies and cookie jars. Pin only the public certificate.
    cmd = ["curl", "-q", "--silent", "--noproxy", "*", "--max-time", "15",
           "--write-out", "\n%{http_code}\n%{redirect_url}"]
    if app == "local":
        origin = f"http://{NODE}:30999"
    else:
        host = f"{app}.{NODE}.nip.io"
        origin = f"https://{host}:{PORT}"
        cmd += ["--cacert", str(args.cert_dir / f"{app}.crt"),
                "--resolve", f"{host}:{PORT}:{args.connect_ip}"]
    result = subprocess.run(cmd + [origin + path], capture_output=True, text=True)
    require(result.returncode == 0, f"{app} {path} curl exit {result.returncode}")
    body, status, target = result.stdout.rsplit("\n", 2)
    require(status == str(expected), f"{app} {path} HTTP {status}, expected {expected}")
    return body, target


def check_login(app, target, endpoint):
    url = urlsplit(target)
    require(not url.fragment and target.split("?", 1)[0] == endpoint,
            f"{app} unexpected authorization endpoint")
    query = parse_qs(url.query, keep_blank_values=True)
    expected = {
        "redirect_uri": f"https://{app}.{NODE}.nip.io:{PORT}/api/v1/auth/oidc/callback",
        "client_id": f"tuxbuddy-{app}",
        "response_type": "code",
        "code_challenge_method": "S256",
    }
    for key, value in expected.items():
        require(query.get(key) == [value], f"{app} invalid {key}")
    for key in ("nonce", "state", "code_challenge", "scope"):
        values = query.get(key, [])
        require(len(values) == 1 and values[0].strip(), f"{app} missing or duplicate {key}")
    require("openid" in query["scope"][0].split(), f"{app} missing openid scope")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cert-dir", type=Path, required=True,
                        help="Directory containing manage.crt, ark.crt and zeus.crt")
    parser.add_argument("--connect-ip", type=ipaddress.IPv4Address, default=NODE,
                        help="HTTPS destination IP, e.g. 127.0.0.1 for a local tunnel")
    args = parser.parse_args()
    body, _ = request(args, "zeus", "/.well-known/openid-configuration", 200)
    discovery = json.loads(body)
    endpoint = ISSUER + "/api/v1/sso/authorize"
    require(discovery["issuer"] == ISSUER and discovery["authorization_endpoint"] == endpoint,
            "unexpected Zeus issuer or authorization endpoint")
    print("PASS Zeus discovery")
    for app, enabled in (("manage", True), ("local", False)):
        body, _ = request(args, app, "/api/v1/auth/oidc/status", 200)
        status = json.loads(body)["data"]
        require(status["enabled"] is enabled, f"{app} unexpected OIDC status")
        if enabled:
            require(status["issuer"] == ISSUER, "unexpected Manage issuer")
            require(status.get("session_source") == "none", "anonymous status must not create a session")
    print("PASS Manage HTTPS has SSO, HTTP NodePort has local login only")
    for app in ("manage", "ark"):
        request(args, app, "/api/v1/auth/me", 401)
        request(args, app, "/api/v1/auth/oidc/logout/peer", 400)
        _, target = request(args, app, "/api/v1/auth/oidc/login", 302)
        check_login(app, target, endpoint)
        print(f"PASS {app} anonymous 401, missing logout state 400, client, callback and PKCE S256")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError) as exc:
        sys.exit(f"FAIL {exc}")
