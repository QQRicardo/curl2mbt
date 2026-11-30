///|
test "data from the standard input" {
  let rejected = (arguments : Array[String]) => {
    try @curl2mbt.parse_argv(["curl", ..arguments, "http://h/"]) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  for
    arguments in [
      ["-d", "@-"],
      ["--data-binary", "@-"],
      ["--data-urlencode", "q@-"],
      ["--data-urlencode", "@-"],
      ["--json", "@-"],
      ["-d", "a=1", "-d", "@-"],
    ] {
    let plan = @curl2mbt.parse_argv(["curl", ..arguments, "http://h/"]).plan
    assert_eq(
      @curl2mbt.parse_argv(["curl", ..arguments, "http://h/"]).plan.to_curl(),
      plan.to_curl(),
    )
    assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
    guard plan.body is Some(Data(value)) else { fail("no data") }
    assert_true(
      value.pieces().iter().any(piece => piece is File(path="-", ..)),
      msg=arguments.join(" "),
    )
  }
  assert_eq(
    @curl2mbt.parse("curl --data-urlencode q@- http://h/").plan.to_curl(),
    "curl --data-urlencode q@- http://h/",
  )
  // curl reads the standard input only once; then it is empty.
  assert_eq(rejected(["-d", "@-", "--data-binary", "@-"]), [
    "conflicting-options",
  ])
  // --retry would read it again.
  assert_eq(rejected(["--retry", "1", "-d", "@-"]), ["conflicting-options"])
  // Forms, uploads and header fields do not read it.
  assert_eq(rejected(["-F", "a=@-"]), ["form-syntax"])
  assert_eq(rejected(["-T", "-"]), ["unsupported-value"])
}

///|
test "plans that read the standard input in the wrong place" {
  let plan = @curl2mbt.parse("curl -d @- http://h/").plan
  guard plan.to_json() is Object(fields) else { fail("not an object") }
  let bad : Array[(String, Json)] = [
    ("body", { "data": [{ "file": "-" }, { "text": "&" }, { "file": "-" }] }),
    ("body", { "multipart": [{ "name": "a", "content": [{ "file": "-" }] }] }),
    ("retry", { "count": 1 }),
  ]
  for item in bad {
    let changed = fields.copy()
    changed[item.0] = item.1
    assert_true(
      try @curl2mbt.RequestPlan::from_json(Json::object(changed)) catch {
        _ => true
      } noraise {
        _ => false
      },
      msg=item.0,
    )
  }
}

///|
test "the program that reads the standard input" {
  let code = @curl2mbt.parse("curl --data-binary @- http://h/").plan.emit().code
  assert_true(code.contains("  let body = @stdio.stdin.read_all().binary()\n"))
  assert_false(code.contains("moonbitlang/async/fs"))
  let code = @curl2mbt.parse("curl --data-urlencode q@- http://h/").plan.emit().code
  assert_true(
    code.contains(
      "  let body = form_encoded(b\"q\", @stdio.stdin.read_all().binary())\n",
    ),
  )
}
