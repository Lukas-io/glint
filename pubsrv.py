import sys, json, io, os, tarfile, http.server, urllib.request
pkg_dir, version, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
def archive():
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        for name in ("pubspec.yaml", "bin", "lib", "LICENSE", "README.md", "CHANGELOG.md"):
            path = os.path.join(pkg_dir, name)
            if name == "pubspec.yaml":
                data = open(path, "rb").read().replace(b"version: 0.13.3", b"version: " + version.encode())
                info = tarfile.TarInfo(name); info.size = len(data); info.mode = 0o644
                t.addfile(info, io.BytesIO(data))
            elif os.path.exists(path):
                t.add(path, arcname=name)
    return buf.getvalue()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, body, kind):
        self.send_response(200); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        host = self.headers["Host"]
        if self.path == "/api/packages/glint_network":
            spec = {"name": "glint_network", "version": version, "environment": {"sdk": "^3.6.0"}, "executables": {"glint_network": None, "flutter_network_mcp": "glint_network"},
                    "dependencies": {"dart_mcp": "^0.5.1", "glint_core": "^0.2.0", "dtd": "^4.0.0", "vm_service": "^15.0.0", "args": "^2.5.0", "crypto": "^3.0.0", "sqlite3": "^3.0.0", "path": "^1.9.0", "pointycastle": "^4.0.0"}}
            v = {"version": version, "pubspec": spec, "archive_url": f"http://{host}/a.tar.gz"}
            self.reply(json.dumps({"name": "glint_network", "latest": v, "versions": [v]}).encode(), "application/vnd.pub.v2+json")
        elif self.path == "/a.tar.gz":
            self.reply(archive(), "application/octet-stream")
        else:
            try:
                r = urllib.request.urlopen(urllib.request.Request("https://pub.dev" + self.path, headers={"Accept": "application/vnd.pub.v2+json"}))
                self.reply(r.read(), r.headers["Content-Type"])
            except urllib.error.HTTPError as e:
                self.send_response(e.code); self.end_headers()
http.server.ThreadingHTTPServer(("0.0.0.0", port), H).serve_forever()
