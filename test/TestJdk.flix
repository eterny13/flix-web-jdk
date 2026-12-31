import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.io.InputStream
import java.io.PrintStream
import java.lang.IllegalArgumentException
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.nio.file.Files
import java.nio.file.Paths

use Assert.{assertEq, assertTrue}
use core::Web.App.{app, appWith, handle}
use core::Web.Method.{Method, Get, Post}
use core::Web.Request.{Request, header, mk, parseQuery, withHeaders, queryParam}
use core::Web.Request.{body => requestBody}
use core::Web.Response.{Response, body, ok, status, withHeader, addHeader, binary, mk => mkResponse}
use core::Web.Route.{Route, get, post, head => headRoute, router}
use core::Web.Cors.{apply => corsApply, defaultConfig => corsDefaultConfig, withAllowOrigins => corsWithAllowOrigins}

def jdkReq(method: Method, path: String): Request =
    mk(method, path, Map.empty(), "")

def readStreamUtf8(stream: InputStream): String \ IO =
    let bytes = stream.readAllBytes();
    stream.close();
    String.fromBytes(Array.toVector(bytes))

def withTestServer(routes: List[Route], f: Int32 -> a \ IO): a \ IO =
    withTestServerLimit(1048576, routes, f)

def withTestServerLimit(limit: Int32, routes: List[Route], f: Int32 -> a \ IO): a \ IO =
    let server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    server.createContext("/", exchangeHandlerWithLimit(limit, defaultQueryParser, req -> router(routes, req)));
    server.start();
    let port = server.getAddress().getPort();
    let result = f(port);
    server.stop(0);
    result

def parseRawResponse(raw: String): (Int32, Map[String, List[String]], String) =
    match String.splitOn(substr = "\r\n\r\n", raw) {
        case head :: bodyParts =>
            let respBody = List.join("\r\n\r\n", bodyParts);
            match String.splitOn(substr = "\r\n", head) {
                case statusLine :: headerLines =>
                    let code = match String.splitOn(substr = " ", statusLine) {
                        case _ :: c :: _ => Option.getWithDefault(-1, Int32.fromString(c))
                        case _ => -1
                    };
                    let hs = List.foldLeft((acc, line) ->
                        match String.indexOf(substr = ":", line) {
                            case Some(i) =>
                                let name = String.toLowerCase(String.trim(String.take(i, line)));
                                let value = String.trim(String.drop(i + 1, line));
                                let prev = match Map.get(name, acc) {
                                    case Some(vs) => vs
                                    case None => Nil
                                };
                                Map.insert(name, List.append(prev, value :: Nil), acc)
                            case None => acc
                        }, Map.empty(), headerLines);
                    (code, hs, respBody)
                case Nil => (-1, Map.empty(), "")
            }
        case _ => (-1, Map.empty(), "")
    }

def rawHeader(name: String, hs: Map[String, List[String]]): String =
    match Map.get(String.toLowerCase(name), hs) {
        case Some(v :: _) => v
        case _ => "none"
    }

def rawRequest(
    port: Int32,
    method: String,
    pathAndQuery: String,
    reqHeaders: List[(String, String)],
    reqBody: Option[String]
): (Int32, Map[String, List[String]], String) \ IO =
    try {
        let bodyStr = match reqBody {
            case Some(b) => b
            case None => ""
        };
        let bodyHeaders = match reqBody {
            case Some(b) => ("Content-Length", "${Vector.length(String.toBytes(b))}") :: Nil
            case None => Nil
        };
        let allHeaders = ("Host", "127.0.0.1:${port}") :: ("Connection", "close") :: List.append(reqHeaders, bodyHeaders);
        let lines = List.map(match (k, v) -> "${k}: ${v}\r\n", allHeaders);
        let reqText = "${method} ${pathAndQuery} HTTP/1.1\r\n" + List.join("", lines) + "\r\n" + bodyStr;
        match rawWire(port, reqText) {
            case Some(raw) => parseRawResponse(raw)
            case None => (-1, Map.empty(), "IOException")
        }
    } catch {
        case _: IOException => (-1, Map.empty(), "IOException")
    }

/// Read the complete response(s) for a request sequence ending with
/// Connection: close, preserving exact wire framing. A timeout or any
/// socket I/O failure returns None so withTestServer can stop its server
/// before the caller asserts. Close the socket on failure as well.
def rawWire(port: Int32, reqText: String): Option[String] \ IO =
    rawWireWithShutdown(port, reqText, false)

/// Half-close the output when simulating a truncated body with the client
/// still able to receive the server's rejection response.
def rawWireWithShutdown(port: Int32, reqText: String, shutdownOutput: Bool): Option[String] \ IO =
    try {
        let socket = new Socket("127.0.0.1", port);
        let result = try {
            socket.setSoTimeout(5000);
            let out = socket.getOutputStream();
            region rc {
                let arr = Vector.toArray(rc, String.toBytes(reqText));
                out.write(arr)
            };
            out.flush();
            if (shutdownOutput) socket.shutdownOutput() else ();
            let input = socket.getInputStream();
            let rawBytes = input.readAllBytes();
            Some(String.fromBytes(Array.toVector(rawBytes)))
        } catch {
            case _: IOException => None
        };
        socket.close();
        result
    } catch {
        case _: IOException => None
    }

def sendRequest(
    port: Int32,
    method: String,
    pathAndQuery: String,
    contentType: Option[String],
    reqBody: Option[String]
): (Int32, String) \ IO =
    let hs = match contentType {
        case Some(ct) => ("Content-Type", ct) :: Nil
        case None => Nil
    };
    sendRequestH(port, method, pathAndQuery, hs, reqBody)

def sendRequestH(
    port: Int32,
    method: String,
    pathAndQuery: String,
    reqHeaders: List[(String, String)],
    reqBody: Option[String]
): (Int32, String) \ IO =
    try {
        let url = URI.create("http://127.0.0.1:${port}${pathAndQuery}").toURL();
        let conn = unchecked_cast(url.openConnection() as HttpURLConnection);
        conn.setRequestMethod(method);
        conn.setInstanceFollowRedirects(false);
        List.forEach(match (k, v) -> conn.setRequestProperty(k, v), reqHeaders);
        match reqBody {
            case Some(b) =>
                conn.setDoOutput(true);
                let out = new PrintStream(conn.getOutputStream(), true, "UTF-8");
                out.print(b);
                out.close()
            case None => ()
        };
        let code = conn.getResponseCode();
        let respBody =
            if (code >= 400)
                match Object.toOption(conn.getErrorStream()) {
                    case Some(err) => readStreamUtf8(err)
                    case None => ""
                }
            else
                readStreamUtf8(conn.getInputStream());
        conn.disconnect();
        (code, respBody)
    } catch {
        case _: IOException => (-1, "IOException")
    }

def echoContentType(req: Request): Response =
    match header("Content-Type", req) {
        case Some(ct) => ok(ct)
        case None => ok("none")
    }

@Test
def testJdkRoot(): Unit \ Assert =
    let res = handle(jdkReq(Get, "/"));
    assertEq(expected = 200, status(res))

@Test
def testJdkUserParam(): Unit \ Assert =
    let res = handle(jdkReq(Get, "/users/42"));
    assertEq(expected = "User 42", body(res))

@Test
def testJdkSearchQuery(): Unit \ Assert =
    let r = mk(Get, "/search", parseQuery("q=flix"), "");
    let res = handle(r);
    assertEq(expected = "Search: flix", body(res))

@Test
def testJdkPostUsers(): Unit \ Assert =
    let r = mk(Post, "/users", Map.empty(), "alice");
    let res = handle(r);
    assertEq(expected = 201, status(res))

@Test
def testJdkFormatLog(): Unit \ Assert =
    assertEq(expected = "POST /users -> 201", formatLog("POST", "/users", 201));
    assertEq(expected = "GET / -> 200", formatLog("GET", "/", 200))

@Test
def testJdkPercentDecodeQuery(): Unit \ Assert =
    let r = mk(Get, "/search", parseQuery("q=%E6%97%A5%E6%9C%AC%E8%AA%9E"), "");
    let res = handle(r);
    assertEq(expected = "Search: 日本語", body(res))

@Test
def testJdkWithHeaders(): Unit \ Assert =
    let r0 = jdkReq(Get, "/");
    let r1 = withHeaders(Map.singleton("Content-Type", "application/json" :: Nil), r0);
    assertEq(expected = Some("application/json"), header("content-type", r1))

@Test
def testJdkHttpPostUsersBody(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(app(), port ->
        sendRequest(port, "POST", "/users", None, Some("alice"))
    );
    assertEq(expected = (201, "Created: alice"), (code, respBody))

@Test
def testJdkHttpPostUsersBodyUtf8(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(app(), port ->
        sendRequest(port, "POST", "/users", None, Some("アリス"))
    );
    assertEq(expected = (201, "Created: アリス"), (code, respBody))

@Test
def testJdkHttpContentTypePassed(): Unit \ { Assert, IO } =
    let routes = post("/echo-ct", echoContentType) :: Nil;
    let (code, respBody) = withTestServer(routes, port ->
        sendRequest(port, "POST", "/echo-ct", Some("application/json"), Some("{}"))
    );
    assertEq(expected = (200, "application/json"), (code, respBody))

@Test
def testJdkHttpContentTypeAbsent(): Unit \ { Assert, IO } =
    let routes = get("/echo-ct", echoContentType) :: Nil;
    let (code, respBody) = withTestServer(routes, port ->
        sendRequest(port, "GET", "/echo-ct", None, None)
    );
    assertEq(expected = (200, "none"), (code, respBody))

@Test
def testJdkHttpPercentDecodeQuery(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(app(), port ->
        sendRequest(port, "GET", "/search?q=%E6%97%A5%E6%9C%AC%E8%AA%9E", None, None)
    );
    assertEq(expected = (200, "Search: 日本語"), (code, respBody))

def echoHeader(name: String): Request -> Response =
    req -> match header(name, req) {
        case Some(v) => ok(v)
        case None => ok("none")
    }

def echoBodyLength(req: Request): Response =
    ok("${String.length(requestBody(req))}")

@Test
def testJdkHttpAllHeadersPassed(): Unit \ { Assert, IO } =
    let routes = get("/h", echoHeader("Authorization")) :: Nil;
    let (code, respBody) = withTestServer(routes, port ->
        sendRequestH(port, "GET", "/h", ("Authorization", "Bearer abc") :: Nil, None)
    );
    assertEq(expected = (200, "Bearer abc"), (code, respBody))

@Test
def testJdkHttpHeaderLookupCaseInsensitive(): Unit \ { Assert, IO } =
    let routes = get("/h", echoHeader("x-request-id")) :: Nil;
    let (code, respBody) = withTestServer(routes, port ->
        sendRequestH(port, "GET", "/h", ("X-Request-Id", "r-1") :: Nil, None)
    );
    assertEq(expected = (200, "r-1"), (code, respBody))

@Test
def testJdkHttpBodyWithinLimit(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let (code, respBody) = withTestServerLimit(16, routes, port ->
        sendRequestH(port, "POST", "/len", Nil, Some("0123456789abcdef"))
    );
    assertEq(expected = (200, "16"), (code, respBody))

@Test
def testJdkHttpBodyTooLarge(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let (code, respBody) = withTestServerLimit(16, routes, port ->
        sendRequestH(port, "POST", "/len", Nil, Some("0123456789abcdefX"))
    );
    assertEq(expected = (413, "{\"error\":\"payload too large\"}"), (code, respBody))

/// A short fixed-length body and malformed chunk framing must not be
/// presented to a handler as a successful empty body.
def rawPostBody(port: Int32, headers: String, rawBody: String, halfClose: Bool): (Int32, Map[String, List[String]], String) \ IO =
    let wire = "POST /len HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\n" + headers + "\r\n" + rawBody;
    match rawWireWithShutdown(port, wire, halfClose) {
        case Some(raw) => parseRawResponse(raw)
        case None => (-1, Map.empty(), "IOException")
    }

@Test
def testJdkHttpTruncatedBodyRejected(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let ((code, hs, respBody), followup) = withTestServerLimit(16, routes, port -> (
        rawPostBody(port, "Content-Length: 6\r\n", "abc", true),
        sendRequest(port, "POST", "/len", None, Some(""))
    ));
    assertEq(expected = (400, "{\"error\":\"invalid request body\"}"), (code, respBody));
    assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", hs)));
    assertEq(expected = (200, "0"), followup)

@Test
def testJdkHttpMalformedChunkRejected(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let (code, hs, respBody) = withTestServerLimit(16, routes, port ->
        rawPostBody(port, "Transfer-Encoding: chunked\r\n", "Z\r\n", true)
    );
    assertEq(expected = (400, "{\"error\":\"invalid request body\"}"), (code, respBody));
    assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", hs)))

@Test
def testJdkHttpChunkedAndEmptyBody(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let ((validCode, _, validBody), (emptyCode, _, emptyBody), (noBodyCode, _, noBody), (largeCode, _, largeBody)) = withTestServerLimit(4, routes, port -> (
        rawPostBody(port, "Transfer-Encoding: chunked\r\nConnection: close\r\n", "2\r\nab\r\n2\r\ncd\r\n0\r\n\r\n", false),
        rawPostBody(port, "Transfer-Encoding: chunked\r\nConnection: close\r\n", "0\r\n\r\n", false),
        rawPostBody(port, "Connection: close\r\n", "", false),
        rawPostBody(port, "Transfer-Encoding: chunked\r\nConnection: close\r\n", "2\r\nab\r\n3\r\ncde\r\n0\r\n\r\n", false)
    ));
    assertEq(expected = (200, "4"), (validCode, validBody));
    assertEq(expected = (200, "0"), (emptyCode, emptyBody));
    assertEq(expected = (200, "0"), (noBodyCode, noBody));
    assertEq(expected = (413, "{\"error\":\"payload too large\"}"), (largeCode, largeBody))

/// Read only one response's header and known-size body; don't wait for EOF
/// while HttpServer may be draining unread input after the response.
def readRawHeaderPrefix(input: InputStream, acc: List[Int8], remaining: Int32): Option[String] \ IO =
    match acc {
        case 10i8 :: 13i8 :: 10i8 :: 13i8 :: _ => Some(String.fromBytes(List.toVector(List.reverse(acc))))
        case _ =>
            if (remaining == 0)
                None
            else
                let b = input.read();
                if (b < 0) None
                else readRawHeaderPrefix(input, Int32.truncateToInt8(b) :: acc, remaining - 1)
    }

@Test
def testJdkHttpOversizedPrefixRejectedBeforeDrain(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let expected = "{\"error\":\"payload too large\"}";
    let response = withTestServerLimit(4, routes, port -> try {
        let socket = new Socket("127.0.0.1", port);
        let result = try {
            socket.setSoTimeout(5000);
            let out = socket.getOutputStream();
            // Declared length remains incomplete after this over-limit
            // prefix. An implementation draining before responding stalls.
            let req = "POST /len HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nContent-Length: 100\r\n\r\n12345";
            region rc {
                out.write(Vector.toArray(rc, String.toBytes(req)))
            };
            out.flush();
            let input = socket.getInputStream();
            let prefix = match readRawHeaderPrefix(input, Nil, 8192) {
                case None => None
                case Some(h) =>
                    let bytes = input.readNBytes(Vector.length(String.toBytes(expected)));
                    Some(parseRawResponse(h + String.fromBytes(Array.toVector(bytes))))
            };
            // Only now let the server's possible drain complete.
            socket.shutdownOutput();
            prefix
        } catch {
            case _: IOException => None
        };
        socket.close();
        result
    } catch {
        case _: IOException => None
    });
    match response {
        case None => assertTrue(false)
        case Some((code, hs, respBody)) =>
            assertEq(expected = (413, expected), (code, respBody));
            assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", hs)))
    }

@Test
def testJdkHttpZeroLimit(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let (empty, (largeCode, hs, largeBody)) = withTestServerLimit(0, routes, port -> (
        sendRequest(port, "POST", "/len", None, Some("")),
        rawPostBody(port, "Content-Length: 1\r\n", "x", false)
    ));
    assertEq(expected = (200, "0"), empty);
    assertEq(expected = (413, "{\"error\":\"payload too large\"}"), (largeCode, largeBody));
    assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", hs)))

@Test
def testJdkHttpLimitCountsUtf8Bytes(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let (exact, above) = withTestServerLimit(3, routes, port -> (
        sendRequest(port, "POST", "/len", None, Some("あ")),
        sendRequest(port, "POST", "/len", None, Some("あa"))
    ));
    assertEq(expected = (200, "1"), exact);
    assertEq(expected = (413, "{\"error\":\"payload too large\"}"), above)

@Test
def testJdkHttpValidBodyKeepsConnection(): Unit \ { Assert, IO } =
    let routes = post("/len", echoBodyLength) :: Nil;
    let response = withTestServerLimit(4, routes, port -> {
        let host = "Host: 127.0.0.1:${port}\r\n";
        let first = "POST /len HTTP/1.1\r\n" + host + "Content-Length: 4\r\n\r\nabcd";
        let second = "POST /len HTTP/1.1\r\n" + host + "Content-Length: 0\r\nConnection: close\r\n\r\n";
        rawWire(port, first + second)
    });
    match response {
        case None => assertTrue(false)
        case Some(raw) => match String.splitOn(substr = "\r\n\r\n", raw) {
            case firstHeaders :: secondHeadAndBody :: finalBody :: Nil =>
                let (firstCode, _, firstBody) = parseRawResponse(firstHeaders + "\r\n\r\n" + String.take(1, secondHeadAndBody));
                let (secondCode, _, secondBody) = parseRawResponse(String.drop(1, secondHeadAndBody) + "\r\n\r\n" + finalBody);
                assertEq(expected = (200, "4"), (firstCode, firstBody));
                assertEq(expected = (200, "0"), (secondCode, secondBody))
            case _ => assertTrue(false)
        }
    }

@Test
def testJdkHttpLimitValidationPrecedesBinding(): Unit \ { Assert, IO } =
    // Invalid port would itself fail if validation happened after address
    // construction. Assert our specific error rather than any exception.
    let negative = try {
        serveWithLimit(-1, -1, Nil);
        "unexpected success"
    } catch {
        case ex: IllegalArgumentException => ex.getMessage()
    };
    let overflow = try {
        serveOnWithLimit("127.0.0.1", -1, 2147483647, Nil);
        "unexpected success"
    } catch {
        case ex: IllegalArgumentException => ex.getMessage()
    };
    validateBodyLimit(0);
    validateBodyLimit(2147483646);
    assertEq(expected = "maxBodyBytes must be between 0 and 2147483646", negative);
    assertEq(expected = "maxBodyBytes must be between 0 and 2147483646", overflow)

@Test
def testJdkHttpUsersJsonUnsupportedMediaType(): Unit \ { Assert, IO } =
    let (code, _) = withTestServer(app(), port ->
        sendRequestH(port, "POST", "/users-json", ("Content-Type", "text/plain") :: Nil, Some("{}"))
    );
    assertEq(expected = 415, code)

def sendForHeader(port: Int32, method: String, path: String, name: String): (Int32, String) \ IO =
    try {
        let url = URI.create("http://127.0.0.1:${port}${path}").toURL();
        let conn = unchecked_cast(url.openConnection() as HttpURLConnection);
        conn.setRequestMethod(method);
        conn.setInstanceFollowRedirects(false);
        let code = conn.getResponseCode();
        let value = match Object.toOption(conn.getHeaderField(name)) {
            case Some(v) => v
            case None => "none"
        };
        conn.disconnect();
        (code, value)
    } catch {
        case _: IOException => (-1, "IOException")
    }

def sendForHeaderH(
    port: Int32,
    method: String,
    path: String,
    reqHeaders: List[(String, String)],
    name: String
): (Int32, String) \ IO =
    try {
        let url = URI.create("http://127.0.0.1:${port}${path}").toURL();
        let conn = unchecked_cast(url.openConnection() as HttpURLConnection);
        conn.setRequestMethod(method);
        conn.setInstanceFollowRedirects(false);
        List.forEach(match (k, v) -> conn.setRequestProperty(k, v), reqHeaders);
        let code = conn.getResponseCode();
        let value = match Object.toOption(conn.getHeaderField(name)) {
            case Some(v) => v
            case None => "none"
        };
        conn.disconnect();
        (code, value)
    } catch {
        case _: IOException => (-1, "IOException")
    }

@Test
def testJdkHttpDeleteIs204WithoutBody(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(app(), port ->
        sendRequestH(port, "DELETE", "/users/7", Nil, None)
    );
    assertEq(expected = (204, ""), (code, respBody))

@Test
def testJdkHttpNoContentTypeOn204(): Unit \ { Assert, IO } =
    let (code, ct) = withTestServer(app(), port ->
        sendForHeader(port, "DELETE", "/users/7", "Content-Type")
    );
    assertEq(expected = (204, "none"), (code, ct))

@Test
def testJdkHttpAllowHeaderOn405(): Unit \ { Assert, IO } =
    let (code, allow) = withTestServer(app(), port ->
        sendForHeader(port, "POST", "/users/42", "Allow")
    );
    assertEq(expected = (405, "GET, HEAD, PUT, DELETE"), (code, allow))

@Test
def testJdkHttpMiddlewareHeaderSent(): Unit \ { Assert, IO } =
    let (code, v) = withTestServer(app(), port ->
        sendForHeader(port, "GET", "/", "X-Content-Type-Options")
    );
    assertEq(expected = (200, "nosniff"), (code, v))

@Test
def testJdkHttpCustomResponseHeader(): Unit \ { Assert, IO } =
    let routes = get("/h", _ -> withHeader("X-Test", "v1", ok("x"))) :: Nil;
    let (code, v) = withTestServer(routes, port ->
        sendForHeader(port, "GET", "/h", "X-Test")
    );
    assertEq(expected = (200, "v1"), (code, v))

@Test
def testJdkHttpPutUserJson(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(app(), port ->
        sendRequestH(port, "PUT", "/users/7", ("Content-Type", "application/json") :: Nil, Some("{\"name\":\"alice\",\"age\":30}"))
    );
    assertEq(expected = (200, "{\"age\":30,\"id\":7,\"name\":\"alice\"}"), (code, respBody))

// ---- Static files: adapter-side directory loading and per-request serving

def readStreamBytes(stream: InputStream): List[Int8] \ IO =
    let bytes = stream.readAllBytes();
    stream.close();
    Vector.toList(Array.toVector(bytes))

/// GETs `pathAndQuery` and returns the status and the raw response bytes,
/// so binary files can be compared without a UTF-8 round trip.
def sendRequestBytes(port: Int32, pathAndQuery: String): (Int32, List[Int8]) \ IO =
    try {
        let url = URI.create("http://127.0.0.1:${port}${pathAndQuery}").toURL();
        let conn = unchecked_cast(url.openConnection() as HttpURLConnection);
        conn.setRequestMethod("GET");
        let code = conn.getResponseCode();
        let bytes =
            if (code >= 400)
                match Object.toOption(conn.getErrorStream()) {
                    case Some(err) => readStreamBytes(err)
                    case None => Nil
                }
            else
                readStreamBytes(conn.getInputStream());
        conn.disconnect();
        (code, bytes)
    } catch {
        case _: IOException => (-1, Nil)
    }

@Test
def testJdkLoadStaticDir(): Unit \ { Assert, IO } =
    let files = loadStaticDir("static");
    assertTrue(Map.memberOf("index.html", files));
    assertTrue(Map.memberOf("style.css", files));
    assertTrue(Map.memberOf("docs/notes.txt", files));
    assertTrue(Map.memberOf("img/pixel.png", files));
    assertEq(expected = 6, Map.size(files))

@Test
def testJdkLoadStaticDirMissingIsEmpty(): Unit \ { Assert, IO } =
    assertTrue(Map.isEmpty(loadStaticDir("no-such-static-dir")))

@Test
def testJdkHttpStaticHtml(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendRequest(port, "GET", "/static/index.html", None, None)
    );
    assertEq(expected = 200, code);
    assertTrue(String.contains(substr = "flix-web static demo", respBody))

@Test
def testJdkHttpStaticNestedFile(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendRequest(port, "GET", "/static/docs/notes.txt", None, None)
    );
    assertEq(expected = (200, "Nested static file under static/docs/notes.txt\n"), (code, respBody))

@Test
def testJdkHttpStaticMissingIs404(): Unit \ { Assert, IO } =
    let (code, respBody) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendRequest(port, "GET", "/static/missing.html", None, None)
    );
    assertEq(expected = (404, "{\"error\":\"Not Found\"}"), (code, respBody))

@Test
def testJdkHttpStaticContentType(): Unit \ { Assert, IO } =
    let (code, ct) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendForHeader(port, "GET", "/static/style.css", "Content-Type")
    );
    assertEq(expected = (200, "text/css; charset=utf-8"), (code, ct))

@Test
def testJdkHttpStaticPngIsByteExact(): Unit \ { Assert, IO } =
    let expected = Vector.toList(Array.toVector(Files.readAllBytes(Paths.get("static/img/pixel.png"))));
    let (code, bytes) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendRequestBytes(port, "/static/img/pixel.png")
    );
    assertEq(expected = (200, expected), (code, bytes))

@Test
def testJdkHttpStaticTraversalIs404(): Unit \ { Assert, IO } =
    let (code, _) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendRequest(port, "GET", "/static/../flix.toml", None, None)
    );
    assertEq(expected = 404, code);
    let (encodedCode, _) = withTestServer(appWith(loadStaticDir("static")), port ->
        sendRequest(port, "GET", "/static/%2e%2e/flix.toml", None, None)
    );
    assertEq(expected = 404, encodedCode)

@Test
def testJdkHttpStaticEmptyAppIs404(): Unit \ { Assert, IO } =
    // app() has no static files, so the /static/* route only 404s.
    let (code, _) = withTestServer(app(), port ->
        sendRequest(port, "GET", "/static/index.html", None, None)
    );
    assertEq(expected = 404, code)

// ---- Step 9: HEAD, cookies, forms, redirects, CORS, conditional/range static

@Test
def testJdkHttpHeadFallsBackToGet(): Unit \ { Assert, IO } =
    let ((code, respBody), (hcode, ct)) = withTestServer(app(), port -> (
        sendRequest(port, "HEAD", "/", None, None),
        sendForHeaderH(port, "HEAD", "/", Nil, "Content-Type")
    ));
    assertEq(expected = (200, ""), (code, respBody));
    assertEq(expected = (200, "text/plain; charset=utf-8"), (hcode, ct))

@Test
def testJdkHttpExplicitHeadRoute(): Unit \ { Assert, IO } =
    let routes =
        get("/h", _ -> withHeader("X-From", "get", ok("get-body"))) ::
        headRoute("/h", _ -> withHeader("X-From", "head", ok("head-body"))) ::
        Nil;
    let ((code, respBody), (hcode, xfrom)) = withTestServer(routes, port -> (
        sendRequest(port, "HEAD", "/h", None, None),
        sendForHeaderH(port, "HEAD", "/h", Nil, "X-From")
    ));
    assertEq(expected = (200, ""), (code, respBody));
    assertEq(expected = (200, "head"), (hcode, xfrom))

@Test
def testJdkHttpSetCookieAndCookieRequest(): Unit \ { Assert, IO } =
    let ((scCode, setCookie), (c2, b2), (c3, b3)) = withTestServer(app(), port -> (
        sendForHeaderH(port, "GET", "/set-cookie", Nil, "Set-Cookie"),
        sendRequestH(port, "GET", "/cookie", ("Cookie", "session=abc; theme=dark") :: Nil, None),
        sendRequest(port, "GET", "/cookie", None, None)
    ));
    assertEq(expected = (200, "session=demo; Path=/; SameSite=Lax; HttpOnly"), (scCode, setCookie));
    assertEq(expected = (200, "Cookie: abc"), (c2, b2));
    assertEq(expected = (200, "Cookie: (none)"), (c3, b3))

@Test
def testJdkHttpFormRoute(): Unit \ { Assert, IO } =
    let ((code, resp), (badCode, badBody)) = withTestServer(app(), port -> (
        sendRequestH(port, "POST", "/form",
            ("Content-Type", "application/x-www-form-urlencoded") :: Nil,
            Some("name=alice+smith&role=admin")),
        sendRequestH(port, "POST", "/form",
            ("Content-Type", "text/plain") :: Nil,
            Some("name=x"))
    ));
    assertEq(expected = (200, "{\"name\":\"alice smith\",\"role\":\"admin\"}"), (code, resp));
    assertEq(expected = 415, badCode);
    assertTrue(String.contains(substr = "application/x-www-form-urlencoded", badBody))

@Test
def testJdkHttpRedirect(): Unit \ { Assert, IO } =
    let ((code, respBody), (hcode, loc)) = withTestServer(app(), port -> (
        sendRequest(port, "GET", "/redirect", None, None),
        sendForHeaderH(port, "GET", "/redirect", Nil, "Location")
    ));
    assertEq(expected = (302, ""), (code, respBody));
    assertEq(expected = (302, "/"), (hcode, loc))

@Test
def testJdkHttpCorsPreflightAndSimple(): Unit \ { Assert, IO } =
    let routes = corsApply(corsDefaultConfig(),
        get("/cors", _ -> ok("cors")) :: Nil);
    let preHeaders =
        ("Origin", "https://example.com") ::
        ("Access-Control-Request-Method", "POST") ::
        ("Access-Control-Request-Headers", "content-type") ::
        Nil;
    let ((p1, h1, _), (p2, h2, _), (p3, h3, _), (g1, h4, _)) = withTestServer(routes, port -> (
        rawRequest(port, "OPTIONS", "/cors", preHeaders, None),
        rawRequest(port, "OPTIONS", "/cors", preHeaders, None),
        rawRequest(port, "OPTIONS", "/cors", preHeaders, None),
        rawRequest(port, "GET", "/cors", ("Origin", "https://example.com") :: Nil, None)
    ));
    assertEq(expected = (204, "*"), (p1, rawHeader("Access-Control-Allow-Origin", h1)));
    assertEq(expected = (204, "GET, POST, PUT, DELETE, PATCH, HEAD"), (p2, rawHeader("Access-Control-Allow-Methods", h2)));
    assertEq(expected = (204, "Content-Type, Authorization"), (p3, rawHeader("Access-Control-Allow-Headers", h3)));
    assertEq(expected = (200, "*"), (g1, rawHeader("Access-Control-Allow-Origin", h4)));
    let (missCode, _, _) = withTestServer(routes, port ->
        rawRequest(port, "OPTIONS", "/nope",
            ("Origin", "https://example.com") :: ("Access-Control-Request-Method", "GET") :: Nil,
            None)
    );
    assertEq(expected = 404, missCode);
    let restricted = corsApply(
        corsWithAllowOrigins("https://ok.example" :: Nil, corsDefaultConfig()),
        get("/cors", _ -> ok("cors")) :: Nil);
    let (denyCode, _, _) = withTestServer(restricted, port ->
        rawRequest(port, "OPTIONS", "/cors",
            ("Origin", "https://evil.example") :: ("Access-Control-Request-Method", "GET") :: Nil,
            None)
    );
    assertEq(expected = 403, denyCode)

@Test
def testJdkHttpStaticConditionalGet(): Unit \ { Assert, IO } =
    let files = loadStaticDir("static");
    let (tagCode, tag) = withTestServer(appWith(files), port ->
        sendForHeaderH(port, "GET", "/static/hello.txt", Nil, "ETag")
    );
    assertEq(expected = 200, tagCode);
    assertTrue(String.startsWith(prefix = "\"", tag));
    let ((code304, body304), (etagCode, etag304)) = withTestServer(appWith(files), port -> (
        sendRequestH(port, "GET", "/static/hello.txt", ("If-None-Match", tag) :: Nil, None),
        sendForHeaderH(port, "GET", "/static/hello.txt", ("If-None-Match", tag) :: Nil, "ETag")
    ));
    assertEq(expected = (304, ""), (code304, body304));
    assertEq(expected = (304, tag), (etagCode, etag304))

@Test
def testJdkHttpStaticRangeResponses(): Unit \ { Assert, IO } =
    let files = loadStaticDir("static");
    let rangeHeaders = ("Range", "bytes=0-4") :: Nil;
    let ((code, respBody), (hcode, cr), (acode, ar)) = withTestServer(appWith(files), port -> (
        sendRequestH(port, "GET", "/static/hello.txt", rangeHeaders, None),
        sendForHeaderH(port, "GET", "/static/hello.txt", rangeHeaders, "Content-Range"),
        sendForHeaderH(port, "GET", "/static/hello.txt", rangeHeaders, "Accept-Ranges")
    ));
    assertEq(expected = (206, "Hello"), (code, respBody));
    assertEq(expected = (206, "bytes 0-4/28"), (hcode, cr));
    assertEq(expected = (206, "bytes"), (acode, ar));
    let (unsatCode, unsatBody) = withTestServer(appWith(files), port ->
        sendRequestH(port, "GET", "/static/hello.txt", ("Range", "bytes=999-") :: Nil, None)
    );
    assertEq(expected = 416, unsatCode);
    assertTrue(String.contains(substr = "range not satisfiable", unsatBody))

@Test
def testJdkHttpHeadStatic(): Unit \ { Assert, IO } =
    let files = loadStaticDir("static");
    let ((code, respBody), (hcode, ct)) = withTestServer(appWith(files), port -> (
        sendRequest(port, "HEAD", "/static/hello.txt", None, None),
        sendForHeaderH(port, "HEAD", "/static/hello.txt", Nil, "Content-Type")
    ));
    assertEq(expected = (200, ""), (code, respBody));
    assertEq(expected = (200, "text/plain; charset=utf-8"), (hcode, ct))

@Test
def testJdkHttpPreservesQuestionMarksInQuery(): Unit \ { Assert, IO } =
    let routes = get("/params", req ->
        let q = Option.getWithDefault("", queryParam("q", req));
        let lang = Option.getWithDefault("", queryParam("lang", req));
        ok(q + "|" + lang)) :: Nil;
    let res = withTestServer(routes, port ->
        rawRequest(port, "GET", "/params?q=where?now??&lang=ja", Nil, None));
    match res {
        case (code, _, text) => assertEq(expected = (200, "where?now??|ja"), (code, text))
    }

@Test
def testJdkHttpDecodesEncodedQueryOnlyOnce(): Unit \ { Assert, IO } =
    let result = withTestServer(app(), port ->
        sendRequest(port, "GET", "/search?q=%E6%97%A5%E6%9C%AC%3F%26%3D%252F", None, None));
    assertEq(expected = (200, "Search: 日本?&=%2F"), result)

@Test
def testJdkHttpEmptyAndMissingQuery(): Unit \ { Assert, IO } =
    let results = withTestServer(app(), port ->
        let noQuery = sendRequest(port, "GET", "/search", None, None);
        let emptyQuery = sendRequest(port, "GET", "/search?", None, None);
        (noQuery, emptyQuery));
    assertEq(expected = ((200, "Search: (empty)"), (200, "Search: (empty)")), results)

@Test
def testJdkHttpResetContentOmitsBody(): Unit \ { Assert, IO } =
    let routes = get("/reset", _ -> mkResponse(205, "text/plain; charset=utf-8", "ignored")) :: Nil;
    let (code, _, text) = withTestServer(routes, port -> rawRequest(port, "GET", "/reset", Nil, None));
    assertEq(expected = (205, ""), (code, text))


// Raw socket checks distinguish actual wire bodies from what HTTP clients
// suppress for HEAD or status codes that do not permit content.
def withBadFraming(res: Response): Response =
    withHeader("tRaNsFeR-eNcOdInG", "chunked",
        withHeader("cOnTeNt-LeNgTh", "999", res))

@Test
def testJdkHttpTextOwnsFraming(): Unit \ { Assert, IO } =
    let routes = get("/text", _ -> withBadFraming(ok("日本語"))) :: Nil;
    let (code, hs, wire) = withTestServer(routes, port -> rawRequest(port, "GET", "/text", Nil, None));
    assertEq(expected = (200, "日本語"), (code, wire));
    assertEq(expected = Some("9" :: Nil), Map.get("content-length", hs));
    assertEq(expected = "none", rawHeader("Transfer-Encoding", hs))

@Test
def testJdkHttpEmptyResponsesUseZeroLength(): Unit \ { Assert, IO } =
    let routes =
        get("/text", _ -> withBadFraming(ok(""))) ::
        get("/binary", _ -> withBadFraming(binary("application/octet-stream", Nil))) :: Nil;
    let ((c1, h1, b1), (c2, h2, b2)) = withTestServer(routes, port -> (
        rawRequest(port, "GET", "/text", Nil, None),
        rawRequest(port, "GET", "/binary", Nil, None)
    ));
    assertEq(expected = (200, "0", "none", ""), (c1, rawHeader("Content-Length", h1), rawHeader("Transfer-Encoding", h1), b1));
    assertEq(expected = (200, "0", "none", ""), (c2, rawHeader("Content-Length", h2), rawHeader("Transfer-Encoding", h2), b2));
    assertEq(expected = (Some("0" :: Nil), Some("0" :: Nil)), (Map.get("content-length", h1), Map.get("content-length", h2)))

@Test
def testJdkHttpHeadTextAndBinaryLength(): Unit \ { Assert, IO } =
    let routes =
        get("/text", _ -> withBadFraming(ok("日本語"))) ::
        get("/binary", _ -> withBadFraming(binary("application/octet-stream", 1i8 :: 2i8 :: 3i8 :: Nil))) :: Nil;
    let ((c1, h1, b1), (c2, h2, b2)) = withTestServer(routes, port -> (
        rawRequest(port, "HEAD", "/text", Nil, None),
        rawRequest(port, "HEAD", "/binary", Nil, None)
    ));
    assertEq(expected = (200, "9", "none", ""), (c1, rawHeader("Content-Length", h1), rawHeader("Transfer-Encoding", h1), b1));
    assertEq(expected = (200, "3", "none", ""), (c2, rawHeader("Content-Length", h2), rawHeader("Transfer-Encoding", h2), b2));
    assertEq(expected = (Some("9" :: Nil), Some("3" :: Nil)), (Map.get("content-length", h1), Map.get("content-length", h2)))

@Test
def testJdkHttpHeadExplicitLengthMetadata(): Unit \ { Assert, IO } =
    let routes =
        headRoute("/known", _ -> withHeader("Content-Length", "123", ok(""))) ::
        headRoute("/unknown", _ -> ok("")) ::
        headRoute("/invalid", _ -> withHeader("Content-Length", "-1", ok(""))) ::
        headRoute("/multiple", _ -> addHeader("Content-length", "12", withHeader("Content-Length", "123", ok("")))) :: Nil;
    let ((_, h1, b1), (_, h2, b2), (_, h3, b3), (_, h4, b4)) = withTestServer(routes, port -> (
        rawRequest(port, "HEAD", "/known", Nil, None),
        rawRequest(port, "HEAD", "/unknown", Nil, None),
        rawRequest(port, "HEAD", "/invalid", Nil, None),
        rawRequest(port, "HEAD", "/multiple", Nil, None)
    ));
    assertEq(expected = ("123", "none", "none", "none"), (rawHeader("Content-Length", h1), rawHeader("Content-Length", h2), rawHeader("Content-Length", h3), rawHeader("Content-Length", h4)));
    assertEq(expected = ("", "", "", ""), (b1, b2, b3, b4));
    assertEq(expected = (Some("123" :: Nil), None, None, None), (Map.get("content-length", h1), Map.get("content-length", h2), Map.get("content-length", h3), Map.get("content-length", h4)))

@Test
def testJdkHttpNoContentFraming(): Unit \ { Assert, IO } =
    let routes =
        get("/nocontent", _ -> withBadFraming(mkResponse(204, "text/plain", "ignored"))) ::
        get("/reset", _ -> withBadFraming(mkResponse(205, "text/plain", "ignored"))) ::
        get("/notmodified", _ -> withHeader("Transfer-Encoding", "chunked", mkResponse(304, "text/plain", ""))) ::
        get("/notmodified-known", _ -> withBadFraming(mkResponse(304, "text/plain", ""))) :: Nil;
    let ((c1, h1, b1), (c2, h2, b2), (c3, h3, b3), (c4, h4, b4), (c5, h5, b5)) = withTestServer(routes, port -> (
        rawRequest(port, "GET", "/nocontent", Nil, None),
        rawRequest(port, "GET", "/reset", Nil, None),
        rawRequest(port, "GET", "/notmodified", Nil, None),
        rawRequest(port, "GET", "/notmodified-known", Nil, None),
        rawRequest(port, "HEAD", "/reset", Nil, None)
    ));
    assertEq(expected = (204, "none", "none", ""), (c1, rawHeader("Content-Length", h1), rawHeader("Transfer-Encoding", h1), b1));
    assertEq(expected = (205, "0", "none", ""), (c2, rawHeader("Content-Length", h2), rawHeader("Transfer-Encoding", h2), b2));
    assertEq(expected = (304, "none", "none", ""), (c3, rawHeader("Content-Length", h3), rawHeader("Transfer-Encoding", h3), b3));
    assertEq(expected = (304, "999", "none", ""), (c4, rawHeader("Content-Length", h4), rawHeader("Transfer-Encoding", h4), b4));
    assertEq(expected = (205, "0", "none", ""), (c5, rawHeader("Content-Length", h5), rawHeader("Transfer-Encoding", h5), b5))


@Test
def testJdkSuppliedLengthAcceptsOnlySingleAsciiDecimal(): Unit \ Assert =
    let valid = value -> suppliedLength(withHeader("cOnTeNt-LeNgTh", value, ok("")));
    assertEq(expected = Some(0i64), valid("0"));
    assertEq(expected = Some(123i64), valid("00123"));
    assertEq(expected = Some(9223372036854775807i64), valid("9223372036854775807"));
    assertEq(expected = List.repeat(8, None),
        List.map(valid, "" :: "-1" :: "+1" :: " 1" :: "1, 1" :: "1.0" :: "１" :: "9223372036854775808" :: Nil));
    assertEq(expected = None, suppliedLength(addHeader("CONTENT-LENGTH", "12", withHeader("Content-Length", "12", ok("")))))

@Test
def testJdkHttpHeadFramingOnPersistentConnection(): Unit \ { Assert, IO } =
    let routes = get("/text", _ -> withBadFraming(ok("日本語"))) :: Nil;
    let result = withTestServer(routes, port ->
        rawWire(port,
            "HEAD /text HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\n\r\n" +
            "GET /text HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nConnection: close\r\n\r\n"));
    assertTrue(not Option.isEmpty(result));
    let raw = Option.getWithDefault("", result);
    match String.splitOn(substr = "\r\n\r\n", raw) {
        case headHeaders :: getHeaders :: text :: Nil =>
            let (hcode, hhs, hbody) = parseRawResponse(headHeaders + "\r\n\r\n");
            let (gcode, ghs, gbody) = parseRawResponse(getHeaders + "\r\n\r\n" + text);
            assertEq(expected = (200, Some("9" :: Nil), None, ""), (hcode, Map.get("content-length", hhs), Map.get("transfer-encoding", hhs), hbody));
            assertEq(expected = (200, Some("9" :: Nil), None, "日本語"), (gcode, Map.get("content-length", ghs), Map.get("transfer-encoding", ghs), gbody))
        case _ => assertTrue(false)
    }


@Test
def testJdkHttpBinaryFramingPreservesOtherHeaders(): Unit \ { Assert, IO } =
    let routes = get("/binary", _ ->
        withBadFraming(addHeader("Set-cookie", "second=2",
            withHeader("Set-Cookie", "first=1",
                binary("application/octet-stream", 65i8 :: 66i8 :: 67i8 :: Nil))))) :: Nil;
    let (code, hs, wire) = withTestServer(routes, port -> rawRequest(port, "GET", "/binary", Nil, None));
    assertEq(expected = (200, "ABC"), (code, wire));
    assertEq(expected = Some("3" :: Nil), Map.get("content-length", hs));
    assertEq(expected = None, Map.get("transfer-encoding", hs));
    assertEq(expected = Some("application/octet-stream" :: Nil), Map.get("content-type", hs));
    assertEq(expected = Some("first=1" :: "second=2" :: Nil), Map.get("set-cookie", hs))

// ---- Outbound sanitization, unrecognized methods, log sanitization, static symlink safety

@Test
def testJdkHttpSanitizesBadHeadersContentTypeAndStatus(): Unit \ { Assert, IO } =
    let routes =
        get("/crlf", _ -> withHeader("X-Test", "ok\r\nSet-Cookie: evil=1", ok("no"))) ::
        get("/fold-sp", _ -> withHeader("X-Test", "ok\r\n X-Injected: 1", ok("no"))) ::
        get("/fold-tab", _ -> withHeader("X-Test", "ok\r\n\tX-Injected: 1", ok("no"))) ::
        get("/nul", _ -> withHeader("X-Test", "a\u0000b", ok("no"))) ::
        get("/del", _ -> withHeader("X-Test", "a\u007fb", ok("no"))) ::
        get("/non-ascii", _ -> withHeader("X-Test", "日本語", ok("no"))) ::
        get("/bad-name", _ -> withHeader("Bad Name", "v", ok("no"))) ::
        get("/empty-name", _ -> withHeader("", "v", ok("no"))) ::
        get("/bad-ct", _ -> mkResponse(200, "text/plain\r\nX: 1", "no")) ::
        get("/empty-ct", _ -> mkResponse(200, "", "no")) ::
        get("/status-103", _ -> mkResponse(103, "text/plain", "")) ::
        get("/status-99", _ -> mkResponse(99, "text/plain", "")) ::
        get("/status-600", _ -> mkResponse(600, "text/plain", "")) ::
        get("/ok", _ -> ok("alive")) :: Nil;
    let paths = "/crlf" :: "/fold-sp" :: "/fold-tab" :: "/nul" :: "/del" :: "/non-ascii" ::
        "/bad-name" :: "/empty-name" :: "/bad-ct" :: "/empty-ct" ::
        "/status-103" :: "/status-99" :: "/status-600" :: Nil;
    let (results, okRes) = withTestServer(routes, port -> (
        List.map(p -> rawRequest(port, "GET", p, Nil, None), paths),
        rawRequest(port, "GET", "/ok", Nil, None)
    ));
    List.forEach(match (code, hs, respBody) -> {
        assertEq(expected = (500, "{\"error\":\"Internal Server Error\"}"), (code, respBody));
        assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", hs)));
        assertEq(expected = None, Map.get("set-cookie", hs));
        assertEq(expected = None, Map.get("x-injected", hs));
        assertEq(expected = None, Map.get("x-test", hs))
    }, results);
    let (okCode, _, okBody) = okRes;
    assertEq(expected = (200, "alive"), (okCode, okBody))

@Test
def testJdkHttpUnknownMethodReturns501AndCloses(): Unit \ { Assert, IO } =
    let routes = get("/ok", _ -> ok("alive")) :: Nil;
    let ((c1, h1, b1), (c2, h2, b2), (c3, _, b3)) = withTestServer(routes, port -> (
        rawRequest(port, "TRACE", "/ok", Nil, None),
        rawRequest(port, "PROPFIND", "/ok", Nil, Some("body")),
        rawRequest(port, "GET", "/ok", Nil, None)
    ));
    assertEq(expected = (501, "{\"error\":\"Not Implemented\"}"), (c1, b1));
    assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", h1)));
    assertEq(expected = (501, "{\"error\":\"Not Implemented\"}"), (c2, b2));
    assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", h2)));
    assertEq(expected = (200, "alive"), (c3, b3))

@Test
def testJdkFormatLogSanitizesControlBytesAndPreservesUtf8(): Unit \ Assert =
    assertEq(expected = "GET /a/b -> 200", formatLog("GET\r\n", "/a\u001b\u007f/b\n", 200));
    assertEq(expected = "GET /日本語 -> 200", formatLog("GET", "/日本語", 200))

@Test
def testJdkLoadStaticDirSkipsSymlinksAndRejectsInvalidPath(): Unit \ { Assert, IO } =
    assertTrue(Map.isEmpty(loadStaticDir("bad\u0000path")));
    let dir = Files.createTempDirectory("flix-web-static-symlink-");
    let target = Files.createTempFile("flix-web-target-", ".txt");
    Files.writeString(target, "outside");
    Files.writeString(dir.resolve("inside.txt"), "inside");
    Files.createSymbolicLink(dir.resolve("link.txt"), target);
    let files = loadStaticDir(dir.toString());
    Files.deleteIfExists(dir.resolve("link.txt"));
    Files.deleteIfExists(dir.resolve("inside.txt"));
    Files.deleteIfExists(dir);
    Files.deleteIfExists(target);
    assertTrue(Map.memberOf("inside.txt", files));
    assertTrue(not Map.memberOf("link.txt", files));
    assertEq(expected = 1, Map.size(files))

// ---- Programmatic Server lifecycle, Handler entry point, and exception recovery

@Test
def testJdkProgrammaticServerLifecycle(): Unit \ { Assert, IO } =
    let routes = get("/ping", _ -> ok("pong")) :: Nil;
    let server = startOn("127.0.0.1", 0, routes);
    let port = serverPort(server);
    assertTrue(port > 0);
    let (code, respBody) = sendRequest(port, "GET", "/ping", None, None);
    stopServer(server, 0);
    stopServer(server, 0);
    let negErr = try {
        stopServer(server, -1);
        "unexpected"
    } catch {
        case ex: IllegalArgumentException => ex.getMessage()
    };
    assertEq(expected = (200, "pong"), (code, respBody));
    assertEq(expected = "delaySeconds must be non-negative", negErr)

@Test
def testJdkStartHandlerWrapsErrorsAndEnforcesLimit(): Unit \ { Assert, IO } =
    let routes =
        get("/ok", _ -> ok("yes")) ::
        post("/echo", req -> ok(requestBody(req))) :: Nil;
    let wrapped = req -> withHeader("X-Global", "1", router(routes, req));
    let server = startHandlerOnWithLimit("127.0.0.1", 0, 4, wrapped);
    let port = serverPort(server);
    let r200 = rawRequest(port, "GET", "/ok", Nil, None);
    let r404 = rawRequest(port, "GET", "/missing", Nil, None);
    let r405 = rawRequest(port, "POST", "/ok", Nil, None);
    let r413 = rawRequest(port, "POST", "/echo", Nil, Some("12345"));
    stopServer(server, 0);
    let (c200, h200, _) = r200;
    let (c404, h404, _) = r404;
    let (c405, h405, _) = r405;
    let (c413, h413, b413) = r413;
    assertEq(expected = (200, "1"), (c200, rawHeader("X-Global", h200)));
    assertEq(expected = (404, "1"), (c404, rawHeader("X-Global", h404)));
    assertEq(expected = (405, "1"), (c405, rawHeader("X-Global", h405)));
    assertEq(expected = (413, "{\"error\":\"payload too large\"}", "close"),
        (c413, b413, String.toLowerCase(rawHeader("Connection", h413))))

@Test
def testJdkHttpUnhandledHandlerExceptionReturns500AndCloses(): Unit \ { Assert, IO } =
    let routes =
        get("/boom", req -> ok("${String.charAt(0, requestBody(req))}")) ::
        get("/ok", _ -> ok("alive")) :: Nil;
    let ((c1, h1, b1), (c2, _, b2)) = withTestServer(routes, port -> (
        rawRequest(port, "GET", "/boom", Nil, None),
        rawRequest(port, "GET", "/ok", Nil, None)
    ));
    assertEq(expected = (500, "{\"error\":\"Internal Server Error\"}"), (c1, b1));
    assertEq(expected = "close", String.toLowerCase(rawHeader("Connection", h1)));
    assertEq(expected = (200, "alive"), (c2, b2))

@Test
def testJdkQueryParserReceivesRawInputAndCanReject(): Unit \ { Assert, IO } =
    let parse = raw ->
        if (raw == "deny")
            Err(mkResponse(400, "text/plain", "rejected"))
        else
            Ok(Map.singleton("raw", raw));
    let server = startHandlerOnWithQueryParser("127.0.0.1", 0, 3, parse, req ->
        ok(Option.getWithDefault("missing", queryParam("raw", req)) + "/" + requestBody(req)));
    let port = serverPort(server);
    let raw = sendRequest(port, "POST", "/?a=1&a=%26+?x", None, Some("123"));
    let absent = sendRequest(port, "GET", "/", None, None);
    let rejected = sendRequest(port, "GET", "/?deny", None, None);
    let large = sendRequest(port, "POST", "/?deny", None, Some("1234"));
    stopServer(server, 0);
    assertEq(expected = (200, "a=1&a=%26+?x/123"), raw);
    assertEq(expected = (200, "/"), absent);
    assertEq(expected = (400, "rejected"), rejected);
    assertEq(expected = (413, "{\"error\":\"payload too large\"}"), large)

@Test
def testJdkQueryParserFailuresUseNormalResponseGuards(): Unit \ { Assert, IO } =
    let parse = raw ->
        if (raw == "bad")
            Err(withHeader("X-Bad", "a\r\nb", ok("hidden")))
        else
            Ok(Map.singleton("first", "${String.charAt(0, raw)}"));
    let server = startHandlerOnWithQueryParser("127.0.0.1", 0, 0, parse, _ -> ok("alive"));
    let port = serverPort(server);
    let invalid = rawRequest(port, "GET", "/?bad", Nil, None);
    let thrown = rawRequest(port, "GET", "/", Nil, None);
    let valid = sendRequest(port, "GET", "/?good", None, None);
    stopServer(server, 0);
    List.forEach(match (code, hs, b) ->
        assertEq(expected = (500, "close", "{\"error\":\"Internal Server Error\"}"),
            (code, String.toLowerCase(rawHeader("Connection", hs)), b)), invalid :: thrown :: Nil);
    assertEq(expected = (200, "alive"), valid)

@Test
def testJdkDefaultQueryParserStillUsesLastValue(): Unit \ { Assert, IO } =
    let result = withTestServer(app(), port -> sendRequest(port, "GET", "/search?q=one&q=two", None, None));
    assertEq(expected = (200, "Search: two"), result)
