# flix-web-jdk

The JDK `HttpServer` adapter for `flix-web-core`. All Java interop is confined here. Routing decisions are made by the core (`router`).

## What's included

- `Main.flix` — `serve(port, routes)` / `appHandler` / `toRequest` / `readBody` / `readHeaders` / `formatLog` / `respond`. `main` is just `serve(8080, app())`. It reads the UTF-8 request body, forwards the `Content-Type` request header, and logs one line per request (`METHOD /path -> status`).
- `test/TestJdk.flix` — 23 tests covering core routing, log formatting, query decoding, header passing, and live JDK `HttpServer` request/response behavior.

## Dependencies

```toml
[dependencies]
"github:eterny13/flix-web-core" = { version = "0.5.0", mount = "core", security = "plain" }
```

Flix dependencies only support packages published on GitHub; there are no local-path dependencies. This package resolves `flix-web-core` v0.5.0 from GitHub.

## How to verify without a published core

`scripts/build-integration.sh` at the repository root assembles the core and the adapter into a single temporary project and runs `check` / `test` / server startup + curl. It lets you verify everything right now without a GitHub dependency. The CI `integration` job uses the same script.

## Running it

```sh
java -jar flix.jar check
java -jar flix.jar test        # 23 tests
java -jar flix.jar run         # starts at http://localhost:8080/
```

## Limitations

- All request headers are forwarded into `Request.headers` (Step 6). Names keep the casing Java reports (e.g. `Content-type`); `Request.header` is case-insensitive.
- The request body is limited to 1 MiB; a larger body gets `413` with `{"error":"payload too large"}` before routing. The limit is read with `readNBytes(limit + 1)`, so oversized bodies are never fully buffered.
- Response headers from `Response.headers` (e.g. `Allow`, `X-Content-Type-Options`) are written to the Java exchange. 1xx / 204 / 304 responses are sent without a body or `Content-Type` (`sendResponseHeaders(code, -1)`).
