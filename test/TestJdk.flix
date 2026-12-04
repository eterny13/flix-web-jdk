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
use core::Web.Response.{Response, body, ok, status}
use core::Web.Route.{Route, get, post}

def jdkReq(method: Method, path: String): Request =
    mk(method, path, Map.empty(), "")

def readStreamUtf8(stream: InputStream): String \ IO =
    let bytes = stream.readAllBytes();
    stream.close();
    String.fromBytes(Array.toVector(bytes))

def withTestServer(routes: List[Route], f: Int32 -> (Int32, String) \ IO): (Int32, String) \ IO =
    let server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
    server.createContext("/", appHandler(routes));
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
    try {
        let url = URI.create("http://127.0.0.1:${port}${pathAndQuery}").toURL();
        let conn = unchecked_cast(url.openConnection() as HttpURLConnection);
        conn.setRequestMethod(method);
        match contentType {
            case Some(ct) => conn.setRequestProperty("Content-Type", ct)
            case None => ()
        };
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
