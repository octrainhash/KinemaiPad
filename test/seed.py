"""Makes a torrent of the given video and shares it on this machine only: tracker + one seeder."""
import http.server, os, sys, threading, time, libtorrent as lt
video, out = os.path.abspath(sys.argv[1]), sys.argv[2]
TP, SP = 6969, 6881
class T(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        peer = bytes([127, 0, 0, 1]) + SP.to_bytes(2, 'big')
        b = b'd8:intervali30e5:peers6:' + peer + b'e'
        s.send_response(200); s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b)
    def log_message(s, *a): pass
threading.Thread(target=http.server.ThreadingHTTPServer(('127.0.0.1', TP), T).serve_forever, daemon=True).start()
fs = lt.file_storage(); lt.add_files(fs, video)
ct = lt.create_torrent(fs, 0, lt.create_torrent.v1_only); ct.add_tracker(f'http://127.0.0.1:{TP}/announce'); lt.set_piece_hashes(ct, os.path.dirname(video))
data = lt.bencode(ct.generate()); open(out, 'wb').write(data)
ses = lt.session({'listen_interfaces': f'0.0.0.0:{SP}', 'enable_dht': False, 'enable_lsd': False, 'enable_upnp': False, 'enable_natpmp': False, 'allow_multiple_connections_per_ip': True})
ti = lt.torrent_info(lt.bdecode(data))
h = ses.add_torrent({'ti': ti, 'save_path': os.path.dirname(video), 'flags': lt.torrent_flags.seed_mode})
print('hash', ti.info_hash(), flush=True)
while True: time.sleep(5)
