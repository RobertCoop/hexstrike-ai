#!/usr/bin/env python3
"""Build-time patch of the MCP Python SDK (FastMCP) inside /opt/hexstrike-venv.

FastMCP's func_metadata.call_fn_with_arg_validation runs SYNC tool functions
directly on the asyncio event loop (`return fn(**args)`). Every HexStrike MCP
tool is synchronous and makes a blocking HTTP call to the Flask backend, so a
single tool call freezes the entire MCP server for its whole duration — health
checks fail, no other tool call can run, and a long call wedges the reused
session. Offload the sync call to a worker thread so the loop stays free.
"""
import glob
import sys
import shutil
import py_compile

matches = glob.glob(
    "/opt/hexstrike-venv/lib/python3.*/site-packages/mcp/server/fastmcp/utilities/func_metadata.py"
)
if not matches:
    sys.exit("patch-mcp-sdk: func_metadata.py not found under /opt/hexstrike-venv")
path = matches[0]
src = open(path, encoding="utf-8").read()

if "anyio.to_thread.run_sync" in src:
    print("patch-mcp-sdk: already patched")
    sys.exit(0)

OLD = "        else:\n            return fn(**arguments_parsed_dict)\n"
NEW = ("        else:\n"
       "            import anyio\n"
       "            return await anyio.to_thread.run_sync(lambda: fn(**arguments_parsed_dict))\n")
if src.count(OLD) != 1:
    sys.exit("patch-mcp-sdk: expected 1 sync-call site, found %d" % src.count(OLD))

shutil.copy(path, path + ".bak")
open(path, "w", encoding="utf-8").write(src.replace(OLD, NEW, 1))
try:
    py_compile.compile(path, doraise=True)
except py_compile.PyCompileError as e:
    shutil.copy(path + ".bak", path)
    sys.exit("patch-mcp-sdk: compile failed, reverted:\n%s" % e)
print("patch-mcp-sdk: patched %s (sync tools now run off the event loop)" % path)
