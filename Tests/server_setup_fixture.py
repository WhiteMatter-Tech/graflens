"""Local-only Grafana lookalikes: a subpath over HTTP, and self-signed HTTPS."""
import json
import ssl
import sys
import threading
from urllib.parse import parse_qs, urlsplit
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

requests = Counter()


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = self.path.split('?')[0]
        token = self.headers.get('Authorization', '').removeprefix('Bearer ')
        requests[f'{path} {token}'] += 1
        if path == '/requests':
            self.reply(200, requests)
        elif path == '/upgrade/api/health':
            self.send_response(301)
            self.send_header('Location', 'https://127.0.0.1:18770/api/health')
            self.end_headers()
        elif path == '/grafana/api/health' and token == 'escape':
            self.send_response(302)
            self.send_header('Location', '/elsewhere')
            self.end_headers()
        elif path == '/elsewhere':
            self.reply(200, {'version': 'unexpected'})
        elif path == '/grafana/render/d-solo/abc' and token == 'org-two':
            query = parse_qs(urlsplit(self.path).query)
            if query.get('hideLogo') != ['true'] or query.get('orgId') != ['2'] or query.get('panelId') != ['4']:
                self.reply(400, {'message': 'Incorrect widget parameters'})
                return
            self.send_response(200)
            self.send_header('Content-Type', 'image/png')
            self.end_headers()
            self.wfile.write(b'fixture-image')
        elif path == '/grafana/api/health' or (path == '/api/health' and self.server.server_port == 18770):
            self.reply(200, {'database': 'ok', 'version': '13.2.2'})
        elif path == '/private/api/health':
            self.reply(401, {'message': 'Unauthorized'})
        elif path == '/grafana/api/org' and token == 'org-two':
            self.reply(200, {'id': 2, 'name': 'boat'})
        elif path == '/grafana/api/org' and token == 'no-org-read':
            self.reply(403, {'message': 'Forbidden'})
        elif path == '/grafana/api/user' and token == 'no-org-read':
            self.reply(200, {'orgId': 3, 'login': 'sa-3'})
        elif path.startswith('/grafana/api/') and not token:
            self.reply(401, {'message': 'Unauthorized'})
        else:
            self.reply(404, {'message': 'Not found'})

    def log_message(self, *args):
        pass


if __name__ == '__main__':
    secure = ThreadingHTTPServer(('127.0.0.1', 18770), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[1], sys.argv[2])
    secure.socket = context.wrap_socket(secure.socket, server_side=True)
    threading.Thread(target=secure.serve_forever, daemon=True).start()
    ThreadingHTTPServer(('127.0.0.1', 18769), Handler).serve_forever()
