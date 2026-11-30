///|
test "--proto and --proto-redir" {
  let allowed = (arguments : Array[String]) => {
    @curl2mbt.parse_argv(["curl", "-L", ..arguments, "https://h/"]).plan.redirect_protocols
  }
  assert_eq(allowed([]), ["http", "https"])
  assert_eq(allowed(["--proto", "=https"]), ["https"])
  assert_eq(allowed(["--proto", "-all,https"]), ["https"])
  assert_eq(allowed(["--proto", "-http"]), ["https"])
  assert_eq(allowed(["--proto", "=ftp,+https"]), ["https"])
  assert_eq(allowed(["--proto", "-all,+all,-HTTP"]), ["https"])
  assert_eq(allowed(["--proto-redir", "=http"]), ["http"])
  assert_eq(allowed(["--proto", "-http", "--proto-redir", "=http,ftp"]), [])
  // Without -L the plan does not keep them.
  let plan = @curl2mbt.parse("curl --proto-redir =http https://h/").plan
  assert_eq(plan.redirect_protocols, ["http", "https"])
  let plan = @curl2mbt.parse("curl -L --proto =https https://h/").plan
  assert_eq(plan.to_curl(), "curl --proto-redir =https -L https://h/")
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  let rejected = (arguments : Array[String]) => {
    try @curl2mbt.parse_argv(["curl", ..arguments, "http://h/"]) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  // curl makes no request then.
  assert_eq(rejected(["--proto", "=https"]), ["disabled-protocol"])
  assert_eq(rejected(["--proto-redir", "-all"]), ["unsupported-value"])
  guard plan.to_json() is Object(fields) else { fail("not an object") }
  for
    bad in [
      Json::array([Json::string("ftp")]),
      Json::array([Json::string("https"), Json::string("http")]),
      Json::array([Json::string("http"), Json::string("https")]),
      Json::string("https"),
    ] {
    let changed = fields.copy()
    changed["redirect_protocols"] = bad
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
test "--proto-default" {
  let parsed = @curl2mbt.parse("curl --proto-default HTTPS h/x")
  assert_eq(parsed.plan.url.to_string(), "https://h/x")
  assert_eq(parsed.diagnostics.map(d => d.code), ["guessed-scheme"])
  // It takes the place of the guess from the host name.
  let plan = @curl2mbt.parse("curl --proto-default http ftp.h/x").plan
  assert_eq(plan.url.to_string(), "http://ftp.h/x")
  // A URL with a scheme keeps it.
  let plan = @curl2mbt.parse("curl --proto-default https http://h/").plan
  assert_eq(plan.url.scheme, "http")
  assert_true(
    try @curl2mbt.parse("curl --proto-default ftp h/") |> ignore catch {
      _ => true
    } noraise {
      _ => false
    },
  )
}

///|
test "the program for --proto-redir" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code("curl -L --proto-redir =https https://h/")
  assert_true(
    program.contains(
      "    let (next_origin, next_path) = redirect_target(origin, path, location)\n    if next_origin.has_prefix(\"http:\") {\n      fail(\"curl does not follow a redirect to http here\")\n    }\n",
    ),
  )
  let program = code("curl -L https://h/")
  assert_false(program.contains("does not follow a redirect"))
}
