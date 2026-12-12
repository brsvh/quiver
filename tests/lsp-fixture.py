"""Deterministic stdio LSP fixture for Quiver's real client integration test."""
import json
import re
import sys

documents = {}


def receive():
    headers = {}
    while line := sys.stdin.buffer.readline():
        if not line.strip():
            return json.loads(sys.stdin.buffer.read(int(headers[b"content-length"])))
        key, value = line.split(b":", 1)
        headers[key.lower()] = value.strip()
    return None


def send(message_id, result):
    body = json.dumps({"jsonrpc": "2.0", "id": message_id, "result": result}).encode()
    sys.stdout.buffer.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
    sys.stdout.buffer.flush()


def column(text):
    return len(text.encode("utf-16-le")) // 2


def ranges(text):
    out = []
    for number, line in enumerate(text.splitlines()):
        for match in re.finditer(r"\bfoo\b", line):
            out.append(
                {
                    "start": {"line": number, "character": column(line[:match.start()])},
                    "end": {"line": number, "character": column(line[:match.end()])},
                }
            )
    return out


while message := receive():
    method = message.get("method")
    params = message.get("params") or {}
    message_id = message.get("id")
    if method == "initialize":
        # Omit positionEncoding: the protocol default must be UTF-16.
        send(message_id, {"capabilities": {
            "textDocumentSync": {"openClose": True, "change": 1},
            "definitionProvider": True,
            "documentHighlightProvider": True,
            "referencesProvider": True,
        }})
    elif method == "textDocument/didOpen":
        doc = params["textDocument"]
        documents[doc["uri"]] = doc["text"]
    elif method == "textDocument/didChange":
        documents[params["textDocument"]["uri"]] = params["contentChanges"][-1]["text"]
    elif method in ("textDocument/definition", "textDocument/documentHighlight", "textDocument/references"):
        uri = params["textDocument"]["uri"]
        found = ranges(documents[uri])
        pos = params["position"]
        valid = any(r["start"]["line"] == pos["line"] and
                    r["start"]["character"] <= pos["character"] < r["end"]["character"]
                    for r in found)
        result = None
        if valid:
            if method == "textDocument/definition":
                result = [{"targetUri": uri, "targetRange": found[0],
                           "targetSelectionRange": found[0]}]
            elif method == "textDocument/documentHighlight":
                result = [{"range": r, "kind": 1} for r in found]
            else:
                result = [{"uri": uri, "range": r} for r in found]
        send(message_id, result)
    elif method == "exit":
        break
    elif message_id is not None:
        send(message_id, None)
