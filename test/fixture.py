"""Loopback-only WordPress-shaped site, for reproducible comparison."""
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

p = argparse.ArgumentParser()
p.add_argument("port", type=int)
p.add_argument("--non-wordpress", action="store_true")
p.add_argument("--pagination", action="store_true")
options = p.parse_args()

pages = {
    "/": ("Fixture home", "home page", "Welcome to the sample site."),
    "/notes/": ("Notes & examples", "single single-post postid-17", "A short fixture post."),
    "/second/": ("Second note", "single single-post postid-18", "A second post for shell detection."),
    "/category/news/": ("News", "archive category category-id-3", "The sample archive."),
    "/category/updates/": ("Updates", "archive category category-id-4", "Another sample archive."),
}

class Site(BaseHTTPRequestHandler):
    def do_GET(self):
        uri = urlsplit(self.path)
        query = parse_qs(uri.query)
        origin = f"http://127.0.0.1:{options.port}"
        headers = {}
        code = 200
        mime = "text/html; charset=utf-8"
        path = uri.path
        if options.non_wordpress:
            body = "<!doctype html><title>Static fixture</title>" if path == "/" else ""
            code = 200 if path == "/" else 404
        elif path.startswith("/wp-json"):
            mime = "application/json"
            route = path.removeprefix("/wp-json").strip("/")
            if not route:
                value = {"namespaces": ["wp/v2"], "name": "Fixture WP", "description": "Local test site"}
            elif route == "wp/v2/types":
                value = {"post": {"slug": "post", "rest_base": "posts", "name": "Posts"}}
            elif route == "wp/v2/posts":
                value = [
                    {"id": 17, "type": "post", "link": origin + "/notes/", "title": {"rendered": "Notes &amp; examples"}, "date_gmt": "2026-06-01T13:10:00", "modified_gmt": "2026-06-02T13:10:00", "excerpt": {"rendered": "<p>Test note</p>"}, "categories": [3]},
                    {"id": 18, "type": "post", "link": origin + "/second/", "title": {"rendered": "Second note"}, "date_gmt": "2026-05-01T13:10:00"},
                ]
            elif route == "wp/v2/categories":
                value = [{"id": 3, "name": "News", "slug": "news", "count": 2, "link": origin + "/category/news/"},
                         {"id": 4, "name": "Updates", "slug": "updates", "count": 1, "link": origin + "/category/updates/"}]
            else:
                value = []
            if isinstance(value, list):
                headers = {"X-WP-Total": str(len(value)), "X-WP-TotalPages": "1"}
                value = value[:int(query.get("per_page", ["100"])[0])]
            body = json.dumps(value)
        elif path == "/robots.txt":
            mime, body = "text/plain", f"Sitemap: {origin}/wp-sitemap.xml\n"
        elif path == "/wp-sitemap.xml":
            mime = "application/xml"
            body = "<urlset>" + "".join(f"<url><loc>{origin}{page}</loc></url>" for page in pages) + "</urlset>"
        elif path == "/wp-content/themes/example/style.css":
            mime, body = "text/css", '@import "palette.css"; main { padding: 20px; border: 1px solid #987; background-image: url(../../uploads/dot.svg); background-repeat: no-repeat; background-position: right bottom; }'
        elif path == "/wp-content/themes/example/palette.css":
            mime, body = "text/css", "body { font: 18px system-ui; background: #f9f8f7; color: #231; margin: 20px; }"
        elif path == "/wp-content/uploads/dot.svg":
            mime, body = "image/svg+xml", '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><circle cx="10" cy="10" r="8" fill="teal"/></svg>'
        elif path in pages:
            title, style, copy = pages[path]
            if query.get("paged") == ["2"]:
                copy = "Page two of the archive."
            paging = '<a href="?paged=2">Next page</a>' if path == "/category/news/" and "paged" not in query and options.pagination else ""
            body = f'''<!doctype html><html lang="en"><head><title>{title}</title>
<meta name="generator" content="WordPress 6.9">
<link rel="https://api.w.org/" href="{origin}/wp-json/">
<link rel="stylesheet" href="/wp-content/themes/example/style.css"></head>
<body class="{style}"><header><nav><ul><li class="menu-item"><a href="/">Home</a></li>
<li class="menu-item"><a href="/notes/">Notes</a></li><li class="menu-item"><a href="/category/news/">News</a></li></ul></nav></header>
<main><h1>{title}</h1><p>{copy}</p><img src="/wp-content/uploads/dot.svg" alt="Dot">{paging}</main><footer>Local fixture</footer>
<script>document.documentElement.dataset.ready="true";</script></body></html>'''
        else:
            code, body = 404, "<title>Missing</title>"
        self.send_response(code)
        self.send_header("Content-Type", mime)
        for key, val in headers.items():
            self.send_header(key, val)
        self.end_headers()
        self.wfile.write(body.encode())

ThreadingHTTPServer(("127.0.0.1", options.port), Site).serve_forever()
