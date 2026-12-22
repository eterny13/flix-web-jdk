# flix-web-jdk

The JDK `HttpServer` adapter for `flix-web-core`. All Java interop is confined here. Routing decisions are made by the core (`router`).

## 0.6.1

Preserves literal question marks and all subsequent parameters in an HTTP
query string. Encoded delimiters and UTF-8 continue to be decoded once by
core 0.7.0. No core upgrade is needed.

## What's included

- `Main.flix` — `serve(port, routes)` / `appHandler` / `toRequest` / `readBody` / `readHeaders` / `formatLog` / `respond` / `loadStaticDir`. `main` is `serve(8080, appWith(loadStaticDir("static")))`: it reads `static/` into memory once at startup, writes text and binary response bodies (raw bytes for PNGs etc.), omits the body on HEAD while keeping status and headers, reads the UTF-8 request body, forwards request headers, and logs one line per request (`METHOD /path -> status`).
- `test/TestJdk.flix` — 44 tests covering core routing, log formatting, query decoding, header passing, static directory loading (relative keys, missing directory, symlink-free walk), static serving (content types, 404, traversal, byte-exact PNG, ETag/304, ranges), cookies, forms, redirects, HEAD, CORS preflight, and live JDK `HttpServer` request/response behavior.
- `static/` — the demo assets (`index.html`, `style.css`, `app.js`, `hello.txt`, `docs/notes.txt`, `img/pixel.png`).

## Dependencies

```toml
[dependencies]
"github:eterny13/flix-web-core" = { version = "0.7.0", mount = "core", security = "plain" }
```

Flix dependencies only support packages published on GitHub; there are no local-path dependencies. This package resolves `flix-web-core` v0.7.0 from GitHub.

## How to verify without a published core

`scripts/build-integration.sh` at the repository root assembles the core and the adapter into a single temporary project and runs `check` / `test` / server startup + curl. It lets you verify everything right now without a GitHub dependency. The CI `integration` job uses the same script.

## Running it

```sh
java -jar flix.jar check
java -jar flix.jar test        # 44 tests
java -jar flix.jar run         # starts at http://localhost:8080/
# GET /static/index.html serves static/index.html (and css/js/png/nested files).
# Files are read at startup; restart after changing them.
```

## Limitations

- All request headers are forwarded into `Request.headers` (Step 6). Names keep the casing Java reports (e.g. `Content-type`); `Request.header` is case-insensitive.
- The request body is limited to 1 MiB; a larger body gets `413` with `{"error":"payload too large"}` before routing. The limit is read with `readNBytes(limit + 1)`, so oversized bodies are never fully buffered.
- Static files are loaded into memory at startup. Symlinks are skipped, and a request path only matches an exact key from that walk, so traversal cannot escape the directory even before `safeRelativePath` rejects `..`. Changes on disk need a restart. Static responses include a deterministic ETag and support `If-None-Match` (304) and single byte ranges (206/416); `If-Modified-Since` / `If-Range` and multi-range requests are not handled.
- Response headers from `Response.headers` (e.g. `Allow`, `X-Content-Type-Options`) are written to the Java exchange. 1xx / 204 / 304 responses and HEAD responses are sent without a body (`sendResponseHeaders(code, -1)`); 1xx / 204 / 304 also omit `Content-Type`.
