"""Makes a torrent of the given video and shares it on this machine only: a tiny tracker plus one aria2 seeder."""
import hashlib, http.server, os, subprocess, sys, threading
video, out = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
TP, SP, PIECE = 6969, 6881, 262144
class T(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        b = b'd8:intervali30e5:peers6:' + bytes([127, 0, 0, 1]) + SP.to_bytes(2, 'big') + b'e'
        s.send_response(200); s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b)
    def log_message(s, *a): pass
threading.Thread(target=http.server.ThreadingHTTPServer(('127.0.0.1', TP), T).serve_forever, daemon=True).start()
def enc(v):
    if isinstance(v, int): return b'i%de' % v
    if isinstance(v, str): v = v.encode()
    if isinstance(v, bytes): return b'%d:' % len(v) + v
    return b'd' + b''.join(enc(k) + enc(v[k]) for k in sorted(v)) + b'e'
pieces = b''
with open(video, 'rb') as f:
    while c := f.read(PIECE): pieces += hashlib.sha1(c).digest()
info = {'length': os.path.getsize(video), 'name': os.path.basename(video), 'piece length': PIECE, 'pieces': pieces}
open(out, 'wb').write(enc({'announce': f'http://127.0.0.1:{TP}/announce', 'info': info}))
print('hash', hashlib.sha1(enc(info)).hexdigest(), flush=True)
subprocess.run(['aria2c', '--dir', os.path.dirname(video), '--seed-ratio=0.0', '--check-integrity=true', f'--listen-port={SP}',
                '--enable-dht=false', '--enable-dht6=false', '--bt-enable-lpd=false', '--enable-peer-exchange=false', '--summary-interval=0', '--quiet=true', out])
