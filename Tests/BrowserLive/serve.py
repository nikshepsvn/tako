"""The pages of Tests/BrowserLive, and a port no page may reach. usage: serve.py <pages> <folder>
Writes the two ports to <folder>/ports and each request that reached the second to <folder>/hits."""
import functools
import http.server
import os
import sys
import threading

pages, folder = sys.argv[1:3]
hits = open(os.path.join(folder, "hits"), "a", buffering=1)


class Pages(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path.startswith("/ok"):
            return self.answer(b"ok", {"Content-Type": "text/plain"})
        if self.path.startswith("/sign-in"):
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="live"')
            self.send_header("Content-Length", "0")
            return self.end_headers()
        if self.path.startswith("/file.zip"):
            return self.answer(b"PK", {"Content-Type": "application/zip", "Content-Disposition": "attachment; filename=file.zip"})
        super().do_GET()

    def answer(self, body, headers):
        self.send_response(200)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Secret(Pages):
    def do_GET(self):
        hits.write(self.path + "\n")
        self.answer(b"secret", {"Content-Type": "text/plain", "Access-Control-Allow-Origin": "*"})


class V6(http.server.ThreadingHTTPServer):
    address_family = 30  # AF_INET6 on macOS; takes IPv4 too


site = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Pages, directory=pages))
secret = V6(("::", 0), Secret)
threading.Thread(target=secret.serve_forever, daemon=True).start()
with open(os.path.join(folder, "ports.new"), "w") as file:
    file.write(f"{site.server_address[1]} {secret.server_address[1]}\n")
os.rename(os.path.join(folder, "ports.new"), os.path.join(folder, "ports"))
site.serve_forever()
