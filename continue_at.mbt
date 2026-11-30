///|
/// `-C N` and `-C -`: a number of bytes, or `-` for the size of the output
/// file when the program runs.
fn Settings::apply_continue_at(self : Settings, option : Occurrence) -> Unit {
  guard self.text(option) is Some(text) else { return }
  if text == "-" {
    self.continue_at = Some((FileEnd, option.location))
    return
  }
  if text == "" || text.length() > 18 || !text.iter().all(is_digit) {
    self.fail_at(
      option, "unsupported-value", "-C takes a number of bytes, or - for the size of the output file",
    )
    return
  }
  let bytes = text
    .iter()
    .fold(init=0L, (n, c) => n * 10 + (c.to_int() - '0').to_int64())
  self.continue_at = Some((From(bytes), option.location))
}

///|
/// Checks `-C` against the other options. curl refuses it with `-r`,
/// `--remove-on-error`, `--no-clobber`, `-d` and `-F`; uploads, `-I`,
/// retries, `-z` and `--max-filesize` change what it does in ways that
/// programs do not follow. `-C 0` is no resume at all.
fn Settings::build_continue_at(
  self : Settings,
  body : Body?,
  output_file : String?,
) -> ContinueAt? {
  guard self.continue_at is Some((continue_at, location)) else { return None }
  let refused = (other : String) => {
    self.report.error(
      "conflicting-options",
      "curl refuses -C together with \{other}",
      location~,
    )
    None
  }
  let unsupported = (message : String) => {
    self.report.error("unsupported-option", message, location~)
    None
  }
  if self.range is Some(_) {
    return refused("-r")
  }
  if self.remove_on_error is Some(_) {
    return refused("--remove-on-error")
  }
  if self.no_clobber is Some(_) {
    return refused("--no-clobber")
  }
  match body {
    Some(Data(_)) => return refused("data")
    Some(Multipart(_)) => return refused("-F")
    Some(Upload(_)) =>
      return unsupported(
        "-C with -T, which resumes an upload, is not supported",
      )
    None => ()
  }
  if self.head is Some(_) {
    return unsupported("-C with -I is not supported")
  }
  if self.retry_count is Some(_) {
    return unsupported(
      "-C with --retry is not supported, since curl resumes from what it has written",
    )
  }
  if self.time_cond is Some(_) {
    return unsupported("-C with -z is not supported")
  }
  if self.max_filesize is Some(_) {
    return unsupported("-C with --max-filesize is not supported")
  }
  match (continue_at, output_file) {
    (FileEnd, None) =>
      unsupported("-C - needs a file from -o or -O, whose size it takes")
    (From(0), _) => {
      self.report.add(
        Note,
        "no-effect",
        "-C 0 makes curl send the whole file, as without it",
        location~,
      )
      None
    }
    _ => Some(continue_at)
  }
}

///|
/// The offset to resume from, as an expression of the program.
fn Emitter::resume_offset(self : Emitter) -> String {
  match self.plan.continue_at {
    Some(From(bytes)) => "\{bytes}L"
    _ => "resume_from.val"
  }
}

///|
/// The statements that ask for the rest of the file with a Range field.
fn Emitter::continue_at_header(
  self : Emitter,
  indent : String,
) -> Array[String] {
  match self.plan.continue_at {
    None => []
    Some(From(bytes)) => ["\{indent}headers[\"Range\"] = \"bytes=\{bytes}-\""]
    Some(FileEnd) =>
      [
        "\{indent}if resume_from.val > 0 {",
        "\{indent}  headers[\"Range\"] = \"bytes=\\{resume_from.val}-\"",
        "\{indent}}",
      ]
  }
}

///|
/// The statements at the start of `main`: with `-C -`, the size of the
/// file, and as curl, the file is made for appending before the request.
fn Emitter::continue_at_start(self : Emitter) -> Array[String] {
  guard self.plan.continue_at is Some(continue_at) else { return [] }
  guard self.plan.output_file is Some(path) else { return [] }
  self.import_package("moonbitlang/async/fs")
  let path = "\"\{escape_text(path)}\""
  let out = []
  if continue_at is FileEnd {
    out.push("  resume_from.val = @fs.file_size(\{path}) catch { _ => 0 }")
  }
  out.push("  if \{self.resume_offset()} > 0 {")
  if self.plan.create_dirs &&
    parent_directory(self.plan.output_file.unwrap()) is Some(directory) {
    out.push(
      "    @fs.mkdir(\"\{escape_text(directory)}\", recursive=true, allow_exist=true)",
    )
  }
  out.append([
    "    @fs.write_file(\{path}, b\"\", create_mode=OpenOrCreate, append=true)",
    "  }",
  ])
  out
}

///|
/// The statements that write the body after `-C`, as curl does: they
/// append the rest of the file, take a 416 as a file that is complete,
/// and fail if the server sent something else, unless the response is as
/// long as the part that is there.
fn Emitter::continue_at_output(self : Emitter) -> Array[String] {
  let write = match self.plan.output_file {
    None => {
      self.import_package("moonbitlang/async/stdio")
      "@stdio.stdout.write(body)"
    }
    Some(path) => {
      self.import_package("moonbitlang/async/fs")
      "@fs.write_file(\"\{escape_text(path)}\", body, create_mode=OpenOrCreate, append=true)"
    }
  }
  let plain = self.output_statements("    ")
  [
    "  let offset = \{self.resume_offset()}",
    "  if offset == 0 {",
    ..plain,
    "  } else if response.code != 416 {",
    "    match resumed_part(response, offset) {",
    "      Some(true) => \{write}",
    "      Some(false) => ()",
    "      None => fail(\"HTTP server does not seem to support byte ranges. Cannot resume.\")",
    "    }",
    "  }",
  ]
}

///|
/// Whether the response to a request with `-C` and the code that checks
/// it fail as curl would.
fn Emitter::fails_condition(self : Emitter) -> String {
  if self.plan.continue_at is Some(_) {
    // curl takes a 416 as a file that is complete.
    "response.code >= 400 && !(\{self.resume_offset()} > 0 && response.code == 416)"
  } else {
    "response.code >= 400"
  }
}

///|
/// How a program checks the response to a request for the rest of a file.
let continue_at_code : String =
  #|///|
  #|/// The number at the start of `chars`, as curl reads one.
  #|fn number_at(chars : ArrayView[Char]) -> Int64 {
  #|  let mut number = 0L
  #|  for c in chars {
  #|    guard c is ('0'..<='9') else { break }
  #|    number = number * 10 + (c.to_int() - '0'.to_int()).to_int64()
  #|  }
  #|  number
  #|}
  #|
  #|///|
  #|/// Whether the body of `response` is to be appended, as curl decides
  #|/// after asking for the bytes from `offset` on: `Some(true)` for the part
  #|/// that was asked for, or for all of it after a Content-Range without a
  #|/// number, `Some(false)` for a response as long as what is there, and
  #|/// `None` for anything else.
  #|fn resumed_part(response : @http.Response, offset : Int64) -> Bool? {
  #|  if response.headers.get("Content-Range") is Some(range) {
  #|    let chars = range.to_array()
  #|    let mut i = 0
  #|    while i < chars.length() && !(chars[i] is ('0'..<='9' | '*')) {
  #|      i = i + 1
  #|    }
  #|    if i < chars.length() && chars[i] != '*' {
  #|      if number_at(chars[i:]) == offset {
  #|        return Some(true)
  #|      }
  #|    } else if response.code < 300 {
  #|      return Some(true)
  #|    }
  #|  }
  #|  match response.headers.get("Content-Length") {
  #|    Some(size) if number_at(size.trim().to_owned().to_array()) == offset =>
  #|      Some(false)
  #|    _ => None
  #|  }
  #|}
  #|
