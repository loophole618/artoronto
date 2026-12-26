"""Studio receiver for the LOOK button.

    py tools/look_server.py [--scans DIR]     (from the repo folder)

- Listens on the home network (port 8765) and announces itself over Bonjour
  as "_skyelook._tcp", so the apps find it without an address.
- POST /look with JSON {kind, app, note, info, time, jpeg(base64)}:
    kind "look": saved to field-tests/inbox/<time>-<app>.jpg + .json
    kind "live": frames kept in field-tests/inbox/live-<app>-<session>/, latest also as live-<app>.jpg
    kind "liveend": <time>-<app>-live.json naming the session folder
- GET /fit/model.usdz and /fit/palette.json serve the CITY test-fit building and its colours from
  field-tests/fit/ (made by tools/fit_palette.py). The app re-reads the palette every 2 s, so a
  colour edited here shows on the phone while you look.
- POST /scan/<scan-id>/<path> with the raw bytes of one file of a SCAN (art-studio scanner/FORMAT.md):
  saved to <scans>/<scan-id>/<path>. The phone sends scan.json last, so its arrival means the scan is
  whole. <scans> is field-tests/scans/, or --scans DIR (e.g. ../art-studio/scanner/scans).
- /snap...: SNAP, several phones fired at one instant (snap_hub.py). http://localhost:8765/snap has the button.
- GET /ping answers "ok".
Only addresses on the local network are accepted. Stdlib only.
"""
import base64, datetime, http.server, ipaddress, json, os, pathlib, re, shutil, subprocess, sys

import snap_hub

PORT = 8765
ROOT = pathlib.Path(__file__).resolve().parent.parent
INBOX = ROOT / "field-tests" / "inbox"
INBOX.mkdir(parents=True, exist_ok=True)
MAX_BYTES = 20 * 1024 * 1024
FIT = ROOT / "field-tests" / "fit"
PALETTE_SEEN: set[str] = set()
SCANS = ROOT / "field-tests" / "scans"
SCAN_MAX = 60 * 1024 * 1024
SCAN_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,99}")
SCAN_PATH = re.compile(r"scan\.json|mesh/[A-Za-z0-9_.-]{1,80}|streams/[A-Za-z0-9_-]{1,40}/"
                       r"(stream\.json|frames\.jsonl|(rgb|depth|confidence|mask|body|truth)/\d{6}\.(jpg|png|json))")
SCAN_COUNT: dict[str, int] = {}
FIT_FILES = {"model.usdz": "model/vnd.usdz+zip", "palette.json": "application/json"}
# Skyewriter's block skins (tools/skins_to_usdz.py) and layouts (tools/layouts): skins/{skins,layouts}.json, skins/DT_<block>.usdz.
SKIN_NAME = re.compile(r"skins/(skins\.json|layouts\.json|DT_[A-Z]{3}-[A-Z0-9]{1,2}(-uncut)?\.usdz)")


def write(path, data):
    tmp = path.with_name(path.name + ".part")
    tmp.write_bytes(data)
    os.replace(tmp, path)


def safe(s, n=24):
    return "".join(c for c in str(s) if c.isalnum() or c in "-_")[:n] or "app"


class Handler(http.server.BaseHTTPRequestHandler):
    def _local(self):
        try:
            ip = ipaddress.ip_address(self.client_address[0])
            return ip.is_private or ip.is_loopback
        except ValueError:
            return False

    def _reply(self, code, text):
        body = text.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self._local():
            return self._reply(403, "local network only")
        if snap_hub.get(self):
            return
        if self.path.startswith("/fit/"):
            name = self.path[len("/fit/"):]
            skin = SKIN_NAME.fullmatch(name)
            if (name not in FIT_FILES and not skin) or not (FIT / name).is_file():
                return self._reply(404, "not here")
            data = (FIT / name).read_bytes()
            kind = FIT_FILES.get(name) or ("application/json" if name.endswith(".json") else "model/vnd.usdz+zip")
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            # the model is logged every time; the palette (polled every 2 s) once per phone
            who = self.client_address[0]
            if name != "palette.json" or who not in PALETTE_SEEN:
                PALETTE_SEEN.add(who)
                print(f"FIT sent {name} ({len(data) / 1e6:.1f} MB) to {who}", flush=True)
            return
        self._reply(200, "ok")

    def do_POST(self):
        if self._local() and snap_hub.post(self):
            return
        if self._local() and self.path.startswith("/scan/"):
            return self._scan_file()
        if not self._local() or self.path != "/look":
            return self._reply(403, "no")
        n = int(self.headers.get("Content-Length", 0))
        if n <= 0 or n > MAX_BYTES:
            return self._reply(413, "too big")
        try:
            msg = json.loads(self.rfile.read(n))
        except Exception:
            return self._reply(400, "bad json")
        kind = msg.get("kind") if msg.get("kind") in ("look", "live", "liveend") else "live"
        app = safe(msg.get("app"))
        jpeg = msg.pop("jpeg", None)
        msg["received"] = datetime.datetime.now().isoformat(timespec="seconds")
        now = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        if kind == "live":
            session = safe(msg.get("session") or "", 32)
            if jpeg:
                raw = base64.b64decode(jpeg)
                write(INBOX / f"live-{app}.jpg", raw)
                if session:
                    folder = INBOX / f"live-{app}-{session}"
                    folder.mkdir(exist_ok=True)
                    seq = int(msg.get("seq") or 0)
                    write(folder / f"{seq:05d}.jpg", raw)
                    with open(folder / "frames.jsonl", "a", encoding="utf-8") as f:
                        f.write(json.dumps({"seq": seq, "time": msg.get("time"), "info": msg.get("info")}) + "\n")
            write(INBOX / f"live-{app}.json", json.dumps(msg, indent=1).encode())
        elif kind == "liveend":
            session = safe(msg.get("session") or "", 32)
            msg["folder"] = str(INBOX / f"live-{app}-{session}")
            write(INBOX / f"{now}-{app}-live.json", json.dumps(msg, indent=1).encode())
            print(f"LIVE ended from {app}: {msg.get('frames')} frames -> {msg['folder']}", flush=True)
        else:
            stem = f"{now}-{app}"
            if jpeg:
                write(INBOX / (stem + ".jpg"), base64.b64decode(jpeg))
                msg["image"] = stem + ".jpg"
            write(INBOX / (stem + ".json"), json.dumps(msg, indent=1).encode())
            print(f"LOOK from {app}: {msg.get('note', '')!r} -> {stem}", flush=True)
        self._reply(200, "ok")

    def _scan_file(self):
        scan_id, _, rel = self.path[len("/scan/"):].partition("/")
        if not SCAN_ID.fullmatch(scan_id) or not SCAN_PATH.fullmatch(rel):
            return self._reply(400, "not a scan file")
        n = int(self.headers.get("Content-Length", 0))
        if n <= 0 or n > SCAN_MAX:
            return self._reply(413, "too big")
        data = self.rfile.read(n)
        path = SCANS / scan_id / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        write(path, data)
        SCAN_COUNT[scan_id] = SCAN_COUNT.get(scan_id, 0) + 1
        if rel == "scan.json":
            print(f"SCAN {scan_id}: {SCAN_COUNT.pop(scan_id)} files -> {SCANS / scan_id}", flush=True)
        self._reply(200, "ok")

    def log_message(self, *a):
        pass


def lan_ip():
    """The address of the adapter that carries the default route (the home Wi-Fi/Ethernet), or None."""
    import socket
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))   # nothing is sent; this only picks the outgoing adapter
            ip = s.getsockname()[0]
        return ip if ipaddress.ip_address(ip).is_private else None
    except OSError:
        return None


def main():
    global SCANS
    if "--scans" in sys.argv:
        SCANS = pathlib.Path(sys.argv[sys.argv.index("--scans") + 1]).resolve()
    SCANS.mkdir(parents=True, exist_ok=True)
    if "--snap-shots" in sys.argv:      # 1: one shot is the whole set (front + back with no turn, or three or four phones round the person)
        snap_hub.SHOTS = max(1, min(2, int(sys.argv[sys.argv.index("--snap-shots") + 1])))
    bonjour = None
    dns_sd = shutil.which("dns-sd") or r"C:\Windows\System32\dns-sd.exe"
    if os.path.exists(dns_sd):
        # Announce with the home-network address only (-P). Plain -R announces on every adapter,
        # Hyper-V's vEthernet too, and a phone that picks that address hangs (2026-12-20 SCAN send).
        lan = lan_ip()
        args = (["-P", "ARToronto studio", "_skyelook._tcp", "local", str(PORT), "artoronto-studio.local", lan]
                if lan else ["-R", "ARToronto studio", "_skyelook._tcp", "local", str(PORT)])
        bonjour = subprocess.Popen([dns_sd, *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f"look server on :{PORT}, inbox {INBOX}, scans {SCANS}, bonjour {'on ' + (lan_ip() or 'all adapters') if bonjour else 'off'}", flush=True)
    try:
        http.server.ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
    finally:
        if bonjour:
            bonjour.terminate()


if __name__ == "__main__":
    sys.exit(main())
