import com.sun.net.httpserver.Headers
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpHandler
import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.io.InputStream
import java.io.UncheckedIOException
import java.lang.Exception
import java.lang.IllegalArgumentException
import java.net.InetSocketAddress
import java.nio.file.Files
import java.nio.file.InvalidPathException
import java.nio.file.Path
import java.nio.file.Paths
import java.util.Iterator
import java.util.Objects
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.stream.Stream

use core::Web.App.appWith
use core::Web.Method.{Method, fromString}
use core::Web.Request.{Request, mk, parseQuery, withHeaders}
use core::Web.Response.{Response, status, contentType, body}
use core::Web.Response.{bodyBytes, headers => responseHeaders}
use core::Web.Route.{Route, Handler, router}
use core::Web.StaticFile.{StaticFiles, file, contentType => staticContentType}

/// Adapter boundary: converts a Java HttpExchange into a Flix
/// Request (from the core package), runs the pure router, and
/// writes the Response back. All Java interop (and therefore
/// the IO effect) lives here. The routing decision itself is
/// pure and lives in the core package (flix-web-core).
def respond(exchange: HttpExchange, res: Response): Unit \ IO =
    try {
        let out: Headers = exchange.getResponseHeaders();
        // The transport owns framing. An application-provided Transfer-
        // Encoding or contradictory Content-Length could make a client
        // misinterpret the response body (including the next response).
        List.forEach(match (name, values) ->
            if (isFramingHeader(name))
                ()
            else
                List.forEach(v -> out.add(name, v), values), Map.toList(responseHeaders(res)));
        let code = status(res);
        if (hasNoBody(code)) {
            // 1xx / 204 / 205 / 304 cannot carry a body. Only 304 can
            // carry explicit representation-length metadata; 205 has length 0.
            if (code == 304)
                writeLengthMetadata(out, suppliedLength(res))
            else if (code == 205)
                out.set("Content-Length", "0")
            else
                ();
            exchange.sendResponseHeaders(code, -1i64);
            exchange.close()
        } else {
            out.set("Content-Type", contentType(res));
            if (exchange.getRequestMethod() == "HEAD") {
                // HEAD must send no content. Set metadata manually because
                // HttpServer does not infer Content-Length from a HEAD body.
                writeLengthMetadata(out, headLength(res));
                exchange.sendResponseHeaders(code, -1i64);
                exchange.close()
            } else
                respondBody(exchange, res)
        }
    } catch {
        case _: IOException =>
            exchange.close();
            println("Failed to write response")
        case _: IllegalArgumentException =>
            exchange.close();
            println("Failed to write response")
    }

/// Fail-closed validation of outbound status code, Content-Type, and
/// non-framing response headers before writing to JDK HttpServer.
/// Rejects interim 1xx and out-of-range statuses, CRLF/obs-fold, CTLs,
/// non-ASCII header values, and invalid header names.
def sanitizeResponse(res: Response): Response =
    let code = status(res);
    let validStatus = code >= 200 and code <= 599;
    let validCt = hasNoBody(code) or (not String.isEmpty(contentType(res)) and isValidHeaderValue(contentType(res)));
    let validHeaders = List.forAll(match (name, values) ->
        if (isFramingHeader(name))
            true
        else
            isValidHeaderName(name) and List.forAll(isValidHeaderValue, values),
        Map.toList(responseHeaders(res)));
    if (validStatus and validCt and validHeaders)
        res
    else
        rejectBody(500, "Internal Server Error")

def isValidHeaderName(name: String): Bool =
    let bs = Vector.toList(String.toBytes(name));
    not List.isEmpty(bs) and List.forAll(isHeaderTokenByte, bs)

def isHeaderTokenByte(b: Int8): Bool =
    (b >= 48i8 and b <= 57i8) or (b >= 65i8 and b <= 90i8) or (b >= 97i8 and b <= 122i8) or
    b == 33i8 or b == 35i8 or b == 36i8 or b == 37i8 or b == 38i8 or b == 39i8 or
    b == 42i8 or b == 43i8 or b == 45i8 or b == 46i8 or b == 94i8 or b == 95i8 or
    b == 96i8 or b == 124i8 or b == 126i8

/// Printable US-ASCII or HTAB only; blocks CR/LF, obs-fold, NUL, CTLs,
/// DEL, and non-ASCII bytes.
def isValidHeaderValue(value: String): Bool =
    List.forAll(b -> b == 9i8 or (b >= 32i8 and b <= 126i8), Vector.toList(String.toBytes(value)))

def isFramingHeader(name: String): Bool =
    let lower = String.toLowerCase(name);
    lower == "content-length" or lower == "transfer-encoding"

/// HEAD/304 may carry Content-Length metadata for a corresponding GET/200.
/// Only a single nonnegative ASCII decimal that fits Int64 is accepted.
/// Ordinary response bodies always use the adapter's measured byte length.
def suppliedLength(res: Response): Option[Int64] =
    let values = List.foldLeft((acc, kv) -> match kv {
        case (name, vs) =>
            if (String.toLowerCase(name) == "content-length")
                List.append(acc, vs)
            else
                acc
    }, Nil, Map.toList(responseHeaders(res)));
    match values {
        case value :: Nil =>
            if (not String.isEmpty(value) and
                not List.exists(b -> b < 48i8 or b > 57i8, Vector.toList(String.toBytes(value))))
                Int64.fromString(value)
            else
                None
        case _ => None
    }

/// A materialized representation supplies its actual UTF-8/binary length.
/// For an empty text body (e.g. an explicit HEAD handler with no
/// representation), use validated metadata if supplied, otherwise omit.
def headLength(res: Response): Option[Int64] =
    match bodyBytes(res) {
        case Some(bs) => Some(Int32.toInt64(List.length(bs)))
        case None =>
            if (String.isEmpty(body(res)))
                suppliedLength(res)
            else
                Some(Int32.toInt64(Vector.length(String.toBytes(body(res)))))
    }

def writeLengthMetadata(out: Headers, length: Option[Int64]): Unit \ IO =
    match length {
        case Some(n) => out.set("Content-Length", "${n}")
        case None => ()
    }

/// Write text and binary bodies from the same exact bytes used to determine
/// the fixed response length. A zero-length body uses -1, not HttpServer's
/// length 0 (which selects chunked framing).
def respondBody(exchange: HttpExchange, res: Response): Unit \ IO =
    region rc {
        let arr = match bodyBytes(res) {
            case Some(bs) => List.toArray(rc, bs)
            case None => Vector.toArray(rc, String.toBytes(body(res)))
        };
        let n = Array.length(arr);
        if (n == 0) {
            exchange.sendResponseHeaders(status(res), -1i64);
            exchange.close()
        } else {
            exchange.sendResponseHeaders(status(res), Int32.toInt64(n));
            let stream = exchange.getResponseBody();
            stream.write(arr);
            stream.close()
        }
    }

/// True for statuses that must not have a response body.
def hasNoBody(code: Int32): Bool =
    code < 200 or code == 204 or code == 205 or code == 304

/// Default request body limit: 1 MiB.
def defaultMaxBodyBytes(): Int32 = 1048576

/// Rejecting a request body leaves unread or invalid framing, so do not
/// reuse its connection for a subsequent request.
def rejectBody(code: Int32, message: String): Response =
    Response.withHeader("Connection", "close", Response.errorJson(code, message))

/// Reads the request body as a UTF-8 string, reading at most `limit + 1`
/// bytes. `Err` distinguishes oversized bodies (413) from body I/O
/// failures (400), while `Ok("")` is a genuinely valid empty body.
/// Do not close a rejected input stream before writing the response:
/// HttpServer may attempt to drain unread data on close. The transport
/// response closes the exchange/connection after the rejection, and a
/// disconnected peer might not receive the status.
def readBody(exchange: HttpExchange, limit: Int32): Result[Response, String] \ IO =
    try {
        let stream: InputStream = exchange.getRequestBody();
        let bytes = stream.readNBytes(limit + 1);
        if (Array.length(bytes) > limit)
            Err(rejectBody(413, "payload too large"))
        else {
            stream.close();
            Ok(String.fromBytes(Array.toVector(bytes)))
        }
    } catch {
        case _: IOException => Err(rejectBody(400, "invalid request body"))
    }

/// Reads every request header from the Java exchange.
/// Header names keep the casing Java reports; `Request.header` looks
/// them up case-insensitively. Multiple values are kept in order.
def readHeaders(exchange: HttpExchange): Map[String, List[String]] \ IO =
    let reqHeaders: Headers = exchange.getRequestHeaders();
    collectHeaders(reqHeaders, reqHeaders.keySet().iterator(), Map.empty())

def collectHeaders(
    reqHeaders: Headers,
    keys: Iterator[String],
    acc: Map[String, List[String]]
): Map[String, List[String]] \ IO =
    if (keys.hasNext()) {
        let name = Objects.toString(keys.next());
        let vs = collectValues(reqHeaders, name, 0, reqHeaders.get(name).size());
        collectHeaders(reqHeaders, keys, Map.insert(name, vs, acc))
    } else
        acc

def collectValues(reqHeaders: Headers, name: String, i: Int32, n: Int32): List[String] \ IO =
    if (i >= n)
        Nil
    else
        Objects.toString(reqHeaders.get(name).get(i)) :: collectValues(reqHeaders, name, i + 1, n)

/// Returns the decoded URI path, falling back to "/" when null or empty.
def decodedRequestPath(exchange: HttpExchange): String \ IO =
    match Object.toOption(exchange.getRequestURI().getPath()) {
        case Some(p) => if (String.isEmpty(p)) "/" else p
        case None => "/"
    }

/// Returns the raw (percent-encoded) URI path for access logging,
/// falling back to "/" when null or empty.
def rawRequestPath(exchange: HttpExchange): String \ IO =
    match Object.toOption(exchange.getRequestURI().getRawPath()) {
        case Some(p) => if (String.isEmpty(p)) "/" else p
        case None => "/"
    }

/// Parses the raw query (without '?', empty when absent) or rejects the request.
pub type alias QueryParser = String -> Result[Response, Map[String, String]]

def defaultQueryParser(raw: String): Result[Response, Map[String, String]] =
    Ok(parseQuery(raw))

/// Finish reading the bounded body before calling application code, so a
/// parser rejection can use the same response path as a handler response.
def dispatch(exchange: HttpExchange, method: Method, limit: Int32, parse: QueryParser, h: Handler): Response \ IO =
    match readBody(exchange, limit) {
        case Err(res) => res
        case Ok(reqBody) =>
            let raw = Option.getWithDefault("", Object.toOption(exchange.getRequestURI().getRawQuery()));
            try {
                match parse(raw) {
                    case Err(res) => res
                    case Ok(qs) =>
                        let req = mk(method, decodedRequestPath(exchange), qs, reqBody);
                        h(withHeaders(readHeaders(exchange), req))
                }
            } catch {
                case _: Exception => rejectBody(500, "Internal Server Error")
            }
    }

/// Strips ASCII control bytes (0x00..0x1F, 0x7F) from a log field while
/// preserving valid UTF-8 bytes.
def sanitizeLogField(s: String): String =
    let kept = List.filter(b -> not ((b >= 0i8 and b < 32i8) or b == 127i8), Vector.toList(String.toBytes(s)));
    String.fromBytes(List.toVector(kept))

/// Formats a one-line access log entry such as "POST /users -> 201".
def formatLog(methodName: String, path: String, resStatus: Int32): String =
    "${sanitizeLogField(methodName)} ${sanitizeLogField(path)} -> ${resStatus}"

def exchangeHandlerWithLimit(limit: Int32, parse: QueryParser, h: Handler): HttpHandler \ IO = new HttpHandler {
    def handle(_this: HttpHandler, exchange: HttpExchange): Unit \ IO =
        let methodName = exchange.getRequestMethod();
        let logPath = rawRequestPath(exchange);
        let rawRes = match fromString(methodName) {
            case Some(m) => dispatch(exchange, m, limit, parse, h)
            case None => rejectBody(501, "Not Implemented")
        };
        let res = sanitizeResponse(rawRes);
        respond(exchange, res);
        println(formatLog(methodName, logPath, status(res)))
}

/// Reads every regular file under the directory `rootName` into an
/// in-memory static file table. Keys are relative paths with "/"
/// separators, e.g. "index.html" or "img/logo.png". Symbolic links are
/// skipped before inspecting file status, so the table never follows or
/// points outside the directory. A missing, invalid, or unreadable
/// directory gives an empty table, so every request 404s.
pub def loadStaticDir(rootName: String): StaticFiles \ IO =
    try {
        let root = Paths.get(rootName);
        if (not Files.isDirectory(root))
            Map.empty()
        else {
            let stream: Stream[Path] = Files.walk(root);
            let files = try {
                collectStaticFiles(root, stream.iterator(), Map.empty())
            } catch {
                case _: IOException => Map.empty()
                case _: UncheckedIOException => Map.empty()
            };
            try {
                stream.close()
            } catch {
                case _: IOException => ()
            };
            files
        }
    } catch {
        case _: IOException => Map.empty()
        case _: UncheckedIOException => Map.empty()
        case _: InvalidPathException => Map.empty()
    }

def collectStaticFiles(root: Path, it: Iterator[Path], acc: StaticFiles): StaticFiles \ IO =
    if (it.hasNext()) {
        let p = it.next();
        if (not Files.isSymbolicLink(p) and Files.isRegularFile(p)) {
            let rel = relativeKey(root.relativize(p));
            let bytes = Vector.toList(Array.toVector(Files.readAllBytes(p)));
            collectStaticFiles(root, it, Map.insert(rel, file(staticContentType(rel), bytes), acc))
        } else
            collectStaticFiles(root, it, acc)
    } else
        acc

/// Renders a relative Java Path as a "/"-separated key, independent of
/// the platform path separator (so keys are stable on Windows too).
def relativeKey(p: Path): String \ IO =
    List.join("/", pathNames(p, 0, p.getNameCount(), Nil))

def pathNames(p: Path, i: Int32, n: Int32, acc: List[String]): List[String] \ IO =
    if (i >= n)
        List.reverse(acc)
    else
        pathNames(p, i + 1, n, p.getName(i).toString() :: acc)

/// Handle to a running JDK HttpServer instance returned by `start*`.
pub enum Server({
    raw = HttpServer,
    executor = ExecutorService
})

/// Returns the local port the running `server` is bound to.
pub def serverPort(server: Server): Int32 \ IO =
    match server {
        case Server.Server(x) => x#raw.getAddress().getPort()
    }

/// Stops the running `server`, waiting up to `delaySeconds` for active
/// exchanges to finish, and initiates shutdown of its executor.
/// Calling `stopServer` with a negative delay throws IllegalArgumentException.
pub def stopServer(server: Server, delaySeconds: Int32): Unit \ IO =
    if (delaySeconds < 0)
        throw new IllegalArgumentException("delaySeconds must be non-negative")
    else
        match server {
            case Server.Server(x) =>
                x#raw.stop(delaySeconds);
                x#executor.shutdown()
        }

/// Starts the JDK HttpServer on `port` with the default body limit (1 MiB)
/// and returns a handle without blocking.
pub def start(port: Int32, routes: List[Route]): Server \ IO =
    startWithLimit(port, defaultMaxBodyBytes(), routes)

/// Like `start`, but binds to the given host (e.g. "127.0.0.1").
pub def startOn(host: String, port: Int32, routes: List[Route]): Server \ IO =
    startOnWithLimit(host, port, defaultMaxBodyBytes(), routes)

/// Like `start`, with an explicit maximum request body size in bytes.
/// Validates `maxBodyBytes` before binding the server.
pub def startWithLimit(port: Int32, maxBodyBytes: Int32, routes: List[Route]): Server \ IO =
    validateBodyLimit(maxBodyBytes);
    startHandlerAt(new InetSocketAddress(port), maxBodyBytes, defaultQueryParser, req -> router(routes, req))

/// Like `startOn`, with an explicit maximum request body size in bytes.
/// Validates `maxBodyBytes` before binding the server.
pub def startOnWithLimit(host: String, port: Int32, maxBodyBytes: Int32, routes: List[Route]): Server \ IO =
    startHandlerOnWithLimit(host, port, maxBodyBytes, req -> router(routes, req))

/// Starts a non-blocking JDK HttpServer backed by a single pure `Handler`
/// (for example a globally wrapped router), with an explicit body limit.
pub def startHandlerOnWithLimit(host: String, port: Int32, maxBodyBytes: Int32, h: Handler): Server \ IO =
    startHandlerOnWithQueryParser(host, port, maxBodyBytes, defaultQueryParser, h)

/// Starts a non-blocking server with a custom raw query parser. An Err
/// response skips the handler and passes through normal response validation.
pub def startHandlerOnWithQueryParser(
    host: String, port: Int32, maxBodyBytes: Int32, parse: QueryParser, h: Handler
): Server \ IO =
    validateBodyLimit(maxBodyBytes);
    startHandlerAt(new InetSocketAddress(host, port), maxBodyBytes, parse, h)

/// Starts the JDK HttpServer on `port` with the given routes and the
/// default request body limit (1 MiB), blocking indefinitely.
pub def serve(port: Int32, routes: List[Route]): Unit \ IO =
    serveWithLimit(port, defaultMaxBodyBytes(), routes)

/// Like serve, but binds to the given host (e.g. 127.0.0.1).
pub def serveOn(host: String, port: Int32, routes: List[Route]): Unit \ IO =
    serveOnWithLimit(host, port, defaultMaxBodyBytes(), routes)

/// Like serve, with an explicit maximum request body size in bytes.
/// Zero accepts only empty bodies. An out-of-range limit throws
/// IllegalArgumentException before binding the server.
pub def serveWithLimit(port: Int32, maxBodyBytes: Int32, routes: List[Route]): Unit \ IO =
    validateBodyLimit(maxBodyBytes);
    serveHandlerAt(new InetSocketAddress(port), maxBodyBytes, defaultQueryParser, req -> router(routes, req))

/// Like serveOn, with an explicit maximum request body size in bytes.
pub def serveOnWithLimit(host: String, port: Int32, maxBodyBytes: Int32, routes: List[Route]): Unit \ IO =
    serveHandlerOnWithLimit(host, port, maxBodyBytes, req -> router(routes, req))

/// Starts a blocking JDK HttpServer backed by a single pure `Handler`
/// (for example a globally wrapped router), with an explicit body limit.
pub def serveHandlerOnWithLimit(host: String, port: Int32, maxBodyBytes: Int32, h: Handler): Unit \ IO =
    serveHandlerOnWithQueryParser(host, port, maxBodyBytes, defaultQueryParser, h)

/// Starts a blocking server with a custom raw query parser. An Err
/// response skips the handler and passes through normal response validation.
pub def serveHandlerOnWithQueryParser(
    host: String, port: Int32, maxBodyBytes: Int32, parse: QueryParser, h: Handler
): Unit \ IO =
    validateBodyLimit(maxBodyBytes);
    serveHandlerAt(new InetSocketAddress(host, port), maxBodyBytes, parse, h)

/// Reserve one byte to detect an oversized body without integer overflow.
def validateBodyLimit(maxBodyBytes: Int32): Unit \ IO =
    if (maxBodyBytes < 0 or maxBodyBytes == 2147483647)
        throw new IllegalArgumentException("maxBodyBytes must be between 0 and 2147483646")
    else
        ()

def startHandlerAt(address: InetSocketAddress, limit: Int32, parse: QueryParser, h: Handler): Server \ IO =
    let server = HttpServer.create(address, 0);
    server.createContext("/", exchangeHandlerWithLimit(limit, parse, h));
    let executor = Executors.newVirtualThreadPerTaskExecutor();
    server.setExecutor(executor);
    server.start();
    Server.Server({ raw = server, executor = executor })

def serveHandlerAt(address: InetSocketAddress, limit: Int32, parse: QueryParser, h: Handler): Unit \ IO =
    let server = startHandlerAt(address, limit, parse, h);
    println("Listening on port ${serverPort(server)} (Ctrl-C to stop)");
    // Virtual threads are daemon threads, so the JVM would exit as soon
    // as main returns. Block main forever; Ctrl-C terminates the process.
    let latch = new CountDownLatch(1);
    latch.await()

/// Standalone demonstration entry point.
pub def main(): Unit \ IO =
    serve(8080, appWith(loadStaticDir("static")))
