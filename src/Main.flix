import com.sun.net.httpserver.Headers
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpHandler
import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.io.InputStream
import java.io.PrintStream
import java.net.InetSocketAddress
import java.util.Iterator
import java.util.Objects
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors

use core::Web.App.app
use core::Web.Method.{Method, fromString}
use core::Web.Request.{Request, mk, parseQuery, withHeaders}
use core::Web.Response.{Response, status, contentType, body}
use core::Web.Response.{headers => responseHeaders}
use core::Web.Route.{Route, router}

/// Adapter boundary: converts a Java HttpExchange into a Flix
/// Request (from the core package), runs the pure router, and
/// writes the Response back. All Java interop (and therefore
/// the IO effect) lives here. The routing decision itself is
/// pure and lives in the core package (flix-web-core).
def respond(exchange: HttpExchange, res: Response): Unit \ IO =
    try {
        let out: Headers = exchange.getResponseHeaders();
        // Extra headers from the Response (Allow, Location, ...). Content-Type
        // is set from `contentType` below.
        List.forEach(match (name, values) -> List.forEach(v -> out.add(name, v), values), Map.toList(responseHeaders(res)));
        if (hasNoBody(status(res))) {
            // 1xx / 204 / 304 must not carry a body or a Content-Type;
            // length -1 tells the JDK server to send no body at all.
            exchange.sendResponseHeaders(status(res), -1i64);
            exchange.close()
        } else {
            out.set("Content-Type", contentType(res));
            // Content-Length must be the UTF-8 byte length, not the
            // character count: String.length("あ") is 1 but its UTF-8
            // form is 3 bytes. String.toBytes returns the UTF-8 bytes.
            let byteLength = Int32.toInt64(Vector.length(String.toBytes(body(res))));
            exchange.sendResponseHeaders(status(res), byteLength);
            let stream = new PrintStream(exchange.getResponseBody(), true, "UTF-8");
            stream.print(body(res));
            stream.close()
        }
    } catch {
        case _: IOException => println("Failed to write response")
    }

/// True for statuses that must not have a response body.
def hasNoBody(code: Int32): Bool =
    code < 200 or code == 204 or code == 304

/// Default request body limit: 1 MiB.
def defaultMaxBodyBytes(): Int32 = 1048576

/// 413 Payload Too Large, as {"error": "..."}.
def payloadTooLarge(): Response =
    Response.mk(413, "application/json; charset=utf-8", "{\"error\":\"payload too large\"}")

/// Reads the request body as a UTF-8 string, reading at most `limit + 1`
/// bytes. Returns None if the body is larger than `limit` bytes, and
/// Some("") on I/O failure.
def readBody(exchange: HttpExchange, limit: Int32): Option[String] \ IO =
    try {
        let stream: InputStream = exchange.getRequestBody();
        let bytes = stream.readNBytes(limit + 1);
        stream.close();
        if (Array.length(bytes) > limit)
            None
        else
            Some(String.fromBytes(Array.toVector(bytes)))
    } catch {
        case _: IOException => Some("")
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

/// Builds a Flix Request from a Java exchange, or None if the body
/// exceeds `limit` bytes.
/// The query string is taken from the raw URI text so that a
/// missing query never has to go through a Java null.
def toRequest(exchange: HttpExchange, method: Method, limit: Int32): Option[Request] \ IO =
    let uri = exchange.getRequestURI();
    let path = uri.getPath();
    let raw = uri.toString();
    let qs = match String.splitOn(substr = "?", raw) {
        case _ :: q :: _ => parseQuery(q)
        case _ => Map.empty()
    };
    match readBody(exchange, limit) {
        case None => None
        case Some(reqBody) =>
            let reqHeaders = readHeaders(exchange);
            Some(withHeaders(reqHeaders, mk(method, path, qs, reqBody)))
    }

/// Formats a one-line access log entry such as "POST /users -> 201".
def formatLog(methodName: String, path: String, resStatus: Int32): String =
    "${methodName} ${path} -> ${resStatus}"

def appHandler(routes: List[Route]): HttpHandler \ IO =
    appHandlerWithLimit(defaultMaxBodyBytes(), routes)

def appHandlerWithLimit(limit: Int32, routes: List[Route]): HttpHandler \ IO = new HttpHandler {
    def handle(_this: HttpHandler, exchange: HttpExchange): Unit \ IO =
        let methodName = exchange.getRequestMethod();
        let path = exchange.getRequestURI().getPath();
        let res = match fromString(methodName) {
            case Some(m) => match toRequest(exchange, m, limit) {
                case Some(req) => router(routes, req)
                case None => payloadTooLarge()
            }
            case None => Response.methodNotAllowed()
        };
        respond(exchange, res);
        println(formatLog(methodName, path, status(res)))
}

/// Starts the JDK HttpServer on `port` with the given routes
/// and blocks forever. This is the Ktor `embeddedServer` slot:
/// swapping the engine means replacing this function only.
def serve(port: Int32, routes: List[Route]): Unit \ IO =
    let server = HttpServer.create(new InetSocketAddress(port), 0);
    server.createContext("/", appHandler(routes));
    server.setExecutor(Executors.newVirtualThreadPerTaskExecutor());
    server.start();
    println("Listening on http://localhost:${port}/ (Ctrl-C to stop)");
    // Virtual threads are daemon threads, so the JVM would exit as soon
    // as main returns. Block main forever; Ctrl-C terminates the process.
    let latch = new CountDownLatch(1);
    latch.await()

def main(): Unit \ IO =
    serve(8080, app())
