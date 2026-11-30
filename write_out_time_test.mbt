///|
test "-w with times" {
  let plan = @curl2mbt.parse(
      "curl -w '%{time_total} %{time_starttransfer} %{time_redirect} %{speed_download}' http://h/",
    ).plan
  assert_eq(
    plan.write_out,
    Some(
      "%{time_total} %{time_starttransfer} %{time_redirect} %{speed_download}",
    ),
  )
  assert_eq(@curl2mbt.RequestPlan::from_json(plan.to_json()), plan)
  let codes = (text : String) => {
    try @curl2mbt.parse(text) catch {
      @curl2mbt.CurlError(diagnostics) => diagnostics.map(d => d.code)
    } noraise {
      _ => []
    }
  }
  for
    name in [
      "time_namelookup", "time_connect", "time_appconnect", "time_pretransfer", "time_posttransfer",
      "time_queue", "speed_upload", "size_upload",
    ] {
    assert_eq(codes("curl -w '%{\{name}}' http://h/"), ["unsupported-value"])
  }
}

///|
test "the program for -w with times" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code(
    "curl -w '%{time_total} %{time_starttransfer} %{time_redirect} %{speed_download}' http://h/",
  )
  assert_true(program.contains("  timing.started = @async.now()\n"))
  assert_true(
    program.contains(
      "  let response = client.end_request()\n  timing.first_byte = @async.now()\n",
    ),
  )
  assert_true(
    program.contains(
      "  let time_total = seconds(@async.now() - timing.started)\n",
    ),
  )
  // Without -L there is no redirect to count.
  assert_true(
    program.contains("\\{time_starttransfer} 0.000000 \\{speed_download}"),
  )
  assert_true(
    program.contains(
      "  let speed_download = speed(body.binary().length(), @async.now() - timing.started)\n",
    ),
  )
  assert_false(program.contains("final_start"))
  // With -L the last request has its own start.
  let program = code("curl -L -w '%{time_redirect}' http://h/")
  assert_true(
    program.contains(
      "    if redirects > 0 {\n      timing.final_start = @async.now()\n    }\n",
    ),
  )
  assert_false(program.contains("first_byte"))
  assert_false(program.contains("fn speed("))
  // Only the speed needs no seconds.
  let program = code("curl -w '%{speed_download}' http://h/")
  assert_false(program.contains("fn seconds("))
  assert_true(program.contains("fn speed("))
  // No times, no clock.
  assert_false(code("curl -w '%{http_code}' http://h/").contains("Timing"))
}
