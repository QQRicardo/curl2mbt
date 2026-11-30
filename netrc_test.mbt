///|
test "--netrc, --netrc-file and --netrc-optional in plans" {
  let fields = (netrc : @curl2mbt.Netrc?) => {
    netrc.map(netrc => (netrc.file, netrc.optional, netrc.user, netrc.password))
  }
  let netrc = (text : String) => fields(@curl2mbt.parse(text).plan.netrc)
  assert_eq(netrc("curl --netrc http://h/"), Some((None, false, None, None)))
  assert_eq(
    netrc("curl --netrc-file n http://h/"),
    Some((Some("n"), false, None, None)),
  )
  assert_eq(
    netrc("curl --netrc-optional --netrc-file n http://h/"),
    Some((Some("n"), true, None, None)),
  )
  assert_eq(netrc("curl --netrc --no-netrc http://h/"), None)
  // The user of the URL is the login to look for, and its password is
  // sent if the file has none.
  let plan = @curl2mbt.parse("curl --netrc-file n 'http://u%40x:p%3Aw@h/'").plan
  assert_eq(
    fields(plan.netrc),
    Some((Some("n"), false, Some("u@x"), Some("p:w"))),
  )
  assert_eq(plan.auth, None)
  assert_eq(plan.to_curl(), "curl --netrc-file n http://u%40x:p%3aw@h/")
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  let plan = @curl2mbt.parse("curl --netrc-optional http://u@h/").plan
  assert_eq(fields(plan.netrc), Some((None, true, Some("u"), None)))
  assert_eq(plan.to_curl(), "curl --netrc-optional http://u@h/")
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  assert_eq(
    @curl2mbt.parse("curl --netrc -L http://h/").plan.to_curl(),
    "curl --netrc -L http://h/",
  )
}

///|
test "when curl does not use the .netrc file" {
  let parsed = (text : String) => @curl2mbt.parse(text)
  for
    text in [
      "curl -u a:b --netrc http://h/", "curl -H 'Authorization: x' --netrc http://h/",
      "curl --oauth2-bearer t --netrc http://h/", "curl --netrc-optional http://u:p@h/",
      "curl --netrc-optional http://u:@h/",
    ] {
    let parsed = parsed(text)
    assert_eq(parsed.plan.netrc, None)
    assert_true(parsed.diagnostics.iter().any(d => d.code == "no-effect"))
  }
  // A password in the URL without --netrc-optional still makes curl look.
  assert_true(parsed("curl --netrc http://u:p@h/").plan.netrc is Some(_))
  assert_true(
    parsed("curl --netrc-optional http://u:p@h/").plan.auth is Some(_),
  )
  let codes = (text : String) => {
    try @curl2mbt.parse(text) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  assert_eq(codes("curl -L --netrc http://u@h/"), ["unsupported-option"])
  assert_eq(codes("curl --location-trusted --netrc http://h/"), [
    "unsupported-option",
  ])
  assert_eq(codes("curl -H @f --netrc http://h/"), [
    "header-file", "unsupported-option",
  ])
  assert_eq(codes("curl --netrc-file '' http://h/"), ["unsupported-value"])
  assert_eq(codes("curl --netrc-file \"$F\" http://h/"), [
    "variable-not-supported",
  ])
}

///|
test "plans with .netrc files from JSON" {
  let plan = @curl2mbt.parse("curl --netrc-file n http://h/").plan
  guard plan.to_json() is Object(fields) else { fail("not an object") }
  let bads : Array[Json] = [
    { "netrc": { "file": "" } },
    { "netrc": { "password": "p" } },
    { "netrc": { "optional": true, "user": "u", "password": "p" } },
    { "netrc": { "user": "a\nb" } },
    { "netrc": { "file": "n" }, "auth": { "basic": "a:b" } },
    { "netrc": { "user": "u" }, "follow_redirects": true },
    { "netrc": { "file": "n" }, "location_trusted": true },
    { "netrc": { "nope": true } },
  ]
  for bad in bads {
    let changed = fields.copy()
    guard bad is Object(more) else { fail("not an object") }
    for name, value in more {
      changed[name] = value
    }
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
test "the program for a .netrc file" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code("curl --netrc-file n http://u@h:8/")
  assert_true(
    program.contains(
      "  if netrc_credentials(Some(\"n\"), \"h\", Some(b\"u\"), None, required=true) is Some(credentials) {\n    headers[\"Authorization\"] = \"Basic \" + @base64.encode(credentials)\n  }\n",
    ),
  )
  assert_false(program.contains("fn origin_host("))
  // After a redirect the program looks for the new host.
  let program = code("curl -L --netrc-optional http://h/")
  assert_true(
    program.contains(
      "    if netrc_credentials(None, origin_host(origin), None, None, required=false) is Some(credentials) {\n",
    ),
  )
  assert_true(program.contains("fn origin_host("))
  // The password of the URL comes from the environment.
  let emitted = @curl2mbt.parse("curl --netrc http://u:p@h/").plan.emit()
  assert_true(emitted.environment.contains("NETRC_URL_PASSWORD"))
  assert_false(emitted.code.contains("b\"p\""))
  let emitted = @curl2mbt.parse("curl --netrc http://u:p@h/").plan.emit(
    secrets=Inline,
  )
  assert_true(emitted.code.contains("Some(b\"u\"), Some(b\"p\")"))
}
