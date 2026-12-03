import com.sun.net.httpserver.Headers
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpHandler
import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.io.PrintStream
import java.net.InetSocketAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors

use core::Web.App.app
use core::Web.Method.{Method, fromString}
use core::Web.Request.{Request, mk, parseQuery}
use core::Web.Response.{Response, status, contentType, body}
use core::Web.Route.{Route, router}

/// Adapter boundary: converts a Java HttpExchange into a Flix
/// Request (from the core package), runs the pure router, and
/// writes the Response back. All Java interop (and therefore
/// the IO effect) lives here. The routing decision itself is
/// pure and lives in the core package (flix-web-core).
def respond(exchange: HttpExchange, res: Response): Unit \ IO =
    try {
        let headers: Headers = exchange.getResponseHeaders();
        headers.set("Content-Type", contentType(res));
        // Content-Length must be the UTF-8 byte length, not the
        // character count: String.length("あ") is 1 but its UTF-8
        // form is 3 bytes. String.toBytes returns the UTF-8 bytes.
        let byteLength = Int32.toInt64(Vector.length(String.toBytes(body(res))));
        exchange.sendResponseHeaders(status(res), byteLength);
        let out = new PrintStream(exchange.getResponseBody(), true, "UTF-8");
        out.print(body(res));
        out.close()
    } catch {
        case _: IOException => println("Failed to write response")
    }

/// Builds a Flix Request from a Java exchange.
/// Limits, by design: headers are not copied yet, and the
/// request body is not read yet (both are Step 3).
/// The query string is taken from the raw URI text so that a
/// missing query never has to go through a Java null.
def toRequest(exchange: HttpExchange, method: Method): Request \ IO =
    let uri = exchange.getRequestURI();
    let path = uri.getPath();
    let raw = uri.toString();
    let qs = match String.splitOn(substr = "?", raw) {
        case _ :: q :: _ => parseQuery(q)
        case _ => Map.empty()
    };
    mk(method, path, qs, "")

def appHandler(routes: List[Route]): HttpHandler \ IO = new HttpHandler {
    def handle(_this: HttpHandler, exchange: HttpExchange): Unit \ IO =
        let methodName = exchange.getRequestMethod();
        match fromString(methodName) {
            case Some(m) => respond(exchange, router(routes, toRequest(exchange, m)))
            case None => respond(exchange, Response.methodNotAllowed())
        }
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
