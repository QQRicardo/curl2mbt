///|
/// The variables of `-w` that programs measure. They count milliseconds
/// where curl counts microseconds, so their times end in `000`.
let write_out_times : Array[String] = [
  "time_total", "time_starttransfer", "time_redirect", "speed_download",
]

///|
/// The variables of `-w` for parts of the connection that a program does
/// not see, since moonbitlang/async connects inside one call.
let write_out_unmeasured : Array[String] = [
  "time_namelookup", "time_connect", "time_appconnect", "time_pretransfer", "time_posttransfer",
  "time_queue", "speed_upload", "size_upload",
]

///|
/// The fields of `Timing` that the program reads for what `-w` writes:
/// when the request started, when the last request of the redirects
/// started, and when its response came.
fn Emitter::timing_fields(self : Emitter) -> Array[String] {
  guard self.plan.write_out is Some(text) && parse_write_out(text) is Ok(parts) else {
    return []
  }
  let writes = (name : String) => {
    parts.iter().any(part => part is Variable(found) && found == name)
  }
  if !write_out_times.iter().any(writes) {
    return []
  }
  let fields = ["started"]
  if self.plan.follow_redirects &&
    (writes("time_redirect") || writes("speed_download")) {
    fields.push("final_start")
  }
  if writes("time_starttransfer") {
    fields.push("first_byte")
  }
  fields
}

///|
/// The code that keeps the times of the request, and writes them as curl
/// does.
fn Emitter::timing_code(self : Emitter) -> Array[String] {
  let fields = self.timing_fields()
  if fields.is_empty() {
    return []
  }
  self.import_package("moonbitlang/async")
  let lines = [
    "///|", "/// When parts of the request happened, in milliseconds, for -w.", "struct Timing {",
  ]
  for field in fields {
    lines.push("  mut \{field} : Int64")
  }
  let values = fields.map(field => "\{field}: 0").join(", ")
  lines.append(["}", "", "///|", "let timing : Timing = { \{values} }", ""])
  if self.writes_time() {
    lines.append([
      "///|", "/// Milliseconds as curl writes seconds, with six digits after the point.",
      "fn seconds(ms : Int64) -> String {", "  let ms = ms.max(0)", "  let fraction = (1000L + ms % 1000).to_string()",
      "  \"\\{ms / 1000}.\" + fraction[1:].to_owned() + \"000\"", "}", "",
    ])
  }
  if self.writes("speed_download") {
    lines.append([
      "///|", "/// Bytes per second, as curl counts them, for `size` bytes in `ms`.",
      "fn speed(size : Int, ms : Int64) -> Int64 {", "  size.to_int64() * 1000 / ms.max(1)",
      "}", "",
    ])
  }
  lines
}

///|
/// Whether `-w` writes one of the times, which `seconds` writes.
fn Emitter::writes_time(self : Emitter) -> Bool {
  write_out_times
  .iter()
  .any(name => name != "speed_download" && self.writes(name))
}

///|
/// The statements at the start of `send_request`, which a retry runs
/// again, as curl starts its clock again for each attempt.
fn Emitter::timing_start(self : Emitter) -> Array[String] {
  let fields = self.timing_fields()
  if fields.is_empty() {
    return []
  }
  let out = ["  timing.started = @async.now()"]
  if fields.contains("final_start") {
    out.push("  timing.final_start = timing.started")
  }
  out
}

///|
/// The statements at the start of each request after a redirect.
fn Emitter::timing_redirect(self : Emitter) -> Array[String] {
  if self.timing_fields().contains("final_start") {
    [
      "    if redirects > 0 {", "      timing.final_start = @async.now()", "    }",
    ]
  } else {
    []
  }
}

///|
/// The statement after the response has come.
fn Emitter::timing_response(self : Emitter, indent : String) -> Array[String] {
  if self.timing_fields().contains("first_byte") {
    ["\{indent}timing.first_byte = @async.now()"]
  } else {
    []
  }
}

///|
/// What `-w` writes for a variable of `write_out_times`, as an expression
/// with what it needs in `lets`. `body_written` is false where `-f` keeps
/// the body from being written, and curl counts no bytes then.
fn Emitter::time_expression(
  self : Emitter,
  name : String,
  lets : Map[String, String],
  body_written~ : Bool,
) -> String {
  let redirects = self.timing_fields().contains("final_start")
  let final_start = if redirects {
    "timing.final_start"
  } else {
    "timing.started"
  }
  let value = match name {
    "time_total" => "seconds(@async.now() - timing.started)"
    "time_starttransfer" => "seconds(timing.first_byte - timing.started)"
    "time_redirect" if redirects =>
      "seconds(timing.final_start - timing.started)"
    "time_redirect" => return "0.000000"
    _ if body_written =>
      "speed(body.binary().length(), @async.now() - \{final_start})"
    _ => return "0"
  }
  lets[name] = value
  "\\{\{name}}"
}
