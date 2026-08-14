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
  3. Throughput tuning: give nikto sane defaults (it otherwise runs bare, with
     DNS lookups and no time cap), raise the multi-tool workflow parallelism
     cap, and bump conservative default thread counts (gobuster, sqlmap).
  4. Logging: stop writing an unbounded hexstrike.log file inside the container
     on top of stdout (double I/O for no benefit). Log to stdout only unless
     HEXSTRIKE_LOG_FILE is set to a path.
"""
import re
import sys

path = sys.argv[1] if len(sys.argv) > 1 else "/opt/hexstrike-ai/hexstrike_server.py"
src = open(path).read()


def must_replace(text, old, new, label):
    """Replace exactly one occurrence or abort (keeps the build honest)."""
    if text.count(old) != 1:
        sys.exit("patch-server: expected exactly 1 '%s' occurrence, found %d"
                 % (label, text.count(old)))
    return text.replace(old, new, 1)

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

# --- 3. throughput tuning ---------------------------------------------------
# nikto runs bare ("nikto -h <t>"): add -nolookup (skip reverse DNS) and a
# 1500s time cap so a single host can't run unbounded. Behind a VPN the DNS
# lookups and untimed run are especially costly.
src = must_replace(
    src,
    'command = f"nikto -h {target}"',
    'command = f"nikto -h {target} -nolookup -maxtime 1500"',
    "nikto endpoint command",
)
# The fan-out workflow (execute_nikto_scan) builds its own bare nikto command,
# separate from the endpoint above — timebox it too, or one workflow call can
# run nikto unbounded.
src = must_replace(
    src,
    "cmd_parts = ['nikto', '-h', target]",
    "cmd_parts = ['nikto', '-h', target, '-nolookup', '-maxtime', '1500']",
    "nikto workflow command",
)
# Multi-tool workflows cap concurrency at 5; raise to 10 so more tools run at
# once (they are mostly network-latency-bound, so this fills the VPN tunnel).
src = must_replace(
    src,
    "max_workers=min(len(selected_tools), 5)",
    "max_workers=min(len(selected_tools), 10)",
    "workflow parallelism",
)
# Conservative default thread counts.
src = must_replace(src, 'base_command += " --threads=5"',
                   'base_command += " --threads=20"', "gobuster threads")
src = must_replace(src, "sqlmap --batch --level 3 --risk 2 --threads 5",
                   "sqlmap --batch --level 3 --risk 2 --threads 10", "sqlmap threads")

# --- 4. don't write an unbounded log file inside the container by default ----
src = must_replace(
    src,
    "logging.FileHandler('hexstrike.log')",
    '*([logging.FileHandler(os.environ["HEXSTRIKE_LOG_FILE"])] '
    'if os.environ.get("HEXSTRIKE_LOG_FILE") else [])',
    "hexstrike.log file handler",
)

open(path, "w").write(src)
print("patch-server: patched %s (timeout=900; un-listed %s; throughput tuned)"
      % (path, ", ".join(DEAD)))
