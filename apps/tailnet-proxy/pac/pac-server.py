#!/usr/bin/env python3
"""Serve one proxy auto-config (PAC) file for every tailnet-proxy instance.

Each tailnet-proxy pod writes /pac/<alias>.json: the address its proxy is
reached at and the output of `tailscale dns status --json`. The domains that
tailnet answers for (its MagicDNS suffix and split DNS routes) go to that
proxy; every other host goes direct. No domain is listed in Git.
"""
import json
import os
import re
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

FRAGMENTS = Path(os.environ.get("PAC_DIR", "/pac"))
# A fragment outlives a restart of its pod, so the rules do not flap to
# DIRECT. A removed tailnet drops out after this long.
MAX_AGE_SECONDS = 24 * 60 * 60
DOMAIN = re.compile(r"[a-z0-9-]+(\.[a-z0-9-]+)*")
PROXY = re.compile(r"[A-Za-z0-9.-]+:[0-9]{1,5}")

PAC = """function FindProxyForURL(url, host) {
  var rules = %s;
  host = host.toLowerCase();
  for (var i = 0; i < rules.length; i++) {
    var domain = rules[i][0];
    if (host === domain || host.slice(-(domain.length + 1)) === "." + domain) {
      return "PROXY " + rules[i][1];
    }
  }
  return "DIRECT";
}
"""


def domains(dns: dict, proxy_host: str) -> set[str]:
    names = set()
    tailnet = dns.get("CurrentTailnet") or {}
    if tailnet.get("MagicDNSEnabled"):
        names.add(str(tailnet.get("MagicDNSSuffix") or ""))
    names.update(str(route) for route in dns.get("SplitDNSRoutes") or {})
    kept = set()
    for name in names:
        name = name.strip(".").lower()
        if not DOMAIN.fullmatch(name) or name == "ts.net" or name.endswith(".arpa"):
            # ts.net is Tailscale's own route for every tailnet, not this one's.
            continue
        if proxy_host == name or proxy_host.endswith("." + name):
            # The proxy must stay reachable without going through itself.
            continue
        kept.add(name)
    return kept


def rules() -> list[list[str]]:
    found: dict[str, str] = {}
    now = time.time()
    for path in sorted(FRAGMENTS.glob("*.json")):
        try:
            if now - path.stat().st_mtime > MAX_AGE_SECONDS:
                continue
            fragment = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(fragment, dict) or not isinstance(fragment.get("dns"), dict):
            continue
        proxy = str(fragment.get("proxy") or "")
        if not PROXY.fullmatch(proxy):
            continue
        for name in domains(fragment["dns"], proxy.rsplit(":", 1)[0].lower()):
            found.setdefault(name, proxy)
    # Longest domain first, so the most specific tailnet wins.
    return [[name, found[name]] for name in sorted(found, key=lambda name: (-len(name), name))]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path.split("?", 1)[0] == "/proxy.pac":
            body = (PAC % json.dumps(rules())).encode()
            self.reply(200, "application/x-ns-proxy-autoconfig", body)
        elif self.path == "/healthz":
            self.reply(200, "text/plain", b"ok\n")
        else:
            self.reply(404, "text/plain", b"not found\n")

    do_HEAD = do_GET

    def reply(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "max-age=300")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def log_message(self, format: str, *args) -> None:
        if self.path != "/healthz":
            super().log_message(format, *args)


if __name__ == "__main__":
    ThreadingHTTPServer(("", 8080), Handler).serve_forever()
