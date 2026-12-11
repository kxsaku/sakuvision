#!/usr/bin/env python3
"""SakuVision tools for the voice Claude (an MCP server on stdin/stdout): look, switch_model.

Claude gets no picture with a question. When the conversation shows Brandon wants it to
look, it calls `look`, which fetches the newest picture the phone already uploaded to the
SakuVision server (127.0.0.1, token auth) and returns it as an image.

Plain JSON-RPC over newline-delimited stdio; no third-party packages.
"""
import base64
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

STATE = Path(os.environ.get("SAKUVISION_STATE", Path.home() / ".sakuvision"))
PORT = int(os.environ.get("SAKUVISION_PORT", "18790"))
TOKEN = (STATE / "token").read_text().strip()

TOOL = {
    "name": "look",
    "description": (
        "See what Brandon is looking at right now through his glasses camera (or his iPhone "
        "camera if he chose it). Call this ONLY when answering needs his view: he refers to "
        "something in front of him ('this', 'that', 'what is it', 'read this', 'does this look "
        "right', 'what am I looking at') or the question cannot be answered without seeing. "
        "Never call it for general questions (time, weather, messages, facts, his homelab). "
        "Default (sharp=false) returns the newest video frame instantly. sharp=true asks the "
        "glasses for a full still photo: several seconds slower and the glasses make a shutter "
        "sound, so use it only when fine detail matters (small print, labels, serial numbers) "
        "or the instant frame was too blurry."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "sharp": {"type": "boolean", "description": "Take a full still photo (slower, shutter sound)."}
        },
    },
    # Loaded up front, not through tool search (search cost an extra step on the first look).
    "_meta": {"anthropic/alwaysLoad": True},
}

MODEL_TOOL = {
    "name": "switch_model",
    "description": (
        "Switch which Claude model answers Brandon, in place: same conversation, same memory, no "
        "restart. Use when he asks to switch/change/use a model ('switch to Sonnet', 'use Opus', "
        "'use the fastest one' = haiku, 'the smartest' = opus). Pass an alias (opus, sonnet, haiku, "
        "fable; each means the newest of that family) or a full model id. Call with no model to "
        "report the current one. After switching, confirm in one short sentence."
    ),
    "inputSchema": {"type": "object", "properties": {"model": {"type": "string"}}},
    "_meta": {"anthropic/alwaysLoad": True},
}


LOCATION_TOOL = {
    "name": "location",
    "description": (
        "Brandon's real location from his iPhone (GPS) and Apple Maps. Call ONLY when the question needs where "
        "he is: 'where am I', what's nearby/around here, how far/how long to get somewhere, directions, local "
        "weather, what building or place he is looking at (combine with look). Never call it otherwise. Actions: "
        "where (address, city, coordinates, accuracy, heading, speed); nearby (query like 'coffee', 'gas station', "
        "'Target'; optional radius in meters, default 2000; returns name, address, distance, phone, website); "
        "route (destination = a place name or address; mode walk, drive or transit; returns travel time and "
        "distance); weather (current + today and tomorrow). Opening hours and reviews are NOT included: get them "
        "with a web search by business NAME and CITY only (never coordinates or his street address), prefer the "
        "business's own site, compare with one other current listing, mention holidays or disagreement, and offer "
        "the phone number. A building or place identification is a guess: say so."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "action": {"type": "string", "enum": ["where", "nearby", "route", "weather"]},
            "query": {"type": "string", "description": "nearby: what to look for"},
            "radius": {"type": "number", "description": "nearby: search radius in meters"},
            "destination": {"type": "string", "description": "route: place name or address"},
            "mode": {"type": "string", "enum": ["walk", "drive", "transit"], "description": "route: how he travels"},
        },
        "required": ["action"],
    },
    "_meta": {"anthropic/alwaysLoad": True},
}


def location_call(args: dict) -> dict:
    url = f"http://127.0.0.1:{PORT}/internal/location"
    req = urllib.request.Request(url, data=json.dumps(args).encode(), method="POST",
                                 headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            body = json.loads(r.read().decode(errors="replace") or "{}")
    except Exception as e:
        return {"content": [{"type": "text", "text": f"Location unavailable: {e}"}], "isError": True}
    if not body.get("ok"):
        return {"content": [{"type": "text", "text": "Location unavailable: " + str(body.get("error") or "unknown")
                             + ". Tell him in one short sentence."}], "isError": True}
    body.pop("ok", None)
    return {"content": [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]}


def fetch(sharp: bool) -> dict:
    url = f"http://127.0.0.1:{PORT}/internal/look?sharp={'1' if sharp else '0'}"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            body = r.read()
            note = r.headers.get("X-SakuVision-Note", "")
            if r.headers.get("Content-Type", "").startswith("image/"):
                content = [{"type": "image", "data": base64.b64encode(body).decode(), "mimeType": "image/jpeg"}]
                if note:
                    content.append({"type": "text", "text": note})
                return {"content": content}
            return {"content": [{"type": "text", "text": body.decode(errors="replace")}]}
    except urllib.error.HTTPError as e:
        return {"content": [{"type": "text", "text": e.read().decode(errors="replace") or str(e)}], "isError": True}
    except Exception as e:  # server down, timeout
        return {"content": [{"type": "text", "text": f"Camera unavailable: {e}"}], "isError": True}


def model_call(model: str) -> dict:
    url = f"http://127.0.0.1:{PORT}/internal/model"
    data = json.dumps({"model": model}).encode() if model else None
    req = urllib.request.Request(url, data=data, method="POST" if model else "GET",
                                 headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return {"content": [{"type": "text", "text": r.read().decode(errors="replace")}]}
    except urllib.error.HTTPError as e:
        return {"content": [{"type": "text", "text": e.read().decode(errors="replace") or str(e)}], "isError": True}
    except Exception as e:
        return {"content": [{"type": "text", "text": f"Model switch unavailable: {e}"}], "isError": True}


def reply(mid, result=None, error=None) -> None:
    msg = {"jsonrpc": "2.0", "id": mid}
    if error is not None:
        msg["error"] = error
    else:
        msg["result"] = result
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def main() -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            m = json.loads(line)
        except ValueError:
            continue
        method, mid = m.get("method"), m.get("id")
        if mid is None:          # notification
            continue
        if method == "initialize":
            ver = (m.get("params") or {}).get("protocolVersion") or "2025-06-18"
            reply(mid, {"protocolVersion": ver, "capabilities": {"tools": {}},
                        "serverInfo": {"name": "sakuvision", "version": "1.0"}})
        elif method == "tools/list":
            reply(mid, {"tools": [TOOL, MODEL_TOOL, LOCATION_TOOL]})
        elif method == "tools/call":
            p = m.get("params") or {}
            args = p.get("arguments") or {}
            if p.get("name") == "look":
                reply(mid, fetch(bool(args.get("sharp"))))
            elif p.get("name") == "location":
                reply(mid, location_call(args))
            elif p.get("name") == "switch_model":
                reply(mid, model_call(str(args.get("model") or "").strip()))
            else:
                reply(mid, error={"code": -32602, "message": "unknown tool"})
        elif method == "ping":
            reply(mid, {})
        else:
            reply(mid, error={"code": -32601, "message": "method not found"})


if __name__ == "__main__":
    main()
