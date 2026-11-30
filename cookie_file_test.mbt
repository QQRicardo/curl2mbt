///|
test "-b FILE" {
  let parsed = @curl2mbt.parse("curl -b jar -b 'a=1' -b 'my jar' http://h/")
  assert_eq(parsed.plan.cookie_files, ["jar", "my jar"])
  assert_eq(parsed.diagnostics.map(d => d.code), ["cookie-file", "cookie-file"])
  assert_eq(parsed.plan.to_curl(), "curl -b a=1 -b jar -b 'my jar' http://h/")
  assert_eq(
    @curl2mbt.RequestPlan::from_json(parsed.plan.to_json()),
    parsed.plan,
  )
  // A value with = is a cookie, also after @.
  let plan = @curl2mbt.parse("curl -b @a=b http://h/").plan
  assert_eq(plan.cookie_files, [])
  // An empty name only turns the cookie engine on.
  assert_eq(@curl2mbt.parse("curl -b '' http://h/").plan.cookie_files, [])
  let rejected = (arguments : Array[String]) => {
    try @curl2mbt.parse_argv(["curl", ..arguments, "http://h/"]) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  assert_eq(rejected(["-b", "-"]), ["file-not-supported"])
  assert_eq(rejected(["-b", "jar", "-H", "Cookie: a=b"]), [
    "cookie-file", "conflicting-options",
  ])
  // Programs do not keep cookies across redirects.
  let plan = @curl2mbt.parse("curl -b jar -L http://h/").plan
  assert_true(
    try plan.emit() |> ignore catch {
      _ => true
    } noraise {
      _ => false
    },
  )
  guard parsed.plan.to_json() is Object(fields) else { fail("not an object") }
  for
    bad in [
      Json::array([]),
      Json::array([Json::string("a=b")]),
      Json::array([Json::string("-")]),
      Json::string("jar"),
    ] {
    let changed = fields.copy()
    changed["cookie_files"] = bad
    assert_true(
      try @curl2mbt.RequestPlan::from_json(Json::object(changed)) catch {
        _ => true
      } noraise {
        _ => false
      },
    )
  }
}

///|
test "the program for -b FILE" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code("curl -b jar -b a=1 http://h/p/q?x")
  assert_true(
    program.contains(
      "  let cookies = file_cookies([\"jar\"], \"h\", \"/p/q\", secure=false, is_ip=false)\n",
    ),
  )
  assert_true(program.contains("    Some(more) => cookies + \"; \" + more\n"))
  assert_true(program.contains("async fn file_cookies("))
  // https, localhost and 127.0.0.1 are secure to curl.
  let program = code("curl -b jar https://h/")
  assert_true(program.contains("secure=true, is_ip=false)"))
  let program = code("curl -b jar http://127.0.0.1:8080/")
  assert_true(
    program.contains(
      "file_cookies([\"jar\"], \"127.0.0.1\", \"/\", secure=true, is_ip=true)",
    ),
  )
  // A header file must not have a Cookie field then.
  let program = code("curl -b jar -H @h http://h/")
  assert_true(
    program.contains(
      "add_header_fields(headers, header_fields, [\"cookie\"], false)",
    ),
  )
}
