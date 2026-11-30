///|
test "%output{} of -w and --stderr" {
  let parsed = @curl2mbt.parse(
    "curl --stderr err -w 'a%output{o}b%output{>>o}c' http://h/",
  )
  assert_eq(parsed.plan.stderr_file, Some("err"))
  assert_eq(parsed.diagnostics.map(d => d.code), ["stderr-file"])
  assert_eq(
    parsed.plan.to_curl(),
    "curl --stderr err -w 'a%output{o}b%output{>>o}c' http://h/",
  )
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
  assert_eq(rejected(["--stderr", "a", "--stderr", "b"]), [
    "stderr-file", "conflicting-options",
  ])
  assert_eq(rejected(["--stderr", ""]), ["unsupported-value"])
  assert_eq(rejected(["-w", "%output{" + "x".repeat(600) + "}"]), [
    "unsupported-value",
  ])
}

///|
test "the program for %output{} and --stderr" {
  let code = (text : String) => @curl2mbt.parse(text).plan.emit().code
  let program = code(
    "curl --stderr err -w 'a%{http_code}%output{o}b%{stderr}c%output{>>o}d%{stdout}e' http://h/",
  )
  assert_true(
    program.contains(
      "async fn main {\n  let stderr_sink = open_sink(\"err\", append=false, Stderr, owned=false)\n",
    ),
  )
  assert_true(
    program.contains(
      (
        #|  let mut sink : Sink = Stdout
        #|  sink.write("a\{response.code}")
        #|  sink = open_sink("o", append=false, sink, owned=true)
        #|  sink.write("b")
        #|  sink.close()
        #|  sink = stderr_sink
        #|  sink.write("c")
        #|  sink = open_sink("o", append=true, sink, owned=true)
        #|  sink.write("d")
        #|  sink.close()
        #|  sink = Stdout
        #|  sink.write("e")
        #|  sink.close()
      ),
    ),
  )
  assert_true(program.contains("enum Sink {"))
  // curl makes the file even if nothing goes there.
  let program = code("curl --stderr err http://h/")
  assert_true(
    program.contains(
      "  ignore(open_sink(\"err\", append=false, Stderr, owned=false))\n",
    ),
  )
  // - is the standard output.
  let program = code("curl --stderr - -w '%{stderr}x' http://h/")
  assert_true(program.contains("  @stdio.stdout.write(\"x\")\n"))
  assert_false(program.contains("Sink"))
  // curl keeps writing where it did for an empty name.
  let program = code("curl -w 'a%output{}b' http://h/")
  assert_true(program.contains("  @stdio.stdout.write(\"ab\")\n"))
}
