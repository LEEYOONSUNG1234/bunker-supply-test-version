"""
Bunker Supply Cost - Local HTTP Proxy Server
Python standard library only. No pip install needed.

Config.ini sections:
  [API URL]   : url = <endpoint>
  [API KEY]   : one header per line -> "HeaderName  HeaderValue"
  [SEARCH PKG]: pkg = <package>
  [SEARCH PROC]: proc = <procedure>
  [SEARCH PARAM]: bare param names (one per line)
"""
import os
import json
import ssl
import threading
import webbrowser
import urllib.request
import urllib.error
from http.server import HTTPServer, BaseHTTPRequestHandler

BASE_DIR    = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(BASE_DIR, 'Config.ini')
PORT        = 5000


def read_config():
    """
    Parse custom INI:
      'key = value'  ->  store value only
      'bare value'   ->  store as-is
    Returns dict { section: [values...] }
    """
    cfg = {}
    sec = None
    try:
        with open(CONFIG_PATH, encoding='utf-8-sig') as f:
            for raw in f:
                line = raw.strip('\r\n').strip()
                if not line or line.startswith('#'):
                    continue
                if line.startswith('[') and line.endswith(']'):
                    sec = line[1:-1].strip()
                    cfg[sec] = []
                elif sec is not None:
                    val = line.split('=', 1)[1].strip() if '=' in line else line
                    if val:
                        cfg[sec].append(val)
    except FileNotFoundError:
        print('[ERROR] Config.ini not found: ' + CONFIG_PATH)
    except Exception as e:
        print('[ERROR] Config.ini read error: ' + str(e))
    return cfg


def parse_headers(cfg):
    """
    [API KEY] section: each line is 'HeaderName  HeaderValue' (split on whitespace).
    Returns dict of headers.
    Content-Type defaults to application/json if not specified.
    """
    headers = {'Content-Type': 'application/json'}
    for line in cfg.get('API KEY', []):
        parts = line.split(None, 1)   # split on ANY whitespace, max 1 split
        if len(parts) == 2:
            headers[parts[0].strip()] = parts[1].strip()
        elif len(parts) == 1 and parts[0]:
            # bare value -> treat as API key for x-api-key header
            headers['x-api-key'] = parts[0].strip()
    return headers


def first_val(cfg, section, default=''):
    vals = cfg.get(section, [])
    return vals[0] if vals else default


class BunkerHandler(BaseHTTPRequestHandler):

    def log_message(self, fmt, *args):
        status = args[1] if len(args) > 1 else '-'
        print('  [%s] %-30s %s' % (self.command, self.path, status))

    def _cors(self):
        self.send_header('Access-Control-Allow-Origin',  '*')
        self.send_header('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type')

    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self):
        if self.path in ('/', '/index.html'):
            self._file('index.html', 'text/html; charset=utf-8')
        elif self.path == '/api/config':
            cfg = read_config()
            self._json(200, {
                'pkg':     first_val(cfg, 'SEARCH PKG'),
                'proc':    first_val(cfg, 'SEARCH PROC'),
                'params':  cfg.get('SEARCH PARAM', []),
                'headers': list(parse_headers(cfg).keys()),
            })
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != '/api/search':
            self.send_error(404)
            return
        try:
            length = int(self.headers.get('Content-Length', 0))
            body   = self.rfile.read(length)
            prm    = json.loads(body) if body else {}

            cfg     = read_config()
            api_url = first_val(cfg, 'API URL')
            pkg     = first_val(cfg, 'SEARCH PKG')
            proc    = first_val(cfg, 'SEARCH PROC')
            headers = parse_headers(cfg)

            if not api_url:
                raise ValueError('[API URL] missing in Config.ini')

            payload = {
                'package_name':   pkg,
                'procedure_name': proc,
                'parameters':     prm,
            }

            print('  [URL    ] ' + api_url)
            print('  [HEADERS] ' + ', '.join('%s: %s' % (k, v[:12]+'...' if len(v)>12 else v)
                                              for k,v in headers.items()))
            print('  [PARAM  ] ' + json.dumps(prm, ensure_ascii=False))

            req = urllib.request.Request(
                url    = api_url,
                data   = json.dumps(payload, ensure_ascii=False).encode('utf-8'),
                headers= headers,
                method = 'POST'
            )

            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode    = ssl.CERT_NONE

            with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
                raw    = resp.read()
                status = resp.status
                print('  [STATUS ] %d' % status)
                try:
                    result = json.loads(raw.decode('utf-8'))
                except Exception:
                    result = {'raw': raw.decode('utf-8', errors='replace')}
                self._json(status, result)

        except urllib.error.HTTPError as e:
            detail = ''
            try:
                detail = e.read().decode('utf-8', errors='replace')
            except Exception:
                pass
            print('  [HTTP ERR] %d %s | %s' % (e.code, e.reason, detail[:200]))
            self._json(e.code, {
                'error':  'API HTTP error %d: %s' % (e.code, e.reason),
                'detail': detail[:500]
            })

        except urllib.error.URLError as e:
            msg = str(e.reason)
            print('  [URL ERR] ' + msg)
            self._json(503, {'error': 'API connection failed: ' + msg})

        except json.JSONDecodeError as e:
            print('  [JSON ERR] ' + str(e))
            self._json(500, {'error': 'JSON parse error: ' + str(e)})

        except Exception as e:
            print('  [ERR] ' + str(e))
            self._json(500, {'error': str(e)})

    def _file(self, filename, ctype):
        path = os.path.join(BASE_DIR, filename)
        try:
            with open(path, 'rb') as f:
                data = f.read()
            self.send_response(200)
            self.send_header('Content-Type',   ctype)
            self.send_header('Content-Length', str(len(data)))
            self._cors()
            self.end_headers()
            self.wfile.write(data)
        except FileNotFoundError:
            self.send_error(404, filename + ' not found')

    def _json(self, status, obj):
        data = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type',   'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(data)))
        self._cors()
        self.end_headers()
        self.wfile.write(data)


def main():
    cfg     = read_config()
    headers = parse_headers(cfg)
    print('=' * 56)
    print('  Bunker Supply Cost Server  (no pip required)')
    print('=' * 56)
    print('  URL     : ' + first_val(cfg, 'API URL'))
    print('  PKG     : ' + first_val(cfg, 'SEARCH PKG'))
    print('  PROC    : ' + first_val(cfg, 'SEARCH PROC'))
    print('  PARAMS  : ' + ', '.join(cfg.get('SEARCH PARAM', [])))
    print('  HEADERS : ' + ', '.join(headers.keys()))
    print('=' * 56)
    print('  Browser : http://localhost:%d' % PORT)
    print('  Stop    : Ctrl+C')
    print('=' * 56)

    def _open():
        import time, os, sys
        time.sleep(3)
        url = 'http://localhost:%d' % PORT
        if sys.platform == 'win32':
            os.system('start ' + url)
        else:
            import webbrowser
            webbrowser.open(url)

    threading.Thread(target=_open, daemon=True).start()

    srv = HTTPServer(('0.0.0.0', PORT), BunkerHandler)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print('\n  Server stopped.')


if __name__ == '__main__':
    main()
