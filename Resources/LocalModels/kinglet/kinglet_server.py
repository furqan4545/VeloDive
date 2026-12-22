#!/usr/bin/env python3
"""VeloDive's quick picker: keeps Kinglet-2B (sahilmahendrakar/Kinglet-2B on LiquidAI/d1-2B) and its small gate loaded on 127.0.0.1.

It only SCORES: VeloDive sends what the app in front offers (menus, buttons, apps) and the words, and gets back which line fits and
how sure Kinglet is. It never clicks, types, opens or saves anything, and never logs the words or the screen.
VeloDive starts it itself (KingletClient.swift) through kinglet-server.sh; log: ~/Library/Logs/VeloDive/kinglet-server.log.

GET  /health  {"status": "ok" | "loading" | "failed"}
POST /warm    {"front_app","window_title","focused","candidates":[[id,kind,text,app,detail,tier],...]}  gets a screen ready
POST /pick    the same + "text"  ->  {"best","p","second","fixed":{"@not_yet","@handoff","@none"},"slots":bool,"top":[[id,p]…5],"ms":{...}}
The system actions and the lines that need free text are OpenDive's own (MIT), added here so the list reads as Kinglet learned it.
"""
import hashlib, json, os, sys, threading, time
from collections import OrderedDict
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.expanduser(os.environ.get("KINGLET_ROOT", "~/models/kinglet"))
PORT = int(os.environ.get("VELODIVE_KINGLET_PORT", "9933"))
os.environ.update(HF_HOME=ROOT + "/hf", FASTCU_HOME=ROOT + "/home", HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
                  HF_HUB_DISABLE_TELEMETRY="1", TOKENIZERS_PARALLELISM="false")
sys.path.insert(0, ROOT + "/opendive"); sys.dont_write_bytecode = True
state = {"status": "loading"}
lock = threading.Lock()
SMALL = BIG = SYSTEM = ROUTES = C = None
LAST = {}        # the last pick's score for every option (one request at a time)


def load():
    global SMALL, BIG, SYSTEM, ROUTES, C
    import torch
    from fastcu.live import brain as Br, routes as R
    from fastcu.mac import convert as CV
    from fastcu.posttrain.model import make_base_picker, adapter_dir
    from fastcu import schema
    C = schema
    os.chdir(os.environ["FASTCU_HOME"])
    Br.check_whenbig_adapter(Br.WHENBIG_BIG, Br.WHENBIG_SMALL)
    SMALL = Br.BiencWhen(Br.WHENBIG_SMALL, device="cpu", k=16, keep_screens=6).load()
    cache_texts(SMALL.picker.model)
    BIG = Br.D1Which(Br.WHENBIG_BIG, device="mps")
    if os.environ.get("KINGLET_LORA") == "1":
        BIG.load()
    else:                                   # the adapter folded into the base weights: faster, no LoRA layers
        os.environ["FASTCU_QUERY"] = Br.QUERY
        p = make_base_picker("d1-2b", "mps"); p.load()
        Br.apply_merged(p.model, Br.merged_weights(p.model, adapter_dir(Br.WHENBIG_BIG)))
        p.model.eval(); BIG.picker, BIG.merged = p, True
    inner = BIG.picker.score

    def keep_scores(moment):
        global LAST
        LAST = inner(moment)
        return LAST
    BIG.picker.score = keep_scores
    SYSTEM = CV.system_candidates()[0]
    ROUTES = R.overlay
    with lock:
        ctx = context({"front_app": "Finder", "candidates": [[f"x{i}", "menu", f"File > Item {i}", "Finder", "", "change"] for i in range(20)]})
        score(ctx, "open the file"); score(ctx, "scroll down")
    torch.mps.empty_cache()
    state["status"] = "ok"
    print(f"ready on {PORT}, {torch.mps.current_allocated_memory()/1e9:.1f} GB on the GPU", flush=True)


def cache_texts(model, keep=8000):
    """Most lines of a screen (apps, system actions, the app's menus) are the same as last time: encode only the new ones."""
    import torch
    inner, mem = model.embed, OrderedDict()

    def embed(texts, max_len):
        new = [t for t in dict.fromkeys(texts) if (t, max_len) not in mem]
        if new:
            for t, v in zip(new, inner(new, max_len)): mem[(t, max_len)] = v.clone()
        out = torch.stack([mem[(t, max_len)] for t in texts])
        for t in texts: mem.move_to_end((t, max_len))
        while len(mem) > max(keep, len(texts)): mem.popitem(last=False)
        return out
    model.embed = embed


def context(d):
    app = str(d.get("front_app") or "Unknown")
    cands, have = [], set()
    for c in d.get("candidates") or []:
        i, kind, text, own, detail, tier = [str(x or "") for x in c[:6]]
        if i and text and i not in have and kind in C.KINDS:
            have.add(i); cands.append(C.Candidate(id=i, kind=kind, text=text[:120], app=own, detail=detail[:80], tier=tier or "change"))
    for s in SYSTEM:
        if s.id not in have: cands.append(s)
    for cid, text, own, slots, tier, detail in ROUTES(app):
        cands.append(C.Candidate(id=cid, kind="route", text=text, app=own, detail=detail, tier=tier, slots=list(slots)))
    key = hashlib.sha1(json.dumps([app, d.get("window_title"), d.get("focused"), [(c.id, c.text, c.app, c.detail) for c in cands]]).encode()).hexdigest()
    return C.Context(id=key, front_app=app, window_title=str(d.get("window_title") or "")[:200], focused=str(d.get("focused") or "")[:120], candidates=cands)


def wake(ctx):
    """While the person is still talking: read the screen's lines, and wake the graphics part if it has rested
    (its first answer after a few seconds of rest took 860 ms instead of 50, live 22 Dec)."""
    t = time.perf_counter(); r = {"gate": round(SMALL.warm(ctx))}
    if time.time() - used["at"] > 3: score(ctx, "scroll down"); r["kinglet"] = round((time.perf_counter() - t) * 1000)
    return {"ms": r}


used = {"at": 0.0}


def score(ctx, text):
    used["at"] = time.time()
    t0 = time.perf_counter(); row = SMALL.score(ctx, text)
    t1 = time.perf_counter(); b = BIG.score(ctx, text, row["shortlist"]); t2 = time.perf_counter()
    top = sorted(((i, round(float(v), 4)) for i, v in LAST.items() if not i.startswith("@")), key=lambda x: -x[1])[:5]
    best = next((c for c in ctx.candidates if c.id == b["best_cand"]), None)
    return {"best": b["best_cand"], "p": b["best_cand_score"], "second": b.get("second_cand_score") or 0, "fixed": b.get("fixed") or {},
            "slots": bool(best and best.slots), "top": top, "ms": {"gate": round((t1 - t0) * 1000), "kinglet": round((t2 - t1) * 1000)}}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def out(self, o, code=200):
        d = json.dumps(o).encode(); self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)
    def do_GET(self): self.out({"status": state["status"]} if self.path == "/health" else {"error": "no"}, 200 if self.path == "/health" else 404)
    def do_POST(self):
        try: d = json.loads(self.rfile.read(min(int(self.headers.get("Content-Length") or 0), 4_000_000)) or b"{}")
        except ValueError: return self.out({"error": "bad json"}, 400)
        if self.path not in ("/pick", "/warm"): return self.out({"error": "no"}, 404)
        if state["status"] != "ok": return self.out({"error": state["status"]}, 503)
        try:
            with lock:
                ctx = context(d); r = wake(ctx) if self.path == "/warm" else score(ctx, str(d.get("text") or "")[:600])
            self.out(r)
        except Exception as e:
            print("error", type(e).__name__, flush=True); self.out({"error": type(e).__name__}, 500)


def follow_parent():
    """Gone when VeloDive is gone: 4 GB must not stay behind."""
    pid = int(os.environ.get("VELODIVE_PID") or 0)
    while pid:
        time.sleep(4)
        try: os.kill(pid, 0)
        except ProcessLookupError: os._exit(0)
        except OSError: pass


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), H)
    threading.Thread(target=follow_parent, daemon=True).start()
    def go():
        try: load()
        except Exception as e:
            state["status"] = "failed"; print("couldn't load:", type(e).__name__, str(e)[:300], flush=True); os._exit(1)
    threading.Thread(target=go, daemon=True).start()
    srv.serve_forever()
