"""Tiny read-only S3 server with a sample library, for testing the iPad app.

    python3 test/fake_s3.py            # http://127.0.0.1:9099, bucket "reos"

It checks every SigV4 signature itself (key ID "test-key", key "test-secret")
and refuses anything but GET, so a write from the app would show up as an error.
Requests are logged to stdout.
"""
import datetime, hashlib, hmac, json, struct, sys, time, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, quote, unquote, urlsplit
from xml.sax.saxutils import escape

KEY, SECRET, BUCKET, PORT = "test-key", "test-secret", "reos", 9099
LIST_DELAY = 0.25  # seconds a page, like a real bucket over the internet
PAGE_SIZE = 7  # small, so the app has to follow continuation tokens


def pdf(pages):
    objs, kids = [], []
    objs += ["<< /Type /Catalog /Pages 2 0 R >>", None, "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>"]
    for lines in pages:
        text = "BT /F1 13 Tf 72 720 Td 18 TL " + " ".join("(%s) Tj T*" % l.replace("(", "\\(").replace(")", "\\)") for l in lines) + " ET"
        objs.append("<< /Length %d >>\nstream\n%s\nendstream" % (len(text), text))
        objs.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents %d 0 R /Resources << /Font << /F1 3 0 R >> >> >>" % len(objs))
        kids.append("%d 0 R" % len(objs))
    objs[1] = "<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join(kids), len(kids))
    out, offsets = b"%PDF-1.4\n", []
    for i, o in enumerate(objs, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (i, o.encode())
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1) + b"".join(b"%010d 00000 n \n" % o for o in offsets)
    return out + b"trailer << /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF" % (len(objs) + 1, xref)


def png(w, h):
    row = lambda y: b"\0" + b"".join(bytes((40 + x * 200 // w, 110, 230 - y * 150 // h)) for x in range(w))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(b"".join(row(y) for y in range(h)))) + chunk(b"IEND", b"")


def library(added=False):
    f = {}
    day = lambda n: (datetime.date.today() + datetime.timedelta(n)).isoformat()
    def thread(id, title, question="", status="active", parent=None):
        f[f"threads/{id}/meta.json"] = dict(id=id, title=title, question=question, status=status, createdAt=f"2026-0{len(f) % 9 + 1}-01T00:00:00.000Z", updatedAt="2026-12-01T00:00:00.000Z", parentId=parent)
    def paper(thread, id, title, authors, date, cat, status="unread", rating=None, pages=2, **extra):
        base = f"threads/{thread}/papers/{id}/"
        f[base + "meta.json"] = dict(id="p" + id.replace(".", ""), arxivId=id, title=title, authors=authors, abstract="", publishedDate=date, categories=[cat], tags=[], readingStatus=status, rating=rating, arxivUrl=f"https://arxiv.org/abs/{id}", addedAt=date + "T00:00:00.000Z", links=[], **extra)
        if pages:
            f[base + "paper.pdf"] = pdf([[f"{title.replace('$', '')} - page {n + 1}", ""] + [f"Line {i} of the sample text on page {n + 1}." for i in range(1, 30)] for n in range(pages)])
        return base
    thread("inbox", "Inbox")
    thread("t1", "Vision-language-action models", "Which design choices carry over to a new robot arm?")
    thread("t2", "Action representations", "Tokens, chunks, diffusion or flow?", parent="t1")
    thread("t3", "Foundations", "Which core papers are worth re-reading?")
    thread("t4", "Old survey", status="archived")
    a = paper("t3", "1706.03762", "Attention Is All You Need", ["Ashish Vaswani", "Noam Shazeer", "Niki Parmar", "Jakob Uszkoreit"], "2017-06-12", "cs.CL", "read", 5, pages=4)
    f[a + "summary.md"] = """---
topics: [transformers, attention]
domains: [nlp]
keywords: [self-attention, "multi-head"]
---
# Attention Is All You Need

Builds a translation model from attention alone.

## What it does

Each token looks at every other token:

$$
\\mathrm{Attention}(Q,K,V) = \\mathrm{softmax}\\left(\\frac{QK^T}{\\sqrt{d_k}}\\right)V
$$

![Figure 1](figures/fig-1.png)
*The model, with $N=6$ layers per side.*

| Model | EN-DE BLEU |
|---|---|
| Transformer | 28.4 |

<script>document.title='pwned';document.body.textContent='SCRIPT RAN'</script>
<img src="x" onerror="document.body.textContent='HANDLER RAN'">
"""
    f[a + "figures/fig-1.png"] = png(480, 220)
    f[a + "notes.md"] = "Re-read section 3.2."
    f[a + "highlights.json"] = [dict(id="h1", text="Line 3", createdAt="", areas=[dict(page=1, x=72 / 612, y=(792 - 720 + 18 * 4 - 11) / 792, width=0.42, height=15 / 792)])]
    f[a + "chats/c1.jsonl"] = '{"role":"user","content":"private chat"}\n'
    paper("t1", "2406.09246", "OpenVLA: An Open-Source Vision-Language-Action Model", ["Moo Jin Kim", "Karl Pertsch"], "2024-06-13", "cs.RO", "reading", 4, queuedAt="2026-12-01T00:00:00.000Z", dueDate=day(0))
    paper("t1", "2410.24164", "$\\pi_0$: A Vision-Language-Action Flow Model for General Robot Control", ["Kevin Black", "Noah Brown"], "2024-10-31", "cs.LG")
    paper("t2", "2303.04137", "Diffusion Policy: Visuomotor Policy Learning via Action Diffusion", ["Cheng Chi", "Zhenjia Xu"], "2023-03-07", "cs.RO", "skimmed", 5, queuedAt="2026-12-02T00:00:00.000Z", dueDate=day(-2))
    paper("inbox", "2106.09685", "LoRA: Low-Rank Adaptation of Large Language Models", ["Edward J. Hu"], "2021-06-17", "cs.CL", queuedAt="2026-12-03T00:00:00.000Z")
    paper("inbox", "web-1a2b", "A blog post saved as a paper", [], "2025-01-01", "web", pages=0, sourceUrl="https://example.com/post")
    f["threads/t1/notes/n1.md"] = """---
title: "How the \\"action heads\\" compare"
createdAt: 2026-12-10T00:00:00.000Z
updatedAt: 2026-12-18T00:00:00.000Z
---

[OpenVLA](paper:2406.09246) turns actions into tokens, while [pi zero](paper:2410.24164) uses flow matching. [Gone](paper:9999.1) is not in the library.
"""
    if added:
        paper("t1", "2501.00001", "Added on the Mac just now", ["New Author"], day(0), "cs.RO", queuedAt="2026-12-04T00:00:00.000Z", dueDate=day(1))
    f["_reos/external-changes.json"] = dict(updatedAt="", source="test")
    return {k: v if isinstance(v, bytes) else (v if isinstance(v, str) else json.dumps(v, ensure_ascii=False)).encode() for k, v in f.items()}


FILES = library()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body, kind="application/xml", headers={}):
        self.send_response(status)
        for k, v in {"Content-Type": kind, "Content-Length": str(len(body)), **headers}.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def error(self, status, code):
        self.reply(status, f"<Error><Code>{code}</Code><Message>{code}</Message></Error>".encode())

    def signature_error(self):
        try:
            fields = dict(p.strip().split("=", 1) for p in self.headers["Authorization"].split(" ", 1)[1].split(","))
            key, day, region, service, _ = fields["Credential"].split("/")
        except Exception:
            return "AccessDenied"
        if key != KEY:
            return "InvalidAccessKeyId"
        url = urlsplit(self.path)
        enc = lambda s: quote(s, safe="-._~")
        query = "&".join(sorted(f"{enc(k)}={enc(v)}" for k, v in parse_qsl(url.query, keep_blank_values=True)))
        headers = "".join(f"{h}:{self.headers[h].strip()}\n" for h in fields["SignedHeaders"].split(";"))
        path = "/".join(enc(unquote(p)) for p in url.path.split("/"))
        canonical = "\n".join([self.command, path, query, headers, fields["SignedHeaders"], self.headers["x-amz-content-sha256"]])
        scope = f"{day}/{region}/{service}/aws4_request"
        to_sign = "\n".join(["AWS4-HMAC-SHA256", self.headers["x-amz-date"], scope, hashlib.sha256(canonical.encode()).hexdigest()])
        k = ("AWS4" + SECRET).encode()
        for part in (day, region, service, "aws4_request"):
            k = hmac.new(k, part.encode(), hashlib.sha256).digest()
        good = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
        return None if hmac.compare_digest(good, fields["Signature"]) else "SignatureDoesNotMatch"

    def do_GET(self):
        if self.path == "/_test/add-paper":  # what the Mac app does while the iPad is open
            FILES.update(library(added=True))
            return self.reply(200, b"ok")
        bad = self.signature_error()
        if bad:
            return self.error(403, bad)
        url = urlsplit(self.path)
        bucket, _, key = unquote(url.path).lstrip("/").partition("/")
        if bucket != BUCKET:
            return self.error(404, "NoSuchBucket")
        if key:
            if key not in FILES:
                return self.error(404, "NoSuchKey")
            return self.reply(200, FILES[key], "application/octet-stream")
        time.sleep(LIST_DELAY)
        q = dict(parse_qsl(url.query))
        keys = sorted(k for k in FILES if k.startswith(q.get("prefix", "")) and k > q.get("continuation-token", ""))
        page = keys[: min(PAGE_SIZE, int(q.get("max-keys", 1000)))]
        more = f"<NextContinuationToken>{escape(page[-1])}</NextContinuationToken>" if len(page) < len(keys) else ""
        items = "".join(f"<Contents><Key>{escape(k)}</Key><LastModified>2026-12-01T00:00:00.000Z</LastModified><ETag>&quot;{hashlib.md5(FILES[k]).hexdigest()}&quot;</ETag><Size>{len(FILES[k])}</Size></Contents>" for k in page)
        self.reply(200, f'<?xml version="1.0"?><ListBucketResult>{more}{items}</ListBucketResult>'.encode())

    def refuse(self):
        print("WRITE REFUSED", flush=True)
        self.error(403, "AccessDenied")

    do_PUT = do_POST = do_DELETE = refuse


if __name__ == "__main__":
    print(f"http://127.0.0.1:{PORT}  bucket={BUCKET}  key={KEY}  secret={SECRET}", flush=True)
    sys.stderr = sys.stdout
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
