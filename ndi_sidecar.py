import ctypes, json, os, sys, threading, time, io
from ctypes import c_void_p, c_char_p, c_bool, c_uint32, c_int, c_int64, c_float, POINTER, Structure, byref
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
from PIL import Image, ImageDraw

# Folder this runs from: beside the .exe when packaged, beside the .py otherwise.
APP_DIR = os.path.dirname(sys.executable if getattr(sys, "frozen", False) else os.path.abspath(__file__))
CONFIG = os.path.join(APP_DIR, "ndi_monitors.json")
LOGFILE = os.path.join(APP_DIR, "ndi-sidecar.log")

# A windowed .exe has no console - send print() to a log instead of crashing.
if sys.stdout is None or sys.stderr is None:
    try:
        _log = open(LOGFILE, "a", buffering=1, encoding="utf-8")
    except Exception:
        _log = open(os.devnull, "w")
    sys.stdout = sys.stdout or _log
    sys.stderr = sys.stderr or _log

def find_ndi_dll():
    """NDI Runtime (what customers install) first, then NDI Tools."""
    names = []
    rt = os.environ.get("NDI_RUNTIME_DIR_V6") or os.environ.get("NDI_RUNTIME_DIR_V5")
    if rt:
        names.append(os.path.join(rt, "Processing.NDI.Lib.x64.dll"))
    names += [
        r"C:\Program Files\NDI\NDI 6 Runtime\v6\Processing.NDI.Lib.x64.dll",
        r"C:\Program Files\NDI\NDI 6 Tools\Runtime\Processing.NDI.Lib.x64.dll",
        r"C:\Program Files\NDI\NDI 5 Runtime\v5\Processing.NDI.Lib.x64.dll",
    ]
    for p in names:
        if os.path.isfile(p):
            return p
    return None

DLL_PATH = find_ndi_dll()
PORT = 8765
FPS = 15
JPEG_Q = 70
MAX_SIZE = (640, 360)
DEFAULTS = ["", "", ""]

if not DLL_PATH:
    print("NDI runtime not found - install NDI Tools or the NDI Runtime.")
    raise SystemExit(2)
print("NDI DLL: " + DLL_PATH)
dll = ctypes.CDLL(DLL_PATH)

class NDISource(Structure):
    _fields_ = [("p_ndi_name", c_char_p), ("p_url_address", c_char_p)]

class RecvCreate(Structure):
    _fields_ = [("source_to_connect_to", NDISource), ("color_format", c_int),
                ("bandwidth", c_int), ("allow_video_fields", c_bool), ("p_ndi_recv_name", c_char_p)]

class VideoFrame(Structure):
    _fields_ = [("xres", c_int), ("yres", c_int), ("FourCC", c_uint32),
                ("frame_rate_N", c_int), ("frame_rate_D", c_int), ("picture_aspect_ratio", c_float),
                ("frame_format_type", c_int), ("timecode", c_int64), ("p_data", c_void_p),
                ("line_stride_in_bytes", c_int), ("p_metadata", c_char_p), ("timestamp", c_int64)]

dll.NDIlib_initialize.restype = c_bool
dll.NDIlib_find_create_v2.restype = c_void_p
dll.NDIlib_find_create_v2.argtypes = [c_void_p]
dll.NDIlib_find_wait_for_sources.restype = c_bool
dll.NDIlib_find_wait_for_sources.argtypes = [c_void_p, c_uint32]
dll.NDIlib_find_get_current_sources.restype = POINTER(NDISource)
dll.NDIlib_find_get_current_sources.argtypes = [c_void_p, POINTER(c_uint32)]
dll.NDIlib_recv_create_v3.restype = c_void_p
dll.NDIlib_recv_create_v3.argtypes = [POINTER(RecvCreate)]
dll.NDIlib_recv_destroy.argtypes = [c_void_p]
dll.NDIlib_recv_capture_v3.restype = c_int
dll.NDIlib_recv_capture_v3.argtypes = [c_void_p, POINTER(VideoFrame), c_void_p, c_void_p, c_uint32]
dll.NDIlib_recv_free_video_v2.argtypes = [c_void_p, POINTER(VideoFrame)]

COLOR_RGBX_RGBA = 2
BANDWIDTH_LOWEST = 0
FRAME_VIDEO = 1

def placeholder(text):
    img = Image.new("RGB", MAX_SIZE, (20, 20, 20))
    ImageDraw.Draw(img).text((20, 170), text, fill=(200, 200, 200))
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=JPEG_Q)
    return buf.getvalue()

def load_config():
    try:
        with open(CONFIG, "r", encoding="utf-8") as f:
            slots = json.load(f).get("slots", DEFAULTS)
            return (slots + ["", "", ""])[:3]
    except Exception:
        return list(DEFAULTS)

def save_config():
    with open(CONFIG, "w", encoding="utf-8") as f:
        json.dump({"slots": [s.want for s in SLOTS]}, f, indent=2)

class Slot:
    def __init__(self, idx, name):
        self.idx = idx
        self.want = name
        self.cond = threading.Condition()
        self.seq = 0
        self.jpeg = placeholder("STARTING")

    def publish(self, jpeg):
        with self.cond:
            self.jpeg = jpeg
            self.seq += 1
            self.cond.notify_all()

    def run(self):
        recv = None
        current = None
        last_sent = 0.0
        last_frame = time.time()
        no_signal = False
        while True:
            if self.want != current:
                if recv:
                    dll.NDIlib_recv_destroy(recv)
                    recv = None
                current = self.want
                if current:
                    s = RecvCreate()
                    s.source_to_connect_to.p_ndi_name = current.encode("utf-8")
                    s.source_to_connect_to.p_url_address = None
                    s.color_format = COLOR_RGBX_RGBA
                    s.bandwidth = BANDWIDTH_LOWEST
                    s.allow_video_fields = False
                    s.p_ndi_recv_name = ("MitchAI VSD Monitor %d" % (self.idx + 1)).encode("utf-8")
                    recv = dll.NDIlib_recv_create_v3(byref(s))
                    self.publish(placeholder("CONNECTING: " + current))
                    last_frame = time.time()
                    no_signal = False
                else:
                    self.publish(placeholder("NO SOURCE"))
            if not recv:
                time.sleep(0.2)
                continue
            vf = VideoFrame()
            t = dll.NDIlib_recv_capture_v3(recv, byref(vf), None, None, 200)
            if t == FRAME_VIDEO:
                data = None
                now = time.time()
                last_frame = now
                no_signal = False
                if now - last_sent >= 1.0 / FPS and vf.p_data:
                    data = ctypes.string_at(vf.p_data, vf.line_stride_in_bytes * vf.yres)
                    w, h, stride = vf.xres, vf.yres, vf.line_stride_in_bytes
                dll.NDIlib_recv_free_video_v2(recv, byref(vf))
                if data:
                    img = Image.frombuffer("RGB", (w, h), data, "raw", "RGBX", stride, 1)
                    if w > MAX_SIZE[0]:
                        img.thumbnail(MAX_SIZE)
                    buf = io.BytesIO()
                    img.save(buf, "JPEG", quality=JPEG_Q)
                    self.publish(buf.getvalue())
                    last_sent = now
            elif not no_signal and time.time() - last_frame > 3:
                self.publish(placeholder("NO SIGNAL: " + current))
                no_signal = True

SOURCES = []
SOURCES_LOCK = threading.Lock()

def finder_run():
    f = dll.NDIlib_find_create_v2(None)
    print("finder handle: %s" % f)
    last = -1
    while True:
        dll.NDIlib_find_wait_for_sources(f, 1000)
        n = c_uint32(0)
        p = dll.NDIlib_find_get_current_sources(f, byref(n))
        names = sorted(p[i].p_ndi_name.decode("utf-8", "replace") for i in range(n.value) if p[i].p_ndi_name)
        with SOURCES_LOCK:
            SOURCES[:] = names
        if len(names) != last:
            last = len(names)
            print("sources: %d" % last)

TEST_PAGE = """<!doctype html><html><head><meta charset="utf-8"><title>MitchAI NDI Monitors</title>
<style>body{background:#111;color:#ddd;font-family:Segoe UI,Arial;margin:10px}
.row{display:flex;gap:10px}.mon{flex:1}.mon img{width:100%;aspect-ratio:16/9;background:#000;display:block}
.lbl{font-size:12px;padding:4px 0}
#menu{position:fixed;display:none;background:#222;border:1px solid #555;max-height:70vh;overflow-y:auto;font-size:13px}
#menu div{padding:4px 12px;cursor:pointer;white-space:nowrap}#menu div:hover{background:#3a6ea5}</style></head><body>
<div class="row" id="row"></div><div id="menu"></div>
<script>
const row=document.getElementById('row'),menu=document.getElementById('menu');
for(let i=0;i<3;i++){const m=document.createElement('div');m.className='mon';
m.innerHTML='<div class="lbl" id="l'+i+'"></div><img src="/stream/'+i+'">';
m.addEventListener('contextmenu',e=>{e.preventDefault();openMenu(i,e.clientX,e.clientY)});row.appendChild(m)}
async function refresh(){const s=await (await fetch('/status')).json();
s.slots.forEach((n,i)=>document.getElementById('l'+i).textContent=(i+1)+': '+(n||'(none)'))}
async function openMenu(i,x,y){const list=await (await fetch('/sources')).json();menu.innerHTML='';
const add=(t,v)=>{const d=document.createElement('div');d.textContent=t;
d.onclick=async()=>{menu.style.display='none';await fetch('/set?slot='+i+'&name='+encodeURIComponent(v));refresh()};
menu.appendChild(d)};add('(none)','');list.forEach(n=>add(n,n));
menu.style.left=x+'px';menu.style.top=y+'px';menu.style.display='block'}
document.addEventListener('click',()=>menu.style.display='none');refresh();
</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_json(self, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        parts = u.path.strip("/").split("/")
        if u.path == "/":
            body = TEST_PAGE.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif u.path == "/sources":
            with SOURCES_LOCK:
                self.send_json(list(SOURCES))
        elif u.path == "/status":
            self.send_json({"slots": [s.want for s in SLOTS]})
        elif u.path == "/set":
            q = parse_qs(u.query, keep_blank_values=True)
            try:
                idx = int(q.get("slot", ["-1"])[0])
                SLOTS[idx].want = q.get("name", [""])[0]
                save_config()
                self.send_json({"ok": True, "slots": [s.want for s in SLOTS]})
            except Exception as e:
                self.send_json({"ok": False, "error": str(e)})
        elif len(parts) == 2 and parts[0] == "snapshot" and parts[1] in ("0", "1", "2"):
            jpeg = SLOTS[int(parts[1])].jpeg
            self.send_response(200)
            self.send_header("Content-Type", "image/jpeg")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(jpeg)))
            self.end_headers()
            self.wfile.write(jpeg)
        elif len(parts) == 2 and parts[0] == "stream" and parts[1] in ("0", "1", "2"):
            self.stream(SLOTS[int(parts[1])])
        else:
            self.send_response(404)
            self.end_headers()

    def stream(self, slot):
        self.send_response(200)
        self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        seq = -1
        while True:
            with slot.cond:
                slot.cond.wait_for(lambda: slot.seq != seq, timeout=5)
                jpeg, seq = slot.jpeg, slot.seq
            try:
                self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: " + str(len(jpeg)).encode() + b"\r\n\r\n" + jpeg + b"\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                break

if __name__ == "__main__":
    if not dll.NDIlib_initialize():
        print("NDI init failed")
        raise SystemExit(1)
    SLOTS = [Slot(i, n) for i, n in enumerate(load_config())]
    for s in SLOTS:
        threading.Thread(target=s.run, daemon=True).start()
    threading.Thread(target=finder_run, daemon=True).start()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    print("MitchAI NDI sidecar on http://127.0.0.1:%d/" % PORT)
    for i, s in enumerate(SLOTS):
        print("  Slot %d: %s" % (i, s.want or "(none)"))
    server.serve_forever()
