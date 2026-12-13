"""Deterministic stdio LSP fixture for Quiver's real client integration test."""
import json
import re
import sys
from urllib.parse import urlsplit

documents = {}

# Explicit fixture identities, not a search for matching names in open
# files. The same spelling in shadow.qv denotes an independent binding.
CROSS_DOCUMENTS = {"definition.qv", "reference.qv"}


def role(uri):
    return urlsplit(uri).path.rsplit("/", 1)[-1]


def symbol(uri):
    return "linked" if role(uri) in CROSS_DOCUMENTS | {"shadow.qv"} else "foo"


def binding_documents(uri):
    if role(uri) not in CROSS_DOCUMENTS:
        return [uri]
    return sorted((candidate for candidate in documents
                   if role(candidate) in CROSS_DOCUMENTS),
                  key=lambda candidate: (role(candidate) != "definition.qv", candidate))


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


def ranges(text, name="foo"):
    out = []
    for number, line in enumerate(text.splitlines()):
        for match in re.finditer(rf"\b{re.escape(name)}\b", line):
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
    elif method == "textDocument/didClose":
        documents.pop(params["textDocument"]["uri"], None)
    elif method in ("textDocument/definition", "textDocument/documentHighlight", "textDocument/references"):
        uri = params["textDocument"]["uri"]
        found = ranges(documents[uri], symbol(uri))
        pos = params["position"]
        valid = any(r["start"]["line"] == pos["line"] and
                    r["start"]["character"] <= pos["character"] < r["end"]["character"]
                    for r in found)
        result = None
        if valid:
            candidates = binding_documents(uri)
            if method == "textDocument/definition":
                target = candidates[0]
                definition = ranges(documents[target], symbol(target))[0]
                result = [{"targetUri": target, "targetRange": definition,
                           "targetSelectionRange": definition}]
            elif method == "textDocument/documentHighlight":
                result = [{"range": r, "kind": 1} for r in found]
            else:
                result = [{"uri": target, "range": r}
                          for target in candidates
                          for r in ranges(documents[target], symbol(target))]
        send(message_id, result)
    elif method == "exit":
        break
    elif message_id is not None:
        send(message_id, None)
