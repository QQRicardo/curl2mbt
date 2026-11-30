///|
test "-H @FILE" {
  let parsed = @curl2mbt.parse("curl -H @a -H 'X: 1' -H @'b c' http://h/")
  assert_eq(parsed.plan.header_files, ["a", "b c"])
  assert_eq(parsed.diagnostics.map(d => d.code), ["header-file", "header-file"])
  assert_eq(parsed.plan.to_curl(), "curl -H 'X: 1' -H @a -H '@b c' http://h/")
  assert_eq(
    @curl2mbt.RequestPlan::from_json(parsed.plan.to_json()),
    parsed.plan,
  )
  let rejected = (arguments : Array[String]) => {
    try @curl2mbt.parse_argv(["curl", ..arguments, "http://h/"]) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  assert_eq(rejected(["-H", "@-"]), ["file-not-supported"])
  assert_eq(rejected(["-H", "@"]), ["file-not-supported"])
  guard parsed.plan.to_json() is Object(fields) else { fail("not an object") }
  for
    bad in [
      Json::array([]),
      Json::array([Json::string("-")]),
      Json::array([Json::string("")]),
      Json::string("a"),
    ] {
    let changed = fields.copy()
    changed["header_files"] = bad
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
test "the program for -H @FILE" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code("curl -H @hdr -H 'X-A: 1' -d x http://h/x")
  assert_true(program.contains("  let header_fields = header_file(\"hdr\")\n"))
  // Accept and the Content-Type of -d are curl's own, which the file may
  // replace; X-A is the command's.
  assert_true(
    program.contains(
      "  add_header_fields(headers, header_fields, [\"x-a\"], false)\n  client.request(Post, \"/x\", extra_headers=headers)\n",
    ),
  )
  assert_true(program.contains("async fn header_file(path : String)"))
  // A form has a Content-Type of its own.
  let program = code("curl -H @hdr -F a=b http://h/x")
  assert_true(
    program.contains(
      "  add_header_fields(headers, header_fields, [\"content-type\"], false)\n",
    ),
  )
  // Authorization and Cookie of the file are for the first host only.
  let program = code("curl -L -H @a -H @b http://h/x")
  assert_true(
    program.contains(
      "  let header_fields = [..header_file(\"a\"), ..header_file(\"b\")]\n",
    ),
  )
  assert_true(
    program.contains(
      "    add_header_fields(headers, header_fields, [], origin != first)\n",
    ),
  )
  let program = code("curl --location-trusted -H @a http://h/x")
  assert_true(
    program.contains(
      "    add_header_fields(headers, header_fields, [], false)\n",
    ),
  )
  // Fields that curl adds because of other options are the command's.
  let program = code(
    "curl --compressed --etag-compare t -z 'Jan 1 2000' -H @a http://h/",
  )
  assert_true(
    program.contains(
      "[\"if-modified-since\", \"if-none-match\", \"accept-encoding\"]",
    ),
  )
}
