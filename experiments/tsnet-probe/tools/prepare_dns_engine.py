#!/usr/bin/env python3
"""Build an isolated pinned engine copy without modifying Go's module cache."""
import hashlib
import json
from pathlib import Path
import subprocess
import shutil
import tempfile
import stat
import sys

module = json.loads(subprocess.check_output(['go', 'list', '-m', '-json', 'tailscale.com']))
if 'Dir' not in module:
    subprocess.check_call(['go', 'mod', 'download', 'tailscale.com'])
    module = json.loads(subprocess.check_output(['go', 'list', '-m', '-json', 'tailscale.com']))
if module['Version'] != 'v1.104.4':
    raise SystemExit('Review DNS compatibility fix before upgrading tailscale.com')
source = Path(module['Dir']) / 'ipn/ipnlocal/node_backend.go'
original = source.read_bytes()
if hashlib.sha256(original).hexdigest() != '565c1b4774d6851d234ad34a2f79b4cbf11da37f9f5a28666d5f52aad85f6b05':
    raise SystemExit('Unexpected Tailscale source: DNS compatibility fix requires review')
anchor = '\t\taddDefault(nm.DNS.FallbackResolvers)'
replacement = '''\t\t// Head to Tail: Headscale can advertise an exit node without a peerAPI
\t\t// DNS proxy and omit fallback resolvers. Retain control-provided DNS
\t\t// when present; supply the app's public fallback only when absent.
\t\tfallback := nm.DNS.FallbackResolvers
\t\tif len(fallback) == 0 {
\t\t\tfallback = []*dnstype.Resolver{{Addr: "1.1.1.1"}, {Addr: "1.0.0.1"}}
\t\t}
\t\taddDefault(fallback)'''
text = original.decode()
if text.count(anchor) != 1:
    raise SystemExit('DNS compatibility anchor changed')
out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)
engine = Path(tempfile.mkdtemp(prefix='tailscale-', dir=out))
shutil.copytree(module['Dir'], engine, dirs_exist_ok=True)
for directory in [engine, *[p for p in engine.rglob('*') if p.is_dir()]]:
    directory.chmod(directory.stat().st_mode | stat.S_IWUSR)
patched = engine / 'ipn/ipnlocal/node_backend.go'
patched.chmod(0o644)
patched.write_text(text.replace(anchor, replacement))
# Some Headscale peers advertise DNS capability without a reachable peerAPI
# service. Do not turn an empty service base into a relative /dns-query URL.
local = engine / 'ipn/ipnlocal/local.go'
local_bytes = local.read_bytes()
if hashlib.sha256(local_bytes).hexdigest() != '89b28338782b6f6381e41ba2db9634e8159e8182f4d8fea3da5d378e5248a1fc':
    raise SystemExit('Unexpected Tailscale local.go: DNS fix requires review')
old = '\t\t\treturn peerAPIBase(nm, p) + "/dns-query", true'
new = '\t\t\tif base := peerAPIBase(nm, p); base != "" {\n\t\t\t\treturn base + "/dns-query", true\n\t\t\t}'
local_text = local_bytes.decode()
if local_text.count(old) != 1:
    raise SystemExit('Peer DNS compatibility anchor changed')
local.chmod(0o644)
local.write_text(local_text.replace(old, new))
test = Path(__file__).resolve().with_name('dns_fallback_test.go.txt')
shutil.copyfile(test, patched.with_name('headtotail_dns_test.go'))
root = Path(__file__).resolve().parent.parent
mod = out / 'headtotail.mod'
shutil.copyfile(root / 'go.mod', mod)
shutil.copyfile(root / 'go.sum', mod.with_suffix('.sum'))
subprocess.check_call(['go', 'mod', 'edit', '-modfile='+str(mod),
    '-replace=tailscale.com='+str(engine),
    '-replace=headtotail.dev/stagea='+str(root.parent.parent)])
print(mod)
