import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.io.InputStream
import java.io.PrintStream
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.URI

use Assert.{assertEq}
use core::Web.App.{app, handle}
use core::Web.Method.{Method, Get, Post}
use core::Web.Request.{Request, header, mk, parseQuery, withHeaders}
use core::Web.Request.{body => requestBody}
use core::Web.Response.{Response, body, ok, status, withHeader}
use core::Web.Route.{Route, get, post}

def jdkReq(method: Method, path: String): Request =
    mk(method, path, Map.empty(), "")

def readStreamUtf8(stream: InputStream): String \ IO =
    let bytes = stream.readAllBytes();
    stream.close();
    String.fromBytes(Array.toVector(bytes))

def withTestServer(routes: List[Route], f: Int32 -> (Int32, String) \ IO): (Int32, String) \ IO =
    withTestServerLimit(1048576, routes, f)

def withTestServerLimit(limit: Int32, routes: List[Route], f: Int32 -> (Int32, String) \ IO): (Int32, String) \ IO =
    let server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    server.createContext("/", appHandlerWithLimit(limit, routes));
    server.start();
    let port = server.getAddress().getPort();
    let result = f(port);
    server.stop(0);
    result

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
    assertEq(expected = (405, "GET, PUT, DELETE"), (code, allow))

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
