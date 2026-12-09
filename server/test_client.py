#!/usr/bin/env python3
"""Fake phone: exercises the SakuVision server end to end and prints latencies.

usage: test_client.py ws://127.0.0.1:18790/ws TOKEN [image.jpg]
"""
import asyncio
import base64
import json
import sys
import time
import uuid

import aiohttp


async def ask(ws, text, use_frame=False, cancel_after=None):
    tid = uuid.uuid4().hex
    t0 = time.monotonic()
    await ws.send_json({"t": "ask", "id": tid, "text": text, "useFrame": use_frame})
    first = None
    says = []
    async for m in ws:
        j = json.loads(m.data)
        if j.get("id") not in (tid, None):
            continue
        if j["t"] == "say":
            if first is None:
                first = time.monotonic() - t0
            says.append(j["text"])
            if cancel_after and len(says) >= cancel_after:
                await ws.send_json({"t": "cancel", "id": tid})
                await asyncio.sleep(1.5)
                print(f"  CANCELLED after {len(says)} sentence(s) at {time.monotonic()-t0:.2f}s")
                return
        elif j["t"] == "working":
            print(f"  working: {j['what']} at {time.monotonic()-t0:.2f}s")
        elif j["t"] in ("done", "error"):
            print(f"  {j['t']}: first_say={first and round(first, 2)}s total={time.monotonic()-t0:.2f}s "
                  f"server firstMs={j.get('firstMs')}")
            for s in says:
                print("   >", s)
            if j["t"] == "error":
                print("   ERR", j["text"])
            return


async def main():
    url, token = sys.argv[1], sys.argv[2]
    img = sys.argv[3] if len(sys.argv) > 3 else None
    async with aiohttp.ClientSession() as s:
        async with s.ws_connect(url, headers={"Authorization": f"Bearer {token}"}) as ws:
            print("ready:", (await ws.receive_json()))
            await ws.send_json({"t": "hello", "app": "test", "build": "0", "device": "fake",
                                "profileExpires": "2026-12-15T00:00:00Z"})
            print("1) warm-up text question")
            await ask(ws, "Hey, are you there? One short sentence.")
            if img:
                await ws.send_json({"t": "frame", "src": "glasses",
                                    "jpeg": base64.b64encode(open(img, "rb").read()).decode()})
                print("2) image question")
                await ask(ws, "What is this?", use_frame=True)
                print("3) follow-up (context kept?)")
                await ask(ws, "What number was on it?")
            print("4) tool question")
            await ask(ws, "How many docker containers are running on this server right now?")
            print("5) barge-in")
            await ask(ws, "Tell me a long story about a lighthouse keeper, at least ten sentences.",
                      cancel_after=2)
            print("6) after barge-in")
            await ask(ws, "Say just: ready.")


asyncio.run(main())
