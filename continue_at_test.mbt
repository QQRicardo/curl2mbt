///|
test "-C in plans" {
  let plan = @curl2mbt.parse("curl -C 5 -o out http://h/").plan
  assert_true(plan.continue_at is Some(From(5)))
  assert_eq(plan.to_curl(), "curl -C 5 -o out http://h/")
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  let plan = @curl2mbt.parse("curl --continue-at - -o out http://h/").plan
  assert_true(plan.continue_at is Some(FileEnd))
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  assert_eq(
    @curl2mbt.parse("curl -C 7 http://h/").plan.to_curl(),
    "curl -C 7 http://h/",
  )
  // -C 0 asks for the whole file.
  let parsed = @curl2mbt.parse("curl -C 0 -o out http://h/")
  assert_true(parsed.plan.continue_at is None)
  assert_eq(parsed.diagnostics.map(d => d.code), ["no-effect"])
}

///|
test "-C with other options" {
  let codes = (text : String) => {
    try @curl2mbt.parse(text) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  for
    other in [
      "-r 1-2", "--remove-on-error -o f", "--no-clobber -o f", "-d x", "-F a=b",
    ] {
    assert_eq(codes("curl -C 3 \{other} http://h/"), ["conflicting-options"])
  }
  for
    other in [
      "-T f", "-I", "--retry 2", "-z 'Mon, 01 Jan 2024 00:00:00 GMT'", "--max-filesize 9",
    ] {
    assert_eq(codes("curl -C 3 \{other} http://h/"), ["unsupported-option"])
  }
  assert_eq(codes("curl -C - http://h/"), ["unsupported-option"])
  for value in ["x", "-1", "", "1234567890123456789"] {
    assert_eq(codes("curl -C '\{value}' http://h/"), ["unsupported-value"])
  }
  guard @curl2mbt.parse("curl -C 2 http://h/").plan.to_json() is Object(fields) else {
    fail("not an object")
  }
  let bads : Array[Json] = [
    { "continue_at": 0 },
    { "continue_at": "x" },
    { "continue_at": "-" },
    { "continue_at": 2, "method": "POST", "explicit_method": true },
    { "continue_at": 2, "retry": { "count": 1 } },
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
test "the program for -C" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code("curl -f -C - -o out http://h/")
  assert_true(
    program.contains(
      "  resume_from.val = @fs.file_size(\"out\") catch { _ => 0 }\n  if resume_from.val > 0 {\n    @fs.write_file(\"out\", b\"\", create_mode=OpenOrCreate, append=true)\n  }\n",
    ),
  )
  assert_true(
    program.contains(
      "  if resume_from.val > 0 {\n    headers[\"Range\"] = \"bytes=\\{resume_from.val}-\"\n  }\n",
    ),
  )
  // curl takes a 416 as a file that is complete, also with -f.
  assert_true(
    program.contains(
      "  if response.code >= 400 && !(resume_from.val > 0 && response.code == 416) {\n",
    ),
  )
  assert_true(program.contains("    match resumed_part(response, offset) {\n"))
  let program = code("curl -L -C 9 http://h/")
  assert_true(program.contains("    headers[\"Range\"] = \"bytes=9-\"\n"))
  assert_true(program.contains("  let offset = 9L\n"))
  assert_false(program.contains("resume_from"))
  assert_false(code("curl http://h/").contains("resumed_part"))
}
