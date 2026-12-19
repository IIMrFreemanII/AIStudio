#!/usr/bin/env python3
"""A persistent stdio MCP client for scripted app checks (smoke, coverage), standard library only.

    from mcp_client import MCPClient
    with MCPClient.from_project(root) as client:        # the server .mcp.json registers
        print(client.tool("apps"))                        # structured result, raises on error
        result = client.call("capture", session=s)        # full result: content, isError

As a script it reads newline-delimited {"tool": ..., "arguments": {...}} requests on stdin and
prints each full result as one JSON line:

    python3 mcp_client.py [--root DIR] [--server NAME | --command CMD ...] [--list-tools]

Keep one client for a whole check: closing it ends the server and the sessions it launched.
"""
import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path


class MCPError(RuntimeError):
    """A tool call that returned isError: `code`, `message` and the structured detail."""

    def __init__(self, tool, detail):
        self.tool, self.detail = tool, detail
        self.code = detail.get("code") if isinstance(detail, dict) else None
        message = detail.get("message") if isinstance(detail, dict) else None
        super().__init__(f"{tool}: {self.code or 'error'}: {message or str(detail)[:300]}")


def _expand(text, root):
    """${VAR:-default} and ${VAR} as a shell would, with CLAUDE_PROJECT_DIR set to the project root."""
    env = dict(os.environ, CLAUDE_PROJECT_DIR=str(root))
    def replace(match):
        name, default = match.group(1), match.group(3)
        return env.get(name) or (default if default is not None else "")
    return re.sub(r"\$\{(\w+)(:-([^}]*))?\}", replace, text)


def server_command(root, name=None):
    """The command line of a stdio server registered in ROOT/.mcp.json (the first one, or NAME).

    NAME may instead be an entry in .mcp.json's own shape, {"command": …, "args": […], "env": {…}},
    for a project whose server comes from elsewhere (an app on MetalGraphics gets it from the
    library's Claude plugin: {"command": "${CLAUDE_PROJECT_DIR}/../MetalGraphics/ClaudePlugin/scripts/mcp-server.sh"}).
    """
    root = Path(root).resolve()
    if isinstance(name, dict):
        entry = name
    else:
        config = json.loads((root / ".mcp.json").read_text())
        servers = config.get("mcpServers", {})
        if not servers:
            raise SystemExit(f"{root}/.mcp.json registers no servers")
        if name is None:
            name = next(iter(servers))
        if name not in servers:
            raise SystemExit(f"{root}/.mcp.json has no server {name!r} (has {', '.join(servers)})")
        entry = servers[name]
    command = _expand(entry["command"], root)
    if not os.path.isabs(command) and ("/" in command):
        command = str((root / command).resolve())
    return [command, *[_expand(a, root) for a in entry.get("args", [])]], {
        k: _expand(v, root) for k, v in entry.get("env", {}).items()}


def find_project():
    """The nearest folder holding .mcp.json, above this file or else above the cwd."""
    for start in (Path(__file__).resolve().parent, Path.cwd().resolve()):
        for folder in (start, *start.parents):
            if (folder / ".mcp.json").exists():
                return folder
    raise SystemExit("no .mcp.json above this script or the working directory")


class MCPClient:
    PROTOCOL = "2025-11-25"

    def __init__(self, command=None, env=None, cwd=None, name="automation-first client"):
        """`command`: the server's command line (a list), one executable path, or None for the
        server the nearest .mcp.json registers (searched from this file's folder, then the cwd)."""
        if command is None:
            root = find_project()
            command, env = server_command(root)
            cwd = cwd or str(root)
        elif isinstance(command, (str, Path)):
            command = [command]
        self.process = subprocess.Popen(
            [str(c) for c in command], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            text=True, bufsize=1, cwd=cwd, env=dict(os.environ, **(env or {})))
        self.sequence = 0
        self.server = self.rpc("initialize", {
            "protocolVersion": self.PROTOCOL, "capabilities": {},
            "clientInfo": {"name": name, "version": "1"}})
        self._send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    @classmethod
    def from_project(cls, root, server=None):
        command, env = server_command(root, server)
        return cls(command, env=env, cwd=str(Path(root).resolve()))

    def _send(self, message):
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def rpc(self, method, params):
        self.sequence += 1
        self._send({"jsonrpc": "2.0", "id": self.sequence, "method": method, "params": params})
        while True:
            line = self.process.stdout.readline()
            if not line:
                raise RuntimeError("MCP server disconnected")
            response = json.loads(line)
            if "id" not in response:      # a notification from the server: skip it
                continue
            if response["id"] != self.sequence:
                raise RuntimeError(f"unexpected MCP response id {response['id']}")
            if "error" in response:
                raise RuntimeError(response["error"])
            return response["result"]

    def tools(self):
        return self.rpc("tools/list", {}).get("tools", [])

    def call(self, tool, **arguments):
        """The full MCP result: structuredContent, content (images), isError."""
        return self.rpc("tools/call", {"name": tool, "arguments": arguments})

    def tool(self, tool, **arguments):
        """The structured result; raises MCPError when the call failed."""
        result = self.call(tool, **arguments)
        if result.get("isError"):
            raise MCPError(tool, result.get("structuredContent") or result.get("content"))
        return result.get("structuredContent") or {}

    def close(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.process.terminate()
                self.process.wait(timeout=5)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=Path.cwd(), help="project root holding .mcp.json")
    parser.add_argument("--server", help="server name in .mcp.json (default: the first)")
    parser.add_argument("--command", nargs=argparse.REMAINDER, help="run this server command instead")
    parser.add_argument("--list-tools", action="store_true", help="print the server's tools and exit")
    args = parser.parse_args()
    client = MCPClient(args.command) if args.command else MCPClient.from_project(args.root, args.server)
    with client:
        if args.list_tools:
            for tool in client.tools():
                print(f"{tool['name']}: {tool.get('description', '').splitlines()[0] if tool.get('description') else ''}")
            return
        for line in sys.stdin:
            if not line.strip():
                continue
            request = json.loads(line)
            print(json.dumps(client.call(request["tool"], **request.get("arguments", {}))), flush=True)


if __name__ == "__main__":
    main()
