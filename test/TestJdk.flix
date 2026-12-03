use Assert.{assertEq}
use core::Web.App.handle
use core::Web.Method.{Method, Get, Post}
use core::Web.Request.{Request, mk, parseQuery}
use core::Web.Response.{status, body}

def jdkReq(method: Method, path: String): Request =
    mk(method, path, Map.empty(), "")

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
