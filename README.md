# flix-web-jdk

The JDK `HttpServer` adapter for `flix-web-core`. All Java interop is confined here. Routing decisions are made by the core (`router`).

## What's included

- `Main.flix` — `serve(port, routes)` / `appHandler` / `toRequest` / `respond`. `main` is just `serve(8080, app())`.
- `test/TestJdk.flix` — 4 tests that hit the core demo routes through the adapter.

## Dependencies and release order

```toml
[dependencies]
"github:eterny13/flix-web-core" = { version = "0.1.0", mount = "core", security = "plain" }
```

Flix dependencies only support published GitHub packages; there are no local path dependencies. As a result, `flix check` / `flix test` for this package only pass after `flix-web-core` v0.1.0 is released on GitHub. The release order is:

1. Create the `flix-web-core` repository (`github:eterny13/flix-web-core`) and publish v0.1.0 with `flix release`.
2. Then create the `flix-web-jdk` repository (`github:eterny13/flix-web-jdk`) and publish v0.1.0 with `flix release`.

## How to check before release

`scripts/build-integration.sh` at the repository root assembles core and adapter into one temporary project and runs `check` / `test` / server startup + curl. You can verify it right now without a GitHub dependency. The `integration` CI job uses the same script.

## Running (after core is published)

```sh
java -jar flix.jar check
java -jar flix.jar test        # 4 tests
java -jar flix.jar run         # starts at http://localhost:8080/
```

## Limitations

- The request body is not read yet. `POST /users` returns 201, but the submitted body is not appended after `Created: `.
- Request headers are not copied into `Request` yet.
