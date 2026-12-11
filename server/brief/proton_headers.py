#!/usr/bin/env python3
"""Print recent Proton Mail messages (via the local Proton Bridge IMAP) as compact text for the brief:
date | from | subject | first ~250 chars. Read-only (EXAMINE, BODY.PEEK). Usage: proton_headers.py HOURS"""
import imaplib, ssl, sys, email, email.header, email.utils, time, re
from pathlib import Path
hours = float(sys.argv[1]) if len(sys.argv) > 1 else 18
d = Path.home() / ".proton_export"
user = (d / "user.txt").read_text().strip(); pw = (d / "bridge_password.txt").read_text().strip()
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
M = imaplib.IMAP4("127.0.0.1", 1143); M.starttls(ssl_context=ctx); M.login(user, pw)
M.select("INBOX", readonly=True)
since = time.strftime("%d-%b-%Y", time.gmtime(time.time() - hours * 3600 - 86400))
_, ids = M.search(None, "SINCE", since)
cut = time.time() - hours * 3600
def dec(s): return str(email.header.make_header(email.header.decode_header(s or "")))
out = []
for i in ids[0].split()[-80:]:
    _, data = M.fetch(i, "(BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)] BODY.PEEK[TEXT]<0.1500>)")
    hdr = email.message_from_bytes(data[0][1]); body = data[1][1] if len(data) > 1 and isinstance(data[1], tuple) else b""
    try: ts = email.utils.parsedate_to_datetime(hdr["Date"]).timestamp()
    except Exception: ts = time.time()
    if ts < cut: continue
    txt = re.sub(r"<[^>]+>", " ", body.decode("utf-8", "replace")); txt = re.sub(r"=\r?\n|\s+", " ", txt)[:250]
    out.append(f"- {time.strftime('%Y-%m-%d %H:%M', time.localtime(ts))} | {dec(hdr['From'])[:80]} | {dec(hdr['Subject'])[:120]} | {txt}")
M.logout()
print("\n".join(out) if out else "(no Proton mail in that window)")
