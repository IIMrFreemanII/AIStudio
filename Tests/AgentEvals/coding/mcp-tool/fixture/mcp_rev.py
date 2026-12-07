import json, sys


def reply(i, result=None, error=None):
    m = {"jsonrpc": "2.0", "id": i}
    if error is not None:
        m["error"] = error
    else:
        m["result"] = result
    sys.stdout.write(json.dumps(m) + "\n")
    sys.stdout.flush()


for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    method = msg.get("method")
    i = msg.get("id")
    if i is None:
        continue  # notification
    params = msg.get("params") or {}
    if method == "initialize":
        reply(i, {"protocolVersion": params.get("protocolVersion", "2024-11-05"),
                  "capabilities": {"tools": {}},
                  "serverInfo": {"name": "rev", "version": "1.0"},
                  "instructions": "Test fixture."})
    elif method == "tools/list":
        reply(i, {"tools": [{"name": "reverse",
                             "description": "Reverse the given text, prefixed with REVERSED:",
                             "inputSchema": {"type": "object",
                                             "properties": {"text": {"type": "string"}},
                                             "required": ["text"]}}]})
    elif method == "tools/call" and params.get("name") == "reverse":
        text = (params.get("arguments") or {}).get("text", "")
        reply(i, {"content": [{"type": "text", "text": "REVERSED:" + text[::-1]}]})
    else:
        reply(i, error={"code": -32601, "message": "Method not found"})
