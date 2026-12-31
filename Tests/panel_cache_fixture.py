"""Isolated, delayed fixtures and request counts for the panel lifecycle tests."""
import json
import threading
import time
from http.cookies import SimpleCookie
from http.server import ThreadingHTTPServer
from urllib.parse import urlparse
from fixture_server import Handler

counts = {"queries": 0, "pages": 0, "activeQueries": 0, "peakQueries": 0}
lock = threading.Lock()

class CacheHandler(Handler):
    def do_GET(self):
        path = urlparse(self.path).path
        prefix = "/grafana" if path.startswith("/grafana/") else ""
        path = path.removeprefix(prefix) if prefix else path
        if path == "/auth-redirect":
            self.send_response(302)
            self.send_header("Location", prefix + "/login")
            self.end_headers()
        elif path == "/auth-external":
            self.send_response(302)
            self.send_header("Location", f"http://localhost:{self.server.server_address[1]}/identity-provider")
            self.end_headers()
        elif path == "/identity-provider":
            self.send("<html><body>Sign in at the identity provider</body></html>", content_type="text/html")
        elif path in ("/login", "/auth-form"):
            self.send('<html><body><h1>Sign in to Grafana</h1><form action="/login">'
                      '<input name="user"><input name="password" type="password">'
                      '<button>Sign in</button></form></body></html>', content_type="text/html")
        elif path in ("/auth-401", "/auth-403"):
            self.send({"message": "Access denied"}, int(path[-3:]))
        elif path == "/d-solo/needs-session":
            session = SimpleCookie(self.headers.get("Cookie", "")).get("grafana_session")
            if not session or session.value != "first":
                self.send({"message": "Sign in"}, 401)
            else:
                self.send("<html><body><table><tr><td>12 W</td></tr></table></body></html>", content_type="text/html")
        elif path == "/d-solo/public":
            self.send("<html><body><table><tr><td>21 W</td></tr></table></body></html>", content_type="text/html")
        elif path == "/d-solo/switch-organization":
            # Grafana moves a member's session to the organization named in the URL.
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            if "orgId=9" in self.path:
                self.send_header("Set-Cookie", f"grafana_session=second; HttpOnly; Path={prefix or '/'}; SameSite=Lax")
            self.end_headers()
            self.wfile.write(b"<html><body><table><tr><td>34 W</td></tr></table></body></html>")
        elif path.startswith("/session/"):
            # Each UUID receives a separate WebKit store, on the same origin.
            value = path.split("/")[-1]
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Cache-Control", "no-store")
            if value in ("first", "second", "expired", "html"):
                self.send_header("Set-Cookie", f"grafana_session={value}; HttpOnly; Path={prefix or '/'}; SameSite=Lax")
            self.end_headers()
            self.wfile.write(b"<html><body>Browser session fixture</body></html>")
        elif path == "/api/org":
            self.send({"id": 7, "name": "Preview organization"})
        elif path == "/api/user":
            session = SimpleCookie(self.headers.get("Cookie", "")).get("grafana_session")
            value = session.value if session else None
            if self.headers.get("Authorization"):
                self.send({"message": "Browser verification must use cookies"}, 403)
            elif value == "html":
                self.send("<html><body>Sign in</body></html>", content_type="text/html")
            elif value in ("first", "second"):
                org = 7 if value == "first" else 9
                self.send({"id": 35 + org, "login": f"viewer-{org}", "orgId": org})
            else:
                self.send({"message": "Missing or expired browser session"}, 401)
        elif self.path == "/cache-counts":
            with lock:
                self.send(dict(counts))
        elif self.path.startswith("/render-"):
            key = self.path.split("?")[0].removeprefix("/render-")
            with lock:
                counts[key] = counts.get(key, 0) + 1
                attempt = counts[key]
            content = ""
            if key == "delayed":
                content = '<script>setTimeout(() => {document.body.innerHTML = "<pre><code>Panel ready</code></pre>"}, 1200)</script>'
            elif key == "image":
                content = """<div id="reactRoot"><div class="panel-content">
                    <img width="40" height="40" src="data:image/svg+xml,%3Csvg%20xmlns='http://www.w3.org/2000/svg'%20width='40'%20height='40'%3E%3Ccircle%20cx='20'%20cy='20'%20r='16'/%3E%3C/svg%3E">
                    </div></div>"""
            elif key == "layout":
                content = '<script>document.body.textContent = innerWidth + " x " + innerHeight</script>'
            elif key == "spinner":
                content = ('<div role="status" aria-label="Loading"></div>'
                           '<div>Loading ...<div data-testid="Spinner"></div></div>'
                           '<script>setTimeout(() => {document.body.innerHTML = "<h2>Panel title</h2>"}, 1500)</script>')
            elif key == "failure" or (key == "failure-once" and attempt == 1):
                content = '<div role="alert">Failed to load dashboard</div>'
            elif key == "warning":
                content = '<h2>Panel title</h2><div role="alert">Annotations failed</div>'
            elif key == "failure-once":
                content = '<h2>Panel title</h2>'
            elif key == "recover" and attempt > 1:
                content = 'Recovered panel'
            self.send('<html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head><body>' + content + '</body></html>', content_type="text/html")
        elif self.path.startswith("/cache-page"):
            with lock:
                counts["pages"] += 1
            time.sleep(0.3)
            self.send('<html><body><h1>Cached interactive panel</h1><input id="value" value="original"><div style="height:2000px">Scroll state</div></body></html>', content_type="text/html")
        elif self.path.startswith("/d-solo/"):
            with lock:
                counts["pages"] += 1
            super().do_GET()
        else:
            super().do_GET()

    def do_POST(self):
        if self.path == "/api/ds/query":
            with lock:
                counts["queries"] += 1
                counts["activeQueries"] += 1
                counts["peakQueries"] = max(counts["peakQueries"], counts["activeQueries"])
            time.sleep(0.3)
        try:
            super().do_POST()
        except (BrokenPipeError, ConnectionResetError):
            pass  # Superseded and disposed sessions deliberately cancel requests.
        finally:
            if self.path == "/api/ds/query":
                with lock:
                    counts["activeQueries"] -= 1

if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 18765), CacheHandler).serve_forever()
