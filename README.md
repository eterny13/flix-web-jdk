# flix-web-jdk

The JDK `HttpServer` adapter for `flix-web-core`. All Java interop is confined here. Routing decisions are made by the core (`router`).

## 0.11.0

Applications can now choose how to parse the raw query string. Pass
`Web.Request.parseQueryUnique` from core 0.12.0 to reject repeated names
with JSON 400, or supply your own pure parser. Existing server entry points
continue to keep the last value for each name.

## 0.10.0

- Adds a programmatic non-blocking server handle (`Server`) with `start`,
  `startOn`, `startWithLimit`, `startOnWithLimit`,
  `startHandlerOnWithLimit`, `serverPort`, and `stopServer(server, delaySeconds)`.
- Adds `serveHandlerOnWithLimit(host, port, maxBodyBytes, handler)` so
  applications can serve a globally wrapped `Handler` (such as
  `Web.Middleware.wrapRouter(...)`) while keeping transport framing and body
  limits.
- Catches unhandled `java.lang.Exception` thrown inside route handlers and
  returns JSON `500 Internal Server Error` with `Connection: close` (logging
  the final `500` status) instead of dropping the connection without a status.

## 0.9.0

- Exports `pub def loadStaticDir(rootName: String): StaticFiles \ IO` so
  dependent applications can load static asset directories using the adapter's
  symlink-skipping loader. Symlinks are checked before inspecting regular-file
  status, directory walk streams are always closed, and missing, unreadable,
  or invalid paths return an empty table.
- Adds fail-closed outbound response validation: responses with statuses
  outside `200..599` (including interim `1xx`), invalid/empty `Content-Type`
  on responses with bodies, invalid header names, or non-ASCII / control /
  CRLF / `obs-fold` header values return JSON `500` with `Connection: close`.
- Unrecognized HTTP methods now return JSON `501 Not Implemented` with
  `Connection: close` instead of a bare `405` without `Allow`.
- Access logs use the raw percent-encoded URI path (falling back to `"/"` on
  null/empty paths), reflect any `500` downgrade status, and strip ASCII
  control bytes (`0x00..0x1F`, `0x7F`) while preserving valid UTF-8.

## 0.8.0

The adapter rejects a request-body read failure with JSON HTTP 400 rather
than routing it as an empty body. A body above the configured byte limit
still receives 413. Failed or oversized body reads are rejected before
routing and close the connection; a peer that has already disconnected may
not receive an error response. Normal empty requests and valid keep-alive
requests are unaffected.

The new `serveWithLimit` and `serveOnWithLimit` entry points accept an explicit
request-body size limit. Existing `serve` and `serveOn` retain the 1 MiB default.

## 0.7.1

The HTTP adapter owns response framing. Responses use the exact UTF-8 or
binary byte length; empty responses use zero-length framing instead of
chunked transfer. HEAD includes the length of a materialized representation
without transmitting its bytes. Conflicting application framing headers can
no longer produce contradictory HTTP messages. See the limitations below
for explicit HEAD/304 length metadata.

## 0.7.0

The adapter can now be called by a separate Flix application as a mounted
package. Previously, the server entry point was private and only the bundled
demo could call it. Version 0.7.0 adds `serveOn(host, port, routes)` for an
explicit bind address and corrects HTTP 205 Reset Content responses to omit the
body.

## 0.6.1

Preserves literal question marks and all subsequent parameters in an HTTP
query string. Encoded delimiters and UTF-8 continue to be decoded once by
core 0.7.0. No core upgrade is needed.

## Public entry points

- `serve(port, routes)` starts an HTTP server on the given port, listening on
  the wildcard (all local interfaces) address.
- `serveOn(host, port, routes)` starts an HTTP server bound to the specified
  host/address. Use `"127.0.0.1"` for an IPv4 loopback-only development server.
- `serveWithLimit(port, maxBodyBytes, routes)` and
  `serveOnWithLimit(host, port, maxBodyBytes, routes)` (since 0.8.0) accept an
  explicit maximum request body size in bytes. `0` accepts only empty bodies;
  `maxBodyBytes` must be between 0 and 2147483646 inclusive, otherwise
  `IllegalArgumentException` is thrown before address binding. Use an
  application-appropriate limit; these APIs buffer accepted bodies, and the
  limit is per request, not a bound on memory used by concurrent requests.
- `start(port, routes)`, `startOn(host, port, routes)`,
  `startWithLimit(port, maxBodyBytes, routes)`,
  `startOnWithLimit(host, port, maxBodyBytes, routes)`, and
  `startHandlerOnWithLimit(host, port, maxBodyBytes, handler)` (since 0.10.0)
  return a non-blocking `Server` handle. Use `serverPort(server)` to inspect
  an ephemeral bound port (`0`) and `stopServer(server, delaySeconds)` to stop
  the server and shut down its executor.
- `serveHandlerOnWithLimit(host, port, maxBodyBytes, handler)` (since 0.10.0)
  blocks like `serveOnWithLimit` while accepting a single pure `Handler`
  (e.g. from `Web.Middleware.wrapRouter`).
- `loadStaticDir(rootName)` (public since 0.9.0) loads every regular
  non-symlink file under `rootName` into an in-memory `StaticFiles` table.
  Missing, unreadable, or invalid paths return an empty table.
- `main()` runs the standalone demo on port 8080 and reads the `static/`
  directory relative to the current working directory. Applications should
  call `serve*` or `start*` instead.

The `serve*` functions are blocking and return `Unit \ IO` (stop with Ctrl-C).
The `start*` functions are non-blocking and return `Server \ IO`. Route
handlers themselves are pure `Request -> Response` functions supplied by the
core package, not `IO` handlers. There is no built-in TLS setup API.

## Custom query parsing

`startHandlerOnWithQueryParser(host, port, maxBodyBytes, parse, h)` returns a
`Server`. The blocking variant is `serveHandlerOnWithQueryParser` with the
same arguments. Both accept a `QueryParser` of type
`String -> Result[Response, Map[String, String]]`.

After the body passes the size and read checks, the parser receives the
raw query without the leading `?`, or `""` if absent. An `Ok` map becomes
`Request.queryParams` directly. An `Err` response bypasses the handler
and its middleware, including CORS. The adapter still validates the
response and logs the final status. Parser exceptions receive the same
500 handling as handler exceptions.

To reject duplicate names such as `?limit=1&%6Cimit=2` across all routes,
keep the quickstart's `routes()` and replace its server import and `main`
with the following code.

```flix
use core::Web.Request.parseQueryUnique
use core::Web.Route.routerHandler
use jdk::serveHandlerOnWithQueryParser

def main(): Unit \ IO =
    serveHandlerOnWithQueryParser("127.0.0.1", 8080, 1048576,
        parseQueryUnique, routerHandler(routes()))
```

## Quickstart: your own application

Requires Java 21 and Flix 0.81.0. This example targets JDK 0.11.0 and core
0.12.0. Both GitHub package releases must be available to resolve these
dependencies. Declare core explicitly to use route groups, typed query/form
helpers, and global router middleware, and mount core as `plain` and the JDK
adapter as `unrestricted`.

`flix.toml`:

```toml
[package]
version = "0.1.0"
flix = "0.81.0"

[dependencies]
"github:eterny13/flix-web-core" = { version = "0.12.0", mount = "core", security = "plain" }
"github:eterny13/flix-web-jdk" = { version = "0.11.0", mount = "jdk", security = "unrestricted" }
```

`src/Main.flix`:

```flix
use core::Web.Route.{Route, get, group}
use core::Web.Response.ok
use core::Web.Request.{optionalInt32QueryParam, optionalBoolQueryParam}
use jdk::serveOn

def routes(): List[Route] =
    group("/api",
        get("/health", _ -> ok("ready")) ::
        get("/products", req -> match optionalInt32QueryParam("limit", req) {
            case Err(res) => res
            case Ok(limit) => match optionalBoolQueryParam("archived", req) {
                case Err(res) => res
                case Ok(archived) =>
                    ok("limit=${Option.getWithDefault(20, limit)}; archived=${Option.getWithDefault(false, archived)}")
            }
        }) :: Nil)

def main(): Unit \ IO =
    serveOn("127.0.0.1", 8080, routes())
```

From the new project's directory:

```sh
java -jar /path/to/flix.jar check
java -jar /path/to/flix.jar run
```

In another terminal:

```sh
curl -i http://127.0.0.1:8080/api/health          # 200, ready
curl -i http://127.0.0.1:8080/health              # 404
curl -i -X POST http://127.0.0.1:8080/api/health  # 405
curl -i 'http://127.0.0.1:8080/api/products'     # 200, limit=20; archived=false
curl -i 'http://127.0.0.1:8080/api/products?limit=10&archived=true' # 200, limit=10; archived=true
curl -i 'http://127.0.0.1:8080/api/products?limit=abc' # 400, JSON error
```

## What's included

- `Main.flix` — implements the server API and internal HTTP transport helpers.
  The adapter writes UTF-8 text or binary response bodies, omits the body on
  HEAD, reads request bodies and headers, and logs one access line per
  request (`METHOD /path -> status`). The demo loads static files at startup.
- `test/TestJdk.flix` — tests covering routing, logs, query decoding, headers, static
  files, cookies, forms, redirects, HEAD, CORS preflight and live HTTP behavior.
- `static/` — assets included in the demo (`index.html`, `style.css`, `app.js`,
  `hello.txt`, `docs/notes.txt`, `img/pixel.png`).

## Dependencies

```toml
[dependencies]
"github:eterny13/flix-web-core" = { version = "0.7.0", mount = "core", security = "plain" }
```

This is the adapter's own dependency declaration. Its standalone checks
continue to use the released core 0.7.0. Consumer applications can explicitly
declare core 0.12.0 as shown above to use newer core APIs such as route groups,
typed query/form helpers, and global router middleware.
The core package remains pure regardless of which server binds its routes.
Flix dependencies are published on GitHub; there are no local-path dependencies.

## Verification in the monorepo

The integration script at the repository root assembles the core and adapter
sources into a single temporary project and tests HTTP behavior without
waiting for a release. The mounted-consumer CI fixture separately builds
candidate package archives, imports them as distinct dependencies from a
disposable application, and exercises the public server API. It checks a
boundary that the source-assembly and standalone tests do not cover.

## Running the bundled demo

```sh
java -jar /path/to/flix.jar check
java -jar /path/to/flix.jar test
java -jar /path/to/flix.jar run # starts on port 8080
# GET /static/index.html serves static/index.html (and css/js/png/nested files).
# Files are read at startup; restart after changing them.
```

## Limitations

- All request headers are forwarded into `Request.headers` (Step 6). Names keep the casing Java reports (e.g. `Content-type`); `Request.header` is case-insensitive.
- The request body limit is 1 MiB by default, or an explicit per-request
  byte count when using a configurable entry point. The adapter buffers at
  most `limit + 1` bytes for size detection; a larger body gets `413` with
  `{"error":"payload too large"}` before routing. A failed or truncated body
  read gets `400` with `{"error":"invalid request body"}` when the transport
  can respond; the adapter does not call the route handler on either failure,
  and the response requests `Connection: close` rather than reusing it.
  Java's server owns connection cleanup and may drain unread request bytes
  after sending the rejection; neither the byte limit nor the close request
  bounds read/drain duration. Valid empty bodies still reach the handler.
  The configurable limit does not add streaming, a request read deadline,
  slow-client protection, or an aggregate memory/concurrency cap.
- In the bundled demo, static files are loaded into memory at startup. Symlinks are skipped, and a request path only matches an exact key from that walk, so traversal cannot escape the directory even before `safeRelativePath` rejects `..`. Changes on disk need a restart. With the standalone adapter's minimum core 0.7.0 dependency, static responses include a deterministic ETag and support `If-None-Match` (304) and single byte ranges (206/416); `If-Modified-Since` / `If-Range` and multi-range requests are not handled by that core version. Consumers can select a newer compatible core for additional static-file features.
- Response headers from `Response.headers` (e.g. `Allow`, `X-Content-Type-Options`, multiple `Set-Cookie` values) are forwarded to the Java exchange. The adapter owns `Transfer-Encoding` and `Content-Length`: user-supplied framing headers are filtered case-insensitively, and regular responses are framed using the actual UTF-8/binary byte count (zero for empty responses).
- HEAD never transmits a body. A nonempty text or materialized binary body represents the hypothetical GET representation and supplies its byte length. A handler that deliberately returns empty text for HEAD may supply a single ASCII-decimal, nonnegative `Content-Length` up to Int64 max as metadata; otherwise the adapter omits the length. It is the handler's responsibility that metadata (or any represented body) matches the corresponding GET response.
- 204 and 304 do not include a body or framing headers. A 205 has `Content-Length: 0` and no body. A 304 has no body and omits length unless the handler explicitly provides valid length metadata matching the corresponding 200 representation. For 204 / 205 / 304, the adapter does not add its usual `Content-Type` header. Outbound status codes outside `200..599` (including interim `1xx`), invalid/empty `Content-Type` on body-bearing responses, invalid header names, and header values containing non-ASCII bytes, control characters, CRLF, or `obs-fold` fail closed with JSON `500` and `Connection: close`. Unhandled `java.lang.Exception` thrown by a route handler also fails closed with JSON `500` and `Connection: close`. Unrecognized HTTP methods receive JSON `501 Not Implemented` with `Connection: close`. The adapter is a single-response server; it does not support sending an informational response followed by a final response (e.g. 103 Early Hints), protocol upgrades, or streaming.
