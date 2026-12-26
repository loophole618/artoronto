"""SNAP: fire several phones at one instant. Part of look_server.py (same port, same Wi-Fi).

Each phone opens GET /snap/link and keeps it open; after the reply line both ends talk in lines of JSON.
  phone -> studio  {"op":"hello","id":..,"device":..,"build":..}
                   {"op":"ping","t0":<phone clock>}                  twice a second: how the phone learns our clock
                   {"op":"state","marker":bool,"az":deg,"dist":m,"rtt_ms":..,"track":..,"body":"whole"|"part"|"none"}
                                                                     body: is the person in its picture, head to feet (build 74 on)
                   {"op":"fire","name":..,"delay":s}  {"op":"reset"}  the buttons on the phone
                   {"op":"snapped","shot":n,"error_ms":..}           how far from the asked instant its photo was
  studio -> phone  {"op":"you","letter":"a"}  {"op":"pong","t0":..,"t":<our clock>}  {"op":"peers","phones":[..],"shots":2}
                   {"op":"go","session":..,"name":..,"shot":n,"shots":2,"at":<our clock>}  {"op":"reset"}
"Fire now" would land whenever Wi-Fi felt like it. "go" names an instant a few seconds ahead instead, on our clock, and every
phone keeps the camera frame nearest to it. Two shots make a set: front + back, a quarter turn, both sides.

Three or four phones standing round the person need one shot only and no turn: start look_server.py with --snap-shots 1.

On the PC: http://localhost:8765/snap (state and a FIRE button), or POST /snap/fire, /snap/reset. Stdlib only.
"""
import datetime, json, re, socket, threading, time

SHOTS = 2
now = time.perf_counter     # time.monotonic only ticks every 15 ms on Windows


def slug(s):
    return re.sub(r"[^a-z0-9]+", "-", str(s).lower()).strip("-")[:32]


class Phone:
    def __init__(self, pid, letter, sock):
        self.id, self.letter, self.sock, self.state, self.lock = pid, letter, sock, {}, threading.Lock()

    def send(self, msg):
        try:
            with self.lock:
                self.sock.sendall(json.dumps(msg).encode() + b"\n")
        except OSError:
            pass            # its own reading thread notices and drops it


class Hub:
    def __init__(self):
        self.lock = threading.RLock()
        self.phones, self.letters = {}, {}
        self.session, self.name, self.shot, self.at, self.results = None, "", 0, 0.0, {}

    # ---- the instant
    def fire(self, name="", delay=6.0):
        with self.lock:
            if now() < self.at + 1.0:
                return {"ok": False, "why": "already counting down"}
            if not self.phones:
                return {"ok": False, "why": "no phones connected"}
            if self.session is None or self.shot >= SHOTS:
                self.name = str(name).strip()[:40]
                tag = slug(self.name)
                self.session = datetime.datetime.now().strftime("%Y-%m-%d-%H%M%S") + (f"-{tag}" if tag else "") + "-snap"
                self.shot, self.results = 0, {}
            self.shot += 1
            self.at = now() + min(max(float(delay), 3.0), 30.0)
            go = {"op": "go", "session": self.session, "name": self.name, "shot": self.shot, "shots": SHOTS, "at": self.at}
            phones = list(self.phones.values())
        for p in phones:
            p.send(go)
        print(f"SNAP {go['session']} shot {go['shot']}/{SHOTS}: {len(phones)} phone(s)", flush=True)
        return {"ok": True, "session": go["session"], "shot": go["shot"], "phones": len(phones)}

    def reset(self):
        with self.lock:
            self.session, self.shot, self.at, self.results = None, 0, 0.0, {}
            phones = list(self.phones.values())
        for p in phones:
            p.send({"op": "reset"})
        return {"ok": True}

    def snapped(self, phone, msg):
        with self.lock:
            shot = self.results.setdefault(int(msg.get("shot", 0)), {})
            shot[phone.letter] = round(float(msg.get("error_ms", 0)), 1)
            line = f"SNAP shot {msg.get('shot')}: " + ", ".join(f"{k} {v:+.1f} ms" for k, v in sorted(shot.items()))
            if len(shot) > 1:
                line += f"  (gap {max(shot.values()) - min(shot.values()):.1f} ms, before clock error)"
        print(line, flush=True)

    def view(self):
        with self.lock:
            return {"phones": [{"letter": p.letter, **p.state} for p in sorted(self.phones.values(), key=lambda p: p.letter)],
                    "session": self.session, "shot": self.shot, "shots": SHOTS, "in_s": round(max(0.0, self.at - now()), 1),
                    "results": self.results}

    def tell_peers(self):
        view = self.view()
        with self.lock:
            phones = list(self.phones.values())
        for p in phones:
            p.send({"op": "peers", "phones": view["phones"], "shots": SHOTS})

    # ---- one phone's connection, on its own thread
    def serve(self, handler):
        sock = handler.connection
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        sock.settimeout(8)              # a phone pings twice a second: silence means it is gone
        handler.close_connection = True
        sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nConnection: close\r\n\r\n")
        phone = None
        try:
            while True:
                line = handler.rfile.readline(65536)
                t = now()
                if not line:
                    break
                try:
                    msg = json.loads(line)
                    op = msg.get("op")
                except (ValueError, AttributeError):
                    continue
                if op == "hello" and phone is None:
                    phone = self.join(str(msg.get("id"))[:64], sock, msg)
                elif phone is None:
                    continue
                elif op == "ping":
                    phone.send({"op": "pong", "t0": msg.get("t0"), "t": t})
                elif op == "state":
                    phone.state.update({k: msg.get(k) for k in ("marker", "az", "dist", "rtt_ms", "track", "lidar", "body")})
                    self.tell_peers()
                elif op == "fire":
                    r = self.fire(msg.get("name", ""), msg.get("delay", 10))
                    if not r["ok"]:
                        phone.send({"op": "no", "why": r["why"]})
                elif op == "reset":
                    self.reset()
                elif op == "snapped":
                    self.snapped(phone, msg)
        except (OSError, ValueError, TypeError) as e:
            if not isinstance(e, OSError):
                print(f"SNAP bad message: {e}", flush=True)
        finally:
            if phone:
                with self.lock:
                    if self.phones.get(phone.id) is phone:
                        del self.phones[phone.id]
                print(f"SNAP phone {phone.letter} left", flush=True)
                self.tell_peers()

    def join(self, pid, sock, msg):
        with self.lock:
            if pid not in self.letters:         # a phone that drops and returns keeps its letter, and so its scan folder
                self.letters[pid] = next(c for c in "abcdefghijklmnopqrstuvwxyz" if c not in self.letters.values())
            phone = Phone(pid, self.letters[pid], sock)
            phone.state = {"device": str(msg.get("device", ""))[:40], "build": str(msg.get("build", ""))[:40]}
            self.phones[pid] = phone
        print(f"SNAP phone {phone.letter}: {phone.state['device']} build {phone.state['build']}", flush=True)
        phone.send({"op": "you", "letter": phone.letter})
        self.tell_peers()
        return phone


HUB = Hub()

PAGE = """<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width"><title>SNAP</title>
<style>body{font:18px system-ui;background:#111;color:#eee;max-width:640px;margin:2rem auto;padding:0 1rem}
button{font:700 28px system-ui;padding:1rem 2rem;border:0;border-radius:14px;background:#2a2;color:#fff}
button.q{font-size:16px;background:#555}input{font-size:20px;padding:.6rem;border-radius:8px;border:0}
li{margin:.4rem 0}#say{min-height:1.5em}</style>
<h1>SNAP</h1><ul id=p></ul><p id=ready></p><p><input id=n placeholder="who"></p>
<p><button id=f>FIRE</button> <button class=q id=r>start over</button></p><p id=say></p>
<script>
const $=i=>document.getElementById(i),post=(u,b)=>fetch(u,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b||{})}).then(r=>r.json());
$('f').onclick=async()=>{const r=await post('/snap/fire',{name:$('n').value,delay:6});if(!r.ok)$('say').textContent=r.why};
$('r').onclick=()=>post('/snap/reset');
setInterval(async()=>{const s=await(await fetch('/snap/state')).json();
$('p').replaceChildren(...(s.phones.length?s.phones:[null]).map(p=>{const l=document.createElement('li');
l.textContent=p?`${p.letter.toUpperCase()}  ${p.device}  ${p.marker?`mark seen, ${(p.dist??0).toFixed(2)} m away, ${Math.round(p.az??0)}°`:'mark NOT seen'}  ${p.body?({whole:'whole body in frame',part:'body CUT OFF',none:'NOBODY in view'})[p.body]||p.body:'(old build: no body check)'}  clock ±${((p.rtt_ms??0)/2).toFixed(0)} ms`:'no phones connected';return l}));
const ok=s.phones.length>1&&s.phones.every(p=>p.marker&&p.body=='whole');$('ready').textContent=s.phones.length?(ok?`READY: all ${s.phones.length} phones see the mark and the whole body`:'not ready yet'):'';$('ready').style.color=ok?'#4d4':'#fa4';
$('f').textContent=s.in_s>0?s.in_s.toFixed(0):(s.shots<2?'FIRE':!s.session||s.shot>=s.shots?'FIRE: FRONT + BACK':'FIRE: BOTH SIDES');
const g=Object.entries(s.results).map(([k,v])=>{const a=Object.values(v);return `shot ${k}: ${a.length} phone(s)`+(a.length>1?`, ${(Math.max(...a)-Math.min(...a)).toFixed(1)} ms apart`:'')});
$('say').textContent=g.join('  ·  ')},500)
</script>"""


def get(handler):
    """True if this GET was ours."""
    if handler.path == "/snap/link":
        HUB.serve(handler)
    elif handler.path in ("/snap", "/snap/"):
        reply(handler, PAGE.encode(), "text/html; charset=utf-8")
    elif handler.path == "/snap/state":
        reply(handler, json.dumps(HUB.view()).encode())
    else:
        return False
    return True


def post(handler):
    if handler.path not in ("/snap/fire", "/snap/reset"):
        return False
    n = int(handler.headers.get("Content-Length", 0))
    body = handler.rfile.read(min(n, 4096)) if n > 0 else b""
    origin = handler.headers.get("Origin")      # some other web page must not be able to fire the cameras
    if origin and origin.split("//")[-1] != handler.headers.get("Host"):
        reply(handler, b'{"ok":false,"why":"wrong origin"}', code=403)
        return True
    try:
        msg = json.loads(body or b"{}")
        r = HUB.reset() if handler.path.endswith("reset") else HUB.fire(msg.get("name", ""), msg.get("delay", 6))
    except (ValueError, TypeError, AttributeError):
        reply(handler, b'{"ok":false,"why":"bad request"}', code=400)
        return True
    reply(handler, json.dumps(r).encode())
    return True


def reply(handler, data, kind="application/json", code=200):
    handler.send_response(code)
    handler.send_header("Content-Type", kind)
    handler.send_header("Content-Length", str(len(data)))
    handler.send_header("Cache-Control", "no-store")
    handler.end_headers()
    handler.wfile.write(data)
