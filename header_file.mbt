///|
/// `-H @FILE`: the header fields of the file are read when the program runs.
fn Settings::apply_header_file(self : Settings, option : Occurrence) -> Unit {
  let path = option.value.drop_bytes(1)
  guard path.to_text() is Some(path) && !path.contains("\u0000") else {
    self.fail_at(
      option,
      "variable-not-supported",
      "the name of the header file must be known text",
      help="write the name out",
    )
    return
  }
  if path == "" {
    self.fail_at(
      option,
      "file-not-supported",
      "there is no name of a file after the @",
      help="name a file of header lines",
    )
    return
  }
  if path == "-" {
    self.fail_at(
      option,
      "file-not-supported",
      "reading header fields from the standard input is not supported",
      help="put them in a file and write -H @FILE",
    )
    return
  }
  self.header_files.push(path)
  self.report.add(
    Note,
    "header-file",
    "the program reads the header fields from the file when it runs, and fails for a field that the command sets too",
    location=option.value_location,
  )
}

///|
/// The names of fields, in lower case, that the command sets otherwise than
/// as curl does on its own and that a header file therefore must not have:
/// curl would send both.
fn Emitter::fixed_fields(
  self : Emitter,
  headers : Array[(Header, String)],
) -> Array[String] {
  let plan = self.plan
  let out : Array[String] = []
  let add = (name : String) => {
    let lower = name.to_lower()
    if !out.contains(lower) {
      out.push(lower)
    }
  }
  for entry in headers {
    let header = entry.0
    // curl leaves out what it adds on its own for a field of the file.
    let replaceable = header.implied &&
      (
        same_name(header.name, "Accept") ||
        (
          same_name(header.name, "Content-Type") &&
          !(plan.body is Some(Multipart(_)))
        )
      )
    if !replaceable {
      add(header.name)
    }
  }
  if plan.etag_compare is Some(_) {
    add("If-None-Match")
  }
  if plan.time_condition is Some({ field, .. }) {
    add(field)
  }
  if plan.compressed {
    add("Accept-Encoding")
  }
  if !plan.cookie_files.is_empty() {
    add("Cookie")
  }
  out
}

///|
/// The statement that adds the fields of the header files to `headers`.
fn Emitter::header_file_statements(
  self : Emitter,
  indent : String,
  headers : Array[(Header, String)],
  other_host : String,
) -> Array[String] {
  if self.plan.header_files.is_empty() {
    return []
  }
  let fixed = self
    .fixed_fields(headers)
    .map(name => "\"\{escape_text(name)}\"")
    .join(", ")
  [
    "\{indent}add_header_fields(headers, header_fields, [\{fixed}], \{other_host})",
  ]
}

///|
/// The statement that reads the header files, at the start of the request.
fn Emitter::header_fields_statement(self : Emitter) -> String? {
  let files = self.plan.header_files.map(path => {
    "header_file(\"\{escape_text(path)}\")"
  })
  match files {
    [] => None
    [file] => Some("  let header_fields = \{file}")
    _ =>
      Some(
        "  let header_fields = [\{files.map(file => ".." + file).join(", ")}]",
      )
  }
}

///|
/// How a program reads the files of `-H @FILE` and adds their fields.
let header_file_code : String =
  #|
  #|///|
  #|/// The header fields of a file of -H @FILE, as curl reads its lines: the
  #|/// name, and the value, or `None` for a field that curl leaves out and
  #|/// does not add on its own either.
  #|async fn header_file(path : String) -> Array[(String, String?)] {
  #|  let text = @fs.read_file(path).text()
  #|  let fields : Array[(String, String?)] = []
  #|  for line in text.split("\n") {
  #|    let trimmed = line.trim(chars=" \t")
  #|    // Like a config file, the file may have comments and empty lines.
  #|    if trimmed.is_empty() || trimmed.has_prefix("#") {
  #|      continue
  #|    }
  #|    if line.has_prefix(" ") || line.has_prefix("\t") {
  #|      fail("a line of \{path} starts with a blank")
  #|    }
  #|    for char in line {
  #|      if (char < ' ' && char != '\t') || char == '\u{7F}' {
  #|        fail("a line of \{path} has a control character, such as the CR of CR LF")
  #|      }
  #|    }
  #|    match line.find(":") {
  #|      Some(at) => {
  #|        let name = line[:at].to_owned()
  #|        guard is_field_name(name) else {
  #|          fail("\{name} in \{path} is not the name of a header field")
  #|        }
  #|        let value = line[at + 1:].trim(chars=" \t").to_owned()
  #|        fields.push((name, if value.is_empty() { None } else { Some(value) }))
  #|      }
  #|      // Name; sends the field with an empty value. curl skips other
  #|      // lines without a colon.
  #|      None =>
  #|        if line.strip_suffix(";") is Some(name) && !name.contains(";") {
  #|          guard is_field_name(name) else {
  #|            fail("\{name} in \{path} is not the name of a header field")
  #|          }
  #|          fields.push((name.to_owned(), Some("")))
  #|        }
  #|    }
  #|  }
  #|  fields
  #|}
  #|
  #|///|
  #|fn is_field_name(name : StringView) -> Bool {
  #|  !name.is_empty() &&
  #|  name
  #|  .iter()
  #|  .all(char => char is ('a'..='z' | 'A'..='Z' | '0'..='9' | '!' | '#' | '$' |
  #|    '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' | '`' | '|' | '~'))
  #|}
  #|
  #|///|
  #|/// Adds the fields of the header files to `headers`, where curl lets them
  #|/// replace or remove the fields that it adds on its own. Fails for fields
  #|/// that the command sets as well, which curl would send twice, and for
  #|/// fields that programs cannot send as curl does.
  #|fn add_header_fields(
  #|  headers : @http.Headers,
  #|  fields : Array[(String, String?)],
  #|  fixed : Array[String],
  #|  other_host : Bool,
  #|) -> Unit raise {
  #|  // The fields with a value so far; curl would send each of them.
  #|  let sent : Array[String] = []
  #|  for field in fields {
  #|    let (name, value) = field
  #|    let lower = name.to_lower()
  #|    if ["host", "connection", "content-length", "transfer-encoding", "upgrade", "te"].contains(
  #|        lower,
  #|      ) ||
  #|      (lower == "expect" && value is Some(_)) ||
  #|      (lower == "user-agent" && value is None) {
  #|      fail("\{name} from a header file is not supported")
  #|    }
  #|    if fixed.contains(lower) {
  #|      fail("\{name} from a header file is set by the command too")
  #|    }
  #|    // A field without a value is not sent; it only keeps curl from
  #|    // adding a field of that name on its own.
  #|    guard value is Some(value) else {
  #|      if !sent.contains(lower) {
  #|        headers.remove(@http.CaseInsensitiveString(name))
  #|      }
  #|      continue
  #|    }
  #|    if sent.contains(lower) {
  #|      fail("\{name} occurs twice in the header files")
  #|    }
  #|    sent.push(lower)
  #|    // curl sends them only to the first host.
  #|    if other_host && (lower == "authorization" || lower == "cookie") {
  #|      continue
  #|    }
  #|    headers[@http.CaseInsensitiveString(name)] = value
  #|  }
  #|}
