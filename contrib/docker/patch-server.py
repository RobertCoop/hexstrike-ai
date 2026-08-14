#!/usr/bin/env python3
"""Post-clone patches to the upstream hexstrike_server.py, applied at image
build time (the Dockerfile git-clones the server, so edits must run here).

  1. Raise the default command timeout 300s -> 900s (long scans were being
     killed at 5 minutes).
  2. Un-list tools that have no headless CLI and can't be installed in this
     image (Burp Suite / Maltego are commercial GUI apps) from the /health
     availability catalog, so they stop showing as FAILED and stop being
     advertised as available tools. Scoped to the catalog block only, so
     scoring dicts / workflow entries elsewhere are left intact.
"""
import re
import sys

path = sys.argv[1] if len(sys.argv) > 1 else "/opt/hexstrike-ai/hexstrike_server.py"
src = open(path).read()

# --- 1. default command timeout 300 -> 900 ---------------------------------
patched = src.replace(
    "COMMAND_TIMEOUT = 300  # 5 minutes default timeout",
    "COMMAND_TIMEOUT = 900  # 15 minutes default timeout",
    1,
)
if patched == src:
    sys.exit("patch-server: COMMAND_TIMEOUT line not found")
src = patched

# --- 2. un-list dead-end GUI tools from the /health catalog only ------------
start = src.index("    essential_tools = [")
end = src.index("    all_tools = (")
head, body, tail = src[:start], src[start:end], src[end:]
DEAD = ["burpsuite", "maltego"]
for t in DEAD:
    body = re.sub(r'"%s"\s*,\s*' % re.escape(t), "", body)   # token mid-list
    body = re.sub(r',\s*"%s"' % re.escape(t), "", body)       # token end-of-list
    if ('"%s"' % t) in body:
        sys.exit("patch-server: failed to remove %s from catalog" % t)
src = head + body + tail

open(path, "w").write(src)
print("patch-server: patched %s (timeout=900; un-listed %s)" % (path, ", ".join(DEAD)))
