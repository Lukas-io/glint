import json, os, subprocess, tempfile

INIT = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "probe", "version": "0"}}}) + "\n"

def show(name, cmd, cwd=None, timeout=90):
    p = subprocess.Popen(cmd, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    line = ""
    try:
        p.stdin.write(INIT); p.stdin.flush()
        line = p.stdout.readline()
        p.stdin.close()
        p.wait(timeout)
    except Exception as e:
        print(name, "exception", repr(e)); p.kill()
    print(f"@@ {name}: exit {p.returncode} first line: {line[:160]!r}")
    print("@@ stderr:", p.stderr.read()[:2500])

run = lambda c, cwd=None: print("@@ $", " ".join(c), "->", (r := subprocess.run(c, cwd=cwd, capture_output=True, text=True)).returncode, (r.stdout + r.stderr)[-900:])
bin_ = os.path.expanduser("~/.pub-cache/bin")
run(["dart", "--version"])
for pkg, exe in (("glint_network", "glint_network"), ("glint_mcp", "glint")):
    run(["dart", "pub", "global", "activate", pkg])
    show("published " + pkg, [f"{bin_}/{exe}"])
run(["dart", "pub", "get"])
show("source glint_network", ["dart", "bin/glint_network.dart", "--no-auto-discover-dtd", "--data-dir", tempfile.mkdtemp()], cwd="packages/glint_network")
show("dart run glint_network", ["dart", "run", "bin/glint_network.dart", "--no-auto-discover-dtd", "--data-dir", tempfile.mkdtemp()], cwd="packages/glint_network")
