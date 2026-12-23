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

import shutil, time, sys
here = os.getcwd()
os.environ.pop("CI", None)
srv = subprocess.Popen([sys.executable, "pubsrv.py", "packages/glint_network", "0.13.99", "8765"])
time.sleep(2)
cache = os.path.expanduser("~/.pub-cache")
exe = f"{bin_}/glint_network"
state = f"{bin_}/.glint_network_aot/state.json"
def wait_install():
    for _ in range(90):
        time.sleep(2)
        if os.path.exists(state) and '"building"' not in open(state).read():
            break
    print("@@ state:", open(state).read() if os.path.exists(state) else None)
    print("@@ launcher:", open(exe).read()[:300])
server = [exe, "--no-auto-discover-dtd", "--data-dir", tempfile.mkdtemp()]
for label, cmd, env in (("fix hosted", ["dart", "pub", "global", "activate", "glint_network"], {"PUB_HOSTED_URL": "http://localhost:8765"}),
                        ("fix path", ["dart", "pub", "global", "activate", "-s", "path", "packages/glint_network"], {})):
    subprocess.run(["dart", "pub", "global", "deactivate", "glint_network"], capture_output=True)
    shutil.rmtree(f"{bin_}/.glint_network_aot", ignore_errors=True)
    r = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **env})
    print("@@ activate", label, r.returncode, r.stdout[-200:], r.stderr[-300:])
    show(label + " first start", server)
    wait_install()
    show(label + " native start", server)
srv.kill()
run(["dart", "test"], cwd="packages/glint_network")
