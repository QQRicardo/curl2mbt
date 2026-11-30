///|
test "-e with ;auto" {
  let plan = @curl2mbt.parse("curl -L -e 'http://first/;auto' http://h/").plan
  assert_true(plan.auto_referer)
  assert_eq(
    plan.headers.filter(h => h.name == "Referer").map(h => h.value.to_text()),
    [Some("http://first/")],
  )
  assert_eq(plan.to_curl(), "curl -e 'http://first/;auto' -L http://h/")
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  let plan = @curl2mbt.parse("curl -L -e ';auto' http://h/").plan
  assert_true(plan.auto_referer)
  assert_true(plan.headers.iter().all(h => h.name != "Referer"))
  assert_eq(plan.to_curl(), "curl -e ';auto' -L http://h/")
  // Without -L it only takes ;auto off.
  let plan = @curl2mbt.parse("curl -e 'x;auto' http://h/").plan
  assert_false(plan.auto_referer)
  assert_eq(plan.to_curl(), "curl -e x http://h/")
  // A later -e without it turns it off, and a header line wins.
  assert_false(
    @curl2mbt.parse("curl -L -e ';auto' -e x http://h/").plan.auto_referer,
  )
  assert_false(
    @curl2mbt.parse("curl -L -e ';auto' -H 'Referer: y' http://h/").plan.auto_referer,
  )
  // Other semicolons are text.
  let plan = @curl2mbt.parse("curl -e 'a;b' http://h/").plan
  assert_eq(plan.to_curl(), "curl -e 'a;b' http://h/")
  assert_true(
    try @curl2mbt.parse("curl -e \"x$A\" http://h/") |> ignore catch {
      _ => true
    } noraise {
      _ => false
    },
  )
  guard @curl2mbt.parse("curl -e ';auto' http://h/").plan.to_json()
    is Object(fields) else {
    fail("not an object")
  }
  fields["auto_referer"] = true
  assert_true(
    try @curl2mbt.RequestPlan::from_json(Json::object(fields)) catch {
      _ => true
    } noraise {
      _ => false
    },
  )
}

///|
test "the program for -e ;auto" {
  let code = @curl2mbt.parse("curl -L -e 'http://first/;auto' http://h/x").plan.emit().code
  assert_true(code.contains("  let mut referer = \"http://first/\"\n"))
  assert_true(
    code.contains(
      "    if referer != \"\" {\n      headers[\"Referer\"] = referer\n    }\n",
    ),
  )
  assert_true(
    code.contains("    referer = origin + path\n    origin = next_origin\n"),
  )
}
