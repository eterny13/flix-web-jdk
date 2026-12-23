# flix-web-jdk

The JDK `HttpServer` adapter for `flix-web-core`. All Java interop is confined here. Routing decisions are made by the core (`router`).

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
- `main()` runs the standalone demo on port 8080 and reads the `static/`
  directory relative to the current working directory. Applications should
  call `serve` or `serveOn` instead.

Both server functions are blocking, return `Unit` and have the `IO` effect.
Stop the server process with Ctrl-C. The route handlers themselves are pure
`Request -> Response` functions supplied by the core package, not `IO` handlers.
The adapter has no public server handle, programmatic shutdown, or TLS setup API.

## Quickstart: your own application

Requires Java 21 and Flix 0.81.0. This example targets JDK 0.7.1 and core
0.9.0; both GitHub package releases must be available to resolve these
dependencies. Declare core explicitly to use route groups and typed query
helpers, and mount core as `plain` and the JDK adapter as `unrestricted`.

`flix.toml`:

```toml
[package]
version = "0.1.0"
flix = "0.81.0"

[dependencies]
"github:eterny13/flix-web-core" = { version = "0.9.0", mount = "core", security = "plain" }
"github:eterny13/flix-web-jdk" = { version = "0.7.1", mount = "jdk", security = "unrestricted" }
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
- `test/TestJdk.flix` — 53 tests covering routing, logs, query decoding, headers, static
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
declare core 0.9.0 as shown above to use newer core APIs such as route groups
and typed query helpers.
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
java -jar /path/to/flix.jar test # 53 tests
java -jar /path/to/flix.jar run # starts on port 8080
# GET /static/index.html serves static/index.html (and css/js/png/nested files).
# Files are read at startup; restart after changing them.
```

## Limitations

- All request headers are forwarded into `Request.headers` (Step 6). Names keep the casing Java reports (e.g. `Content-type`); `Request.header` is case-insensitive.
- The request body is limited to 1 MiB; a larger body gets `413` with `{"error":"payload too large"}` before routing. The limit is read with `readNBytes(limit + 1)`, so oversized bodies are never fully buffered.
- In the bundled demo, static files are loaded into memory at startup. Symlinks are skipped, and a request path only matches an exact key from that walk, so traversal cannot escape the directory even before `safeRelativePath` rejects `..`. Changes on disk need a restart. With the standalone adapter's minimum core 0.7.0 dependency, static responses include a deterministic ETag and support `If-None-Match` (304) and single byte ranges (206/416); `If-Modified-Since` / `If-Range` and multi-range requests are not handled by that core version. Consumers can select a newer compatible core for additional static-file features.
- Response headers from `Response.headers` (e.g. `Allow`, `X-Content-Type-Options`, multiple `Set-Cookie` values) are forwarded to the Java exchange. The adapter owns `Transfer-Encoding` and `Content-Length`: user-supplied framing headers are filtered case-insensitively, and regular responses are framed using the actual UTF-8/binary byte count (zero for empty responses).
- HEAD never transmits a body. A nonempty text or materialized binary body represents the hypothetical GET representation and supplies its byte length. A handler that deliberately returns empty text for HEAD may supply a single ASCII-decimal, nonnegative `Content-Length` up to Int64 max as metadata; otherwise the adapter omits the length. It is the handler's responsibility that metadata (or any represented body) matches the corresponding GET response.
- 204 and informational statuses do not include a body or framing headers. A 205 has `Content-Length: 0` and no body. A 304 has no body and omits length unless the handler explicitly provides valid length metadata matching the corresponding 200 representation. For 1xx / 204 / 205 / 304, the adapter does not add its usual `Content-Type` header. The adapter is a single-response server; it does not support sending an informational response followed by a final response (e.g. 103 Early Hints), protocol upgrades, or streaming.
