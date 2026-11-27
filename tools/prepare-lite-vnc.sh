#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
build="$root/experiments/tsnet-probe/build/ios-lite"
source="$build/novnc-source"
mkdir -p "$build"
if [[ ! -d "$source/.git" ]]; then
    git clone --depth 1 --branch v1.6.0 https://github.com/novnc/noVNC.git "$source"
fi
test "$(git -C "$source" rev-parse HEAD)" = a8dfd6a3ea3c74244f5ebdaa5a7f1023007a7820
python3 - "$source" "$build/noVNC" <<'PY'
from pathlib import Path
import shutil
import sys

source, out = map(Path, sys.argv[1:])
out.mkdir(exist_ok=True)
for name in ("app", "core", "vendor"):
    shutil.copytree(source / name, out / name, dirs_exist_ok=True)
for name in ("vnc.html", "defaults.json", "package.json", "LICENSE.txt", "AUTHORS"):
    shutil.copy2(source / name, out / name)
for license in (source / "docs").glob("LICENSE.*"):
    shutil.copy2(license, out / license.name)

# noVNC normally lets the WebSocket have no subprotocol. The bundled
# bridge requires the binary subprotocol and presents the bundled UI.
ui = out / "app/ui.js"
old = "{ shared: UI.getSetting('shared'),"
new = "{ wsProtocols: ['binary'], shared: UI.getSetting('shared'),"
code = ui.read_text()
assert code.count(old) == 1
code = code.replace(old, new)
code = code.replace("    connectFinished(e) {", """    connectFinished(e) {
        window.webkit?.messageHandlers.liteVNCConnected?.postMessage(UI.liteCredentials || {});""")
code = code.replace("    credentials(e) {", """    credentials(e) {
        const saved = window.liteVNCSavedCredentials;
        delete window.liteVNCSavedCredentials;
        if (saved && e.detail.types.every(type => saved[type] && typeof saved[type] === "string")) {
            UI.liteCredentials = saved;
            UI.rfb.sendCredentials(saved);
            return;
        }""")
code = code.replace("        UI.rfb.sendCredentials({ username: username, password: password });",
                    "        UI.liteCredentials = { username, password };\n        UI.rfb.sendCredentials(UI.liteCredentials);")
ui.write_text(code)

# Serve the upstream startup code as a module, with no inline script exception.
html = out / "vnc.html"
code = html.read_text()
opening = '    <script type="module">\n'
assert code.count(opening) == 1
start = code.index(opening)
end = code.index('</script>', start)
(out / "startup.js").write_text(code[start + len(opening):end])
html.write_text(code[:start] + '    <script type="module" src="startup.js"></script>' + code[end + len('</script>'):])
PY
