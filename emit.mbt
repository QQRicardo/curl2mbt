///|
/// The library that the emitted program makes the request with.
#derive(Eq, Debug)
pub(all) enum Target {
  /// `moonbitlang/async/http` of moonbitlang/async 0.22, on native and wasm.
  Async
}

///|
/// What becomes of passwords, tokens and cookies that the command holds.
#derive(Eq, Debug)
pub(all) enum Secrets {
  /// The emitted program reads them from environment variables.
  FromEnv
  /// They are written into the emitted program.
  Inline
}

///|
/// A MoonBit program that makes a request.
#derive(Eq, Debug)
pub struct Emitted {
  /// The source of a main package.
  code : String
  /// The packages the source uses, to be imported in its `moon.pkg`.
  imports : Array[String]
  /// The environment variables the program reads, in order.
  environment : Array[String]
  /// Warnings and notes about the program.
  diagnostics : Array[Diagnostic]
}

///|
/// The library of the target cannot make the request. Holds every reason.
#derive(Debug)
pub suberror EmitError {
  EmitError(Array[Diagnostic])
}

///|
/// Writes the program for one plan.
priv struct Emitter {
  plan : RequestPlan
  report : Report
  /// The environment variables in use, with the name of the variable of the
  /// program that holds each.
  environment : Map[String, String]
  imports : Map[String, Unit]
  /// The functions of `helper_code` in use.
  helpers : Map[String, Unit]
  /// The password of the URL that goes with a .netrc file, which may come
  /// from the environment.
  mut netrc_password : Value?
}

///|
/// Field names whose values are kept out of programs, in lower case.
let secret_fields : Array[String] = [
  "authorization", "proxy-authorization", "cookie", "x-api-key", "api-key", "apikey",
  "x-auth-token", "x-access-token", "x-csrf-token", "x-xsrf-token", "private-token",
  "x-goog-api-key", "x-amz-security-token",
]

///|
/// Query parameters that tend to hold secrets, in lower case.
let secret_parameters : Array[String] = [
  "access_token", "api_key", "apikey", "api-key", "auth", "client_secret", "key",
  "password", "secret", "sig", "signature", "token", "x-amz-signature",
]

///|
fn Emitter::reject(
  self : Emitter,
  code : String,
  message : String,
  help? : String,
) -> Unit {
  self.report.error(code, message, help?)
}

///|
fn Emitter::import_package(self : Emitter, name : String) -> Unit {
  self.imports[name] = ()
}

///|
/// The variable of the program that holds the environment variable `name`.
fn Emitter::variable(self : Emitter, name : String) -> String {
  if self.environment.get(name) is Some(variable) {
    return variable
  }
  let base = "env_\{name.to_lower()}"
  let mut variable = base
  let mut number = 2
  while self.environment.values().any(used => used == variable) {
    variable = "\{base}_\{number}"
    number += 1
  }
  self.environment[name] = variable
  variable
}

///|
/// An environment variable for a secret that is not one of the command.
fn Emitter::fresh_environment(self : Emitter, base : String) -> String {
  let used = self.plan_environment()
  let mut name = base
  let mut number = 2
  while used.contains(name) || self.environment.contains(name) {
    name = "\{base}_\{number}"
    number += 1
  }
  name
}

///|
/// The environment variables the command refers to.
fn Emitter::plan_environment(self : Emitter) -> Array[String] {
  let names : Array[String] = []
  for header in self.plan.headers {
    names.append(header.value.env_names())
  }
  match self.plan.auth {
    Some(Basic(value) | Bearer(value)) => names.append(value.env_names())
    None => ()
  }
  match self.plan.body {
    Some(Data(value)) => names.append(value.env_names())
    Some(Multipart(parts)) =>
      for part in parts {
        names.append(part.content.env_names())
      }
    Some(Upload(_)) | None => ()
  }
  names
}

///|
/// The contents of a string literal for `text`, without the quotes.
fn escape_text(text : String) -> String {
  let buf = StringBuilder()
  for char in text {
    match char {
      '\\' => buf.write_string("\\\\")
      '"' => buf.write_string("\\\"")
      '\n' => buf.write_string("\\n")
      '\r' => buf.write_string("\\r")
      '\t' => buf.write_string("\\t")
      _ =>
        if is_plain(char) {
          buf.write_char(char)
        } else {
          buf.write_string("\\u{\{hex(char.to_int())}}")
        }
    }
  }
  buf.to_string()
}

///|
/// Whether `char` shows as itself in source code: no control or format
/// characters, and nothing that changes the direction of text.
fn is_plain(char : Char) -> Bool {
  let code = char.to_int()
  !(code < 0x20 ||
  code is (0x7F..<=0x9F) ||
  code is (0xAD | 0x61C | 0xFEFF) ||
  code is (0x200B..<=0x200F) ||
  code is (0x2028..<=0x202E) ||
  code is (0x2060..<=0x206F) ||
  code is (0xE000..<=0xF8FF) ||
  code is (0xFFF0..<=0xFFFB) ||
  code >= 0xE0000)
}

///|
fn hex(value : Int32) -> String {
  let digits = "0123456789abcdef"
  let out : Array[Char] = []
  for rest = value; rest > 0 || out.is_empty(); rest = rest / 16 {
    out.push(digits[rest % 16].unsafe_to_char())
  }
  out.rev_in_place()
  String::from_array(out)
}

///|
/// An expression of type String for `value`, or `None` if a part of it is
/// not text, or a file.
fn Emitter::string_expression(self : Emitter, value : Value) -> String? {
  let buf = StringBuilder()
  buf.write_char('"')
  for piece in value.pieces {
    match piece {
      Literal(_) => {
        guard Value::from_pieces([piece]).to_text() is Some(text) else {
          return None
        }
        buf.write_string(escape_text(text))
      }
      Env(name) => buf.write_string("\\{\{self.variable(name)}}")
      File(_) => return None
    }
  }
  buf.write_char('"')
  Some(buf.to_string())
}

///|
/// An expression of type Bytes for `bytes`.
fn bytes_expression(bytes : Bytes) -> String {
  let buf = StringBuilder()
  buf.write_string("b\"")
  for byte in bytes {
    match byte {
      b'\\' => buf.write_string("\\\\")
      b'"' => buf.write_string("\\\"")
      b'\n' => buf.write_string("\\n")
      _ =>
        if byte >= 0x20 && byte < 0x7F {
          buf.write_char(byte.to_char())
        } else {
          let digits = hex(byte.to_int())
          buf.write_string("\\x\{if byte < 0x10 { "0" } else { "" }}\{digits}")
        }
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// Whether `text` reads better as lines of `#|`.
fn fits_raw_lines(text : String) -> Bool {
  (text.contains("\"") || text.contains("\n") || text.contains("\\")) &&
  text.iter().all(char => char == '\n' || is_plain(char))
}

///|
/// The statements that define `body`, the bytes of the request body.
fn Emitter::body_statements(
  self : Emitter,
  value : Value,
  out : Array[String],
) -> Unit {
  if value.to_text() is Some(text) && fits_raw_lines(text) {
    self.import_package("moonbitlang/core/encoding/utf8")
    out.push("  let text =")
    for line in text.split("\n") {
      out.push("    #|\{line}")
    }
    out.push("  let body = @utf8.encode(text)")
  } else {
    out.push("  let body = \{self.bytes_value(value)}")
  }
}

///|
/// An expression of type Bytes for `value`.
fn Emitter::bytes_value(self : Emitter, value : Value) -> String {
  if value.to_bytes() is Some(bytes) &&
    (value.to_text() is None || bytes.iter().all(byte => byte < 0x80)) {
    return bytes_expression(bytes)
  }
  if !value.has_file() && self.string_expression(value) is Some(text) {
    self.import_package("moonbitlang/core/encoding/utf8")
    return "@utf8.encode(\{text})"
  }
  let parts = value.pieces.map(piece => {
    match piece {
      Literal(bytes) => bytes_expression(bytes)
      Env(name) => {
        self.import_package("moonbitlang/core/encoding/utf8")
        "@utf8.encode(\{self.variable(name)})"
      }
      File(path~, read~) => {
        let file = if path == "-" {
          self.import_package("moonbitlang/async/stdio")
          "@stdio.stdin.read_all().binary()"
        } else {
          self.import_package("moonbitlang/async/fs")
          "@fs.read_file(\"\{escape_text(path)}\").binary()"
        }
        match read {
          Whole => file
          WithoutLineBreaks => {
            self.helpers["without_line_breaks"] = ()
            "without_line_breaks(\{file})"
          }
          FormEncoded(name) => {
            self.helpers["form_encoded"] = ()
            "form_encoded(\{bytes_expression(@utf8.encode(name))}, \{file})"
          }
        }
      }
    }
  })
  parts.join(" + ")
}

///|
/// The statements that define `boundary` and `body` for a form.
fn Emitter::form_statements(
  self : Emitter,
  parts : Array[Part],
  out : Array[String],
) -> Unit {
  self.helpers["form_data"] = ()
  self.import_package("moonbitlang/core/encoding/utf8")
  out.push("  let (boundary, body) = form_data([")
  for part in parts {
    out.push("    (")
    out.push("      \"\{escape_text(part.header_text())}\",")
    out.push("      \{self.bytes_value(part.content)},")
    out.push("    ),")
  }
  out.push("  ])")
}

///|
/// Functions that programs use for files and forms.
let helper_code : Array[(String, String)] = [
  (
    "without_line_breaks",
    (
      #|///|
      #|/// What curl -d sends of a file.
      #|fn without_line_breaks(bytes : Bytes) -> Bytes {
      #|  let kept = bytes
      #|    .iter()
      #|    .filter(byte => byte != b'\n' && byte != b'\r' && byte != b'\x00')
      #|  Bytes::from_array(kept.collect())
      #|}
      #|
    ),
  ),
  (
    "form_encoded",
    (
      #|///|
      #|/// What curl --data-urlencode sends of a file.
      #|fn form_encoded(name : Bytes, bytes : Bytes) -> Bytes {
      #|  guard bytes.length() > 0 else { return b"" }
      #|  let out : Array[Byte] = name.to_array()
      #|  if name.length() > 0 {
      #|    out.push(b'=')
      #|  }
      #|  let digits = b"0123456789ABCDEF"
      #|  for byte in bytes {
      #|    match byte {
      #|      b'A'..<=b'Z' | b'a'..<=b'z' | b'0'..<=b'9' | b'-' | b'.' | b'_' | b'~' =>
      #|        out.push(byte)
      #|      b' ' => out.push(b'+')
      #|      _ => {
      #|        out.push(b'%')
      #|        out.push(digits[byte.to_int() / 16])
      #|        out.push(digits[byte.to_int() % 16])
      #|      }
      #|    }
      #|  }
      #|  Bytes::from_array(out)
      #|}
      #|
    ),
  ),
  (
    "form_data",
    (
      #|///|
      #|/// A multipart form of header fields and contents, and the boundary, which
      #|/// does not occur in any of them.
      #|fn form_data(parts : Array[(String, Bytes)]) -> (String, Bytes) {
      #|  let mut boundary = "------------------------form"
      #|  while parts
      #|        .iter()
      #|        .any(part => {
      #|          part.0.contains(boundary) ||
      #|          part.1.find(@utf8.encode(boundary)) is Some(_)
      #|        }) {
      #|    boundary = boundary + "0"
      #|  }
      #|  let mut body = b""
      #|  for part in parts {
      #|    body = body +
      #|      @utf8.encode("--\{boundary}\r\n\{part.0}\r\n\r\n") +
      #|      part.1 +
      #|      b"\r\n"
      #|  }
      #|  (boundary, body + @utf8.encode("--\{boundary}--\r\n"))
      #|}
      #|
    ),
  ),
]

///|
/// The value to use for a field or credential that holds a secret: one that
/// reads the variable `base` in place of literal text.
fn Emitter::lift(
  self : Emitter,
  value : Value,
  base : String,
  what : String,
) -> Value {
  if value.to_bytes() is None || value.is_empty() {
    return value
  }
  let name = self.fresh_environment(base)
  ignore(self.variable(name))
  self.report.add(
    Note,
    "secret-from-environment",
    "the program reads \{what} from the environment variable \{name}",
  )
  Value::from_pieces([Env(name)])
}

///|
/// The header field with its secret, if any, read from the environment.
fn Emitter::lift_header(self : Emitter, header : Header) -> Header {
  let lower = header.name.to_lower()
  if !secret_fields.contains(lower) {
    return header
  }
  let base = header.name
    .to_upper()
    .iter()
    .map(char => if is_alpha(char) || is_digit(char) { char } else { '_' })
    .collect()
  let base = String::from_array(base)
  let base = if is_digit(base.get_char(0).unwrap()) { "_\{base}" } else { base }
  // `Bearer TOKEN`: the scheme is no secret.
  if lower == "authorization" &&
    header.value.split_once(b' ') is Some((scheme, rest)) &&
    scheme.to_text() is Some(text) &&
    is_token(text) &&
    rest.to_bytes() is Some(_) {
    let name = match text.to_lower() {
      "bearer" => "BEARER_TOKEN"
      "basic" => "BASIC_CREDENTIALS"
      _ => "AUTHORIZATION_VALUE"
    }
    let rest = self.lift(rest, name, "what follows \{text} in Authorization")
    return { ..header, value: scheme.append(Value::literal(" ")).append(rest), }
  }
  { ..header, value: self.lift(header.value, base, header.name), }
}

///|
/// The name of the method in `@http.RequestMethod`.
fn async_method(name : String) -> String? {
  match name {
    "GET" => Some("Get")
    "HEAD" => Some("Head")
    "POST" => Some("Post")
    "PUT" => Some("Put")
    "DELETE" => Some("Delete")
    "OPTIONS" => Some("Options")
    "TRACE" => Some("Trace")
    "PATCH" => Some("Patch")
    _ => None
  }
}

///|
/// The header fields of the program, after checking that the library sends
/// them as they are.
fn Emitter::checked_headers(self : Emitter) -> Array[Header] {
  let out : Array[Header] = []
  let seen : Map[String, Unit] = Map([])
  for header in self.plan.headers {
    let lower = header.name.to_lower()
    if seen.contains(lower) {
      self.reject(
        "duplicate-header",
        "moonbitlang/async sends a field only once, and \{header.name} occurs twice",
        help="join the values with a comma if the field is a list",
      )
      continue
    }
    seen[lower] = ()
    match lower {
      "host" => {
        self.reject(
          "unsupported-header", "moonbitlang/async always takes Host from the URL",
        )
        continue
      }
      "te" if header.value.to_text() != Some("trailers") =>
        self.reject(
          "unsupported-header", "moonbitlang/async does not decode transfer codings, so TE is not supported",
        )
      "upgrade" =>
        self.reject(
          "unsupported-header", "a request that changes the protocol is not supported",
        )
      "accept-encoding" if self.plan.compressed => {
        self.report.add(
          Warning,
          "accept-encoding",
          "moonbitlang/async chooses Accept-Encoding itself when it decompresses, so that of the command is left out",
        )
        continue
      }
      _ => ()
    }
    out.push(header)
  }
  if self.plan.compressed {
    self.report.add(
      Note,
      "compressed",
      "the program offers gzip only, and decompresses it",
    )
  } else if seen.contains("range") && !seen.contains("accept-encoding") {
    // The library would ask for compressed data, whose ranges are others.
    out.push({
      name: "Accept-Encoding",
      value: Value::literal("identity"),
      implied: true,
    })
  }
  out
}

///|
/// The parts of the target program that depend on the options.
fn Emitter::check_plan(self : Emitter) -> Unit {
  let plan = self.plan
  if async_method(plan.http_method) is None {
    self.reject(
      "unsupported-method",
      "moonbitlang/async does not send the method of this request",
      help="it sends GET, HEAD, POST, PUT, DELETE, OPTIONS, TRACE and PATCH, in upper case",
    )
  }
  if plan.url.host.has_prefix("[") {
    self.reject(
      "unsupported-host", "moonbitlang/async does not connect to an IPv6 address in a URL",
    )
  }
  if plan.omit_user_agent {
    self.reject(
      "unsupported-header",
      "moonbitlang/async always sends a User-Agent",
      help="set one with -A",
    )
  }
  if plan.follow_redirects && plan.cookie_engine {
    self.reject(
      "unsupported-redirects",
      "with -b and -L, curl sends back the cookies of redirects, which is not supported",
      help="use -H \"Cookie: ...\" instead of -b",
    )
  }
  if plan.url.query is Some(query) {
    for part in query.split("&") {
      let name = match part.find("=") {
        Some(at) => part[:at].to_owned().to_lower()
        None => ""
      }
      if secret_parameters.contains(name) {
        self.report.add(
          Warning,
          "secret-in-url",
          "the query parameter \{name} may be a secret, and the program holds the whole URL",
        )
      }
    }
  }
}

///|
/// What generated programs do to follow redirects, as curl does.
let redirect_code : String =
  #|///|
  #|/// The origin and path that `location` means in an answer to a request for
  #|/// `path` at `origin`. Fails for anything unusual.
  #|fn redirect_target(
  #|  origin : String,
  #|  path : String,
  #|  location : String,
  #|) -> (String, String) raise {
  #|  guard location
  #|    .iter()
  #|    .all(char => char > ' ' && char < '\u{7F}' && char != '\\') else {
  #|    fail("the redirect has a character that is not supported")
  #|  }
  #|  let location = match location.find("#") {
  #|    Some(at) => location[:at].to_owned()
  #|    None => location
  #|  }
  #|  let location = if location.has_prefix("//") {
  #|    origin[:origin.find("://").unwrap() + 1].to_owned() + location
  #|  } else {
  #|    location
  #|  }
  #|  let base = match path.find("?") {
  #|    Some(at) => path[:at].to_owned()
  #|    None => path
  #|  }
  #|  let (origin, target) = if location.has_prefix("http://") ||
  #|    location.has_prefix("https://") {
  #|    let start = location.find("://").unwrap() + 3
  #|    let rest = location[start:]
  #|    let end = rest.find_by(char => char is ('/' | '?')).unwrap_or(rest.length())
  #|    let host = rest[:end].to_owned()
  #|    guard host != "" &&
  #|      host
  #|      .iter()
  #|      .all(char => {
  #|        char is ('a'..<='z' | 'A'..<='Z' | '0'..<='9' | '.' | '-' | '_' | ':')
  #|      }) else {
  #|      fail("the redirect has a host that is not supported")
  #|    }
  #|    let target = rest[end:].to_owned()
  #|    (
  #|      location[:start].to_owned() + host,
  #|      if target.has_prefix("/") {
  #|        target
  #|      } else {
  #|        "/" + target
  #|      },
  #|    )
  #|  } else if location
  #|    .split("/")
  #|    .head()
  #|    .unwrap_or("")
  #|    .split("?")
  #|    .head()
  #|    .unwrap_or("")
  #|    .contains(":") {
  #|    fail("the redirect leads to a protocol that is not supported")
  #|  } else if location.has_prefix("/") {
  #|    (origin, location)
  #|  } else if location == "" || location.has_prefix("?") {
  #|    (origin, base + location)
  #|  } else {
  #|    (origin, base[:base.rev_find("/").unwrap() + 1].to_owned() + location)
  #|  }
  #|  let (target, query) = match target.find("?") {
  #|    Some(at) if at + 1 < target.length() =>
  #|      (target[:at].to_owned(), target[at:].to_owned())
  #|    Some(at) => (target[:at].to_owned(), "")
  #|    None => (target, "")
  #|  }
  #|  let segments : Array[String] = []
  #|  let parts = target[1:].split("/").collect()
  #|  for i, part in parts {
  #|    match part.to_owned().to_lower().replace_all(old="%2e", new=".") {
  #|      "." => if i + 1 == parts.length() { segments.push("") }
  #|      ".." => {
  #|        ignore(segments.pop())
  #|        if i + 1 == parts.length() {
  #|          segments.push("")
  #|        }
  #|      }
  #|      _ => segments.push(part.to_owned())
  #|    }
  #|  }
  #|  (origin, "/" + segments.join("/") + query)
  #|}
  #|

///|
/// Adds lines that put `entries`, pairs of expressions, into a map.
fn push_map(
  out : Array[String],
  indent : String,
  open : String,
  entries : Array[(String, String)],
) -> Unit {
  out.push("\{indent}\{open}{")
  for entry in entries {
    out.push("\{indent}  \{entry.0}: \{entry.1},")
  }
}

///|
/// The statements that make `client`, through `proxy` if there is one,
/// within the time that `--connect-timeout` gives.
fn Emitter::connect_statements(
  self : Emitter,
  indent : String,
  origin : String,
  trust : String,
  proxy : String?,
) -> Array[String] {
  let through = if proxy is Some(_) { ", proxy~" } else { "" }
  let client = "@http.Client(\{origin}\{trust}\{through})"
  match (self.plan.connect_timeout_ms, proxy) {
    (None, None) => ["\{indent}let client = \{client}"]
    (None, Some(proxy)) =>
      ["\{indent}let proxy = \{proxy}", "\{indent}let client = \{client}"]
    // curl counts the CONNECT of a proxy and the TLS handshake in.
    (Some(ms), None) => {
      self.import_package("moonbitlang/async")
      ["\{indent}let client = @async.with_timeout(\{ms}, () => \{client})"]
    }
    (Some(ms), Some(proxy)) => {
      self.import_package("moonbitlang/async")
      [
        "\{indent}let client = @async.with_timeout(\{ms}, () => {",
        "\{indent}  let proxy = \{proxy}",
        "\{indent}  \{client}",
        "\{indent}})",
      ]
    }
  }
}

///|
/// The statements that make the request and define `response` and `data`.
fn Emitter::request_statements(
  self : Emitter,
  headers : Array[(Header, String)],
  has_body : Bool,
  proxy~ : String?,
) -> Array[String] {
  let plan = self.plan
  let out : Array[String] = []
  let verb = async_method(plan.http_method).unwrap_or("Get")
  let trust = if plan.insecure &&
    (plan.follow_redirects || plan.url.scheme == "https") {
    ", trust=NoVerification"
  } else {
    ""
  }
  let origin = "\{plan.url.scheme}://\{plan.url.authority()}"
  let quoted = text => "\"\{escape_text(text)}\""
  if !plan.follow_redirects {
    out.append(self.connect_statements("  ", quoted(origin), trust, proxy))
    out.push("  defer client.close()")
    let entries = headers.map(entry => (quoted(entry.0.name), entry.1))
    if has_body {
      entries.push(("\"Content-Length\"", "body.length().to_string()"))
    }
    let target = quoted(plan.request_target.unwrap_or(plan.url.target()))
    let optional = self.etag_header("  ") +
      self.file_time_header("  ") +
      self.cookie_file_statements("  ") +
      self.netrc_statements("  ", self.netrc_host()) +
      self.continue_at_header("  ") +
      self.header_file_statements("  ", headers, "false")
    if !optional.is_empty() {
      push_map(out, "  ", "let headers : @http.Headers = ", entries)
      out.push("  }")
      out.append(optional)
      out.push("  client.request(\{verb}, \{target}, extra_headers=headers)")
    } else {
      push_map(
        out,
        "  ",
        "client.request(\{verb}, \{target}, extra_headers=",
        entries,
      )
      out.push("  })")
    }
    if has_body {
      out.push("  client.write(body)")
    }
    out.push("  let response = client.end_request()")
    out.append(self.timing_response("  "))
    out.append(self.etag_saved("  "))
    out.push("  (response, client.read_all())")
    return out
  }
  // 301 to 303 make curl drop the body. The method becomes GET unless -X
  // sets it.
  out.push("  let first = \{quoted(origin)}")
  out.push("  let mut origin = first")
  out.push("  let mut path = \{quoted(plan.url.target())}")
  if has_body {
    let keyword = if self.drops_body().is_empty() { "let" } else { "let mut" }
    out.push("  \{keyword} with_body = true")
  }
  if plan.auto_referer {
    let first_referer = match
      headers.search_by(entry => same_name(entry.0.name, "Referer")) {
      Some(at) => headers[at].1
      None => "\"\""
    }
    out.push("  let mut referer = \{first_referer}")
  }
  out.push("  for redirects = 0; ; redirects = redirects + 1 {")
  out.append(self.timing_redirect())
  out.append(self.connect_statements("    ", "origin", trust, proxy))
  out.push("    defer client.close()")
  // --location-trusted sends them to every host.
  fn is_credential(header : Header) -> Bool {
    !plan.location_trusted &&
    ["authorization", "cookie"].contains(header.name.to_lower())
  }

  // curl adds this one because of the body, so it goes with the body.
  fn goes_with_body(header : Header) -> Bool {
    has_body &&
    header.implied &&
    same_name(header.name, "Content-Type") &&
    (
      plan.body is Some(Multipart(_)) ||
      header.value.to_text() == Some("application/x-www-form-urlencoded")
    )
  }

  // With ;auto the Referer changes with each redirect.
  fn is_auto_referer(header : Header) -> Bool {
    plan.auto_referer && same_name(header.name, "Referer")
  }

  let always = headers.filter(entry => {
    !is_credential(entry.0) &&
    !goes_with_body(entry.0) &&
    !is_auto_referer(entry.0)
  })
  push_map(
    out,
    "    ",
    "let headers : @http.Headers = ",
    always.map(entry => (quoted(entry.0.name), entry.1)),
  )
  out.push("    }")
  if plan.auto_referer {
    out.push("    if referer != \"\" {")
    out.push("      headers[\"Referer\"] = referer")
    out.push("    }")
  }
  out.append(self.etag_header("    "))
  out.append(self.file_time_header("    "))
  let credentials = headers.filter(entry => is_credential(entry.0))
  if !credentials.is_empty() {
    out.push("    // Credentials are for the first host only.")
    out.push("    if origin == first {")
    for entry in credentials {
      out.push("      headers[\{quoted(entry.0.name)}] = \{entry.1}")
    }
    out.push("    }")
  }
  out.append(self.netrc_statements("    ", "origin_host(origin)"))
  out.append(self.continue_at_header("    "))
  if has_body {
    out.push("    if with_body {")
    for entry in headers {
      if goes_with_body(entry.0) {
        out.push("      headers[\{quoted(entry.0.name)}] = \{entry.1}")
      }
    }
    out.push("      headers[\"Content-Length\"] = body.length().to_string()")
    out.push("    }")
  }
  let other_host = if plan.location_trusted {
    "false"
  } else {
    "origin != first"
  }
  out.append(self.header_file_statements("    ", headers, other_host))
  let changes = has_body && !plan.explicit_method && verb != "Get"
  // curl sends --request-target after every redirect.
  let target = match plan.request_target {
    Some(target) => quoted(target)
    None => "path"
  }
  let method_expression = if changes {
    "if with_body { \{verb} } else { Get }"
  } else {
    verb
  }
  if changes {
    out.push("    let meth : @http.RequestMethod = \{method_expression}")
    out.push("    client.request(meth, \{target}, extra_headers=headers)")
  } else {
    out.push("    client.request(\{verb}, \{target}, extra_headers=headers)")
  }
  if has_body {
    out.push("    if with_body {")
    out.push("      client.write(body)")
    out.push("    }")
  }
  out.push("    let response = client.end_request()")
  out.append(self.timing_response("    "))
  out.append(self.etag_saved("    "))
  out.push("    let location = match response.headers.get(\"Location\") {")
  out.push("      Some(location) if response.code is (300..<400) =>")
  out.push("        location.trim().to_owned()")
  out.push("      _ => \"\"")
  out.push("    }")
  let fields = self.transfer_fields()
  if fields.contains("url") {
    // curl writes the fragment of the redirect too.
    out.push("    if location.contains(\"#\") {")
    out.push(
      "      fail(\"a redirect with a fragment is not supported with %{url_effective}\")",
    )
    out.push("    }")
  }
  out.push("    if location == \"\" {")
  if !fields.is_empty() {
    let quoted_method = quoted(plan.http_method)
    let final_method = if changes {
      "if with_body { \{quoted_method} } else { \"GET\" }"
    } else {
      quoted_method
    }
    if fields.contains("redirects") {
      out.push("      transfer.redirects = redirects")
    }
    if fields.contains("url") {
      out.push("      transfer.url = origin + path")
    }
    if fields.contains("scheme") {
      out.push(
        "      transfer.scheme = if origin.has_prefix(\"https:\") { \"https\" } else { \"http\" }",
      )
    }
    if fields.contains("verb") {
      out.push("      transfer.verb = \{final_method}")
    }
  }
  out.push("      return (response, client.read_all())")
  out.push("    }")
  out.push("    if redirects == \{plan.max_redirects} {")
  out.push("      fail(\"more than \{plan.max_redirects} redirects\")")
  out.push("    }")
  let drops = self.drops_body()
  if !drops.is_empty() {
    let codes = drops.map(code => code.to_string()).join(" | ")
    out.push("    if response.code is (\{codes}) {")
    out.push("      with_body = false")
    out.push("    }")
  }
  out.push(
    "    let (next_origin, next_path) = redirect_target(origin, path, location)",
  )
  out.append(self.redirect_protocol_statements())
  if plan.auto_referer {
    out.push("    referer = origin + path")
  }
  out.push("    origin = next_origin")
  out.push("    path = next_path")
  out.push("  }")
  out
}

///|
fn Emitter::emit(self : Emitter, secrets : Secrets) -> Emitted raise EmitError {
  let plan = self.plan
  self.check_plan()
  let mut headers = self.checked_headers()
  let mut auth = plan.auth
  let mut proxy_user = plan.proxy.bind(proxy => proxy.user)
  self.netrc_password = plan.netrc
    .bind(netrc => netrc.password)
    .map(password => {
      let value = Value::literal(password)
      if secrets is FromEnv {
        self.lift(value, "NETRC_URL_PASSWORD", "the password of the URL")
      } else {
        value
      }
    })
  if secrets is FromEnv {
    proxy_user = proxy_user.map(value => {
      self.lift(
        value, "PROXY_AUTH", "the user name and password of the proxy, user:password,",
      )
    })
    headers = headers.map(header => self.lift_header(header))
    auth = match auth {
      Some(Basic(value)) =>
        Some(
          Basic(
            self.lift(
              value, "BASIC_AUTH", "the user name and password, user:password,",
            ),
          ),
        )
      Some(Bearer(value)) =>
        Some(Bearer(self.lift(value, "BEARER_TOKEN", "the bearer token")))
      None => None
    }
  }
  if self.report.has_errors() {
    raise EmitError(self.report.sorted())
  }
  // Header values are text, which the plan makes sure of.
  let fields : Array[(Header, String)] = []
  match auth {
    Some(Bearer(value)) => {
      let value = Value::literal("Bearer ").append(value)
      let header = Header::{ name: "Authorization", value, implied: false, }
      fields.push((header, self.string_expression(value).unwrap_or("\"\"")))
    }
    Some(Basic(value)) => {
      self.import_package("moonbitlang/core/encoding/base64")
      let header = Header::{ name: "Authorization", value, implied: false, }
      let bytes = self.bytes_value(value)
      fields.push((header, "\"Basic \" + @base64.encode(\{bytes})"))
    }
    None => ()
  }
  for header in headers {
    fields.push(
      (header, self.string_expression(header.value).unwrap_or("\"\"")),
    )
  }
  // curl sends the field of -z with every request, also after redirects.
  if plan.time_condition is Some({ field, time: At(time), }) {
    let date = http_date(time)
    let header = Header::{
      name: field,
      value: Value::literal(date),
      implied: true,
    }
    fields.push((header, "\"\{date}\""))
  }
  let body_lines : Array[String] = []
  match plan.body {
    Some(Data(value)) => self.body_statements(value, body_lines)
    Some(Upload(path)) =>
      body_lines.push(
        "  let body = \{self.bytes_value(Value::from_pieces([File(path~, read=Whole)]))}",
      )
    Some(Multipart(parts)) => {
      self.form_statements(parts, body_lines)
      let header = Header::{
        name: "Content-Type",
        value: Value::literal("multipart/form-data"),
        implied: true,
      }
      fields.push((header, "\"multipart/form-data; boundary=\\{boundary}\""))
    }
    None => ()
  }
  let proxy = match plan.proxy {
    Some(proxy) => {
      let entries = []
      if proxy_user is Some(user) {
        self.import_package("moonbitlang/core/encoding/base64")
        entries.push(
          "\"Proxy-Authorization\": \"Basic \" + @base64.encode(\{self.bytes_value(user)})",
        )
      }
      // curl sends its User-Agent to the proxy too.
      for field in fields {
        if same_name(field.0.name, "User-Agent") {
          entries.push("\"User-Agent\": \{field.1}")
        }
      }
      let headers = if entries.is_empty() {
        ""
      } else {
        ", headers={ \{entries.join(", ")} }"
      }
      Some("@http.Client(\"\{escape_text(proxy.to_string())}\"\{headers})")
    }
    None => None
  }
  let request_lines = self.request_statements(
    fields,
    plan.body is Some(_),
    proxy~,
  )
  // Now all environment variables are known.
  let lines : Array[String] = []
  if !self.environment.is_empty() {
    self.import_package("moonbitlang/core/env")
    lines.append([
      "///|", "/// The value of the environment variable `name`.", "fn env(name : String) -> String raise {",
      "  match @env.get_env_var(name) {", "    Some(value) => value", "    None => fail(\"the environment variable \\{name} is not set\")",
      "  }", "}", "",
    ])
  }
  for entry in helper_code {
    if self.helpers.contains(entry.0) {
      lines.append(entry.1.split("\n").map(line => line.to_owned()).collect())
    }
  }
  if plan.follow_redirects || self.writes("redirect_url") {
    lines.append(
      redirect_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if !plan.follow_redirects && self.writes("redirect_url") {
    lines.append(
      redirect_url_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  lines.append(self.transfer_code())
  if plan.continue_at is Some(_) {
    lines.append(
      continue_at_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if plan.continue_at is Some(FileEnd) {
    lines.append([
      "///|", "/// The size of the output file before the request, for -C -.", "let resume_from : Ref[Int64] = { val: 0 }",
      "",
    ])
  }
  lines.append(self.timing_code())
  lines.append([
    "///|",
    "/// \{plan.http_method} \{plan.url.scheme}://\{plan.url.authority()}\{plan.url.path}",
    "async fn send_request() -> (@http.Response, &@io.Data) {",
  ])
  for name, variable in self.environment {
    lines.push("  let \{variable} = env(\"\{name}\")")
  }
  lines.append(self.timing_start())
  if plan.etag_compare is Some(path) {
    lines.push(
      "  let if_none_match = etag_to_compare(\"\{escape_text(path)}\")",
    )
  }
  if plan.time_condition is Some({ time: FileTime(path), .. }) {
    lines.push("  let condition_time = file_time(\"\{escape_text(path)}\")")
  }
  if self.header_fields_statement() is Some(statement) {
    lines.push(statement)
  }
  lines.append(body_lines)
  lines.append(request_lines)
  lines.push("}")
  if plan.etag_compare is Some(_) || plan.etag_save is Some(_) {
    self.import_package("moonbitlang/async/fs")
  }
  if plan.time_condition is Some(condition) {
    for code in [time_cond_code, condition_unmet_code] {
      lines.append(code.split("\n").map(line => line.to_owned()).collect())
    }
    if condition.time is FileTime(_) {
      self.import_package("moonbitlang/async/fs")
      lines.append(
        file_time_code.split("\n").map(line => line.to_owned()).collect(),
      )
    }
  }
  if plan.etag_compare is Some(_) {
    lines.append(
      etag_compare_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if self.needs_sink() {
    self.import_package("moonbitlang/async/fs")
    self.import_package("moonbitlang/async/stdio")
    lines.append(sink_code.split("\n").map(line => line.to_owned()).collect())
  }
  if !plan.cookie_files.is_empty() {
    self.import_package("moonbitlang/async/fs")
    self.import_package("moonbitlang/core/env")
    self.import_package("moonbitlang/core/encoding/utf8")
    lines.append(
      cookie_file_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if plan.netrc is Some(_) {
    self.import_package("moonbitlang/async/fs")
    self.import_package("moonbitlang/core/env")
    lines.append(netrc_code.split("\n").map(line => line.to_owned()).collect())
    if plan.follow_redirects {
      lines.append(
        origin_host_code.split("\n").map(line => line.to_owned()).collect(),
      )
    }
  }
  if !plan.header_files.is_empty() {
    self.import_package("moonbitlang/async/fs")
    lines.append(
      header_file_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if plan.etag_save is Some(_) {
    lines.append(
      etag_save_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if plan.max_filesize is Some(_) {
    lines.append(
      too_large_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  if plan.no_clobber {
    self.import_package("moonbitlang/async/fs")
    self.import_package("moonbitlang/async/os_error")
    lines.append(
      write_new_file_code.split("\n").map(line => line.to_owned()).collect(),
    )
  }
  let attempt = match plan.max_time_ms {
    Some(ms) => {
      self.import_package("moonbitlang/async")
      "@async.with_timeout(\{ms}, send_request)"
    }
    None => "send_request()"
  }
  match plan.retry {
    None =>
      lines.append(
        [
          "",
          "///|",
          "async fn main {",
          ..self.stderr_statements(),
          ..self.etag_save_statements(),
          ..self.continue_at_start(),
          "  let (response, body) = \{attempt}",
        ],
      )
    Some(retry) => {
      let call = self.retry_code(retry, attempt, lines)
      lines.append(
        [
          "",
          "///|",
          "async fn main {",
          ..self.stderr_statements(),
          ..self.etag_save_statements(),
          ..self.continue_at_start(),
          "  let (response, body) = \{call}",
        ],
      )
    }
  }
  let fails = self.fails_condition()
  let check = [
    "  if \{fails} {",
    "    fail(\"HTTP status \\{response.code}\")",
    "  }",
  ]
  if plan.fail_on_error && !plan.fail_with_body {
    // curl writes what -w asks for before it fails.
    lines.push("  if \{fails} {")
    lines.append(self.write_out_statements("    ", body_written=false))
    lines.append(["    fail(\"HTTP status \\{response.code}\")", "  }"])
  } else if !plan.fail_on_error && plan.max_filesize is None {
    lines.push("  ignore(response)")
  }
  if plan.max_filesize is Some(size) {
    // curl writes nothing of the body then, and what -w asks for.
    lines.push("  if too_large(response, body, \{size}L) {")
    lines.append(self.write_out_statements("    ", body_written=false))
    lines.append([
      "    fail(\"the response is larger than --max-filesize allows\")", "  }",
    ])
  }
  lines.append(self.time_cond_statements())
  let tail = []
  match (plan.time_condition, plan.output_file) {
    // curl writes no file then.
    (Some(_), Some(_)) => {
      tail.push("  if !unmet {")
      tail.append(self.output_statements("    "))
      tail.push("  }")
    }
    _ if plan.continue_at is Some(_) => tail.append(self.continue_at_output())
    _ => tail.append(self.output_statements("  "))
  }
  tail.append(self.write_out_statements("  ", body_written=true))
  if plan.fail_with_body {
    if plan.remove_on_error && plan.output_file is Some(path) {
      let written = if plan.no_clobber {
        "written"
      } else {
        "\"\{escape_text(path)}\""
      }
      tail.append([
        "  if response.code >= 400 {",
        "    // --remove-on-error",
        "    @fs.remove(\{written})",
        "    fail(\"HTTP status \\{response.code}\")",
        "  }",
      ])
    } else {
      tail.append(check)
    }
  }
  if plan.time_condition is Some(_) &&
    tail.iter().any(line => line.contains("response")) {
    lines.push(
      "  let response = if unmet { { ..response, code: 304 } } else { response }",
    )
  }
  lines.append(tail)
  lines.push("}")
  for name in ["moonbitlang/async/http", "moonbitlang/async/io"] {
    self.import_package(name)
  }
  let imports = self.imports.keys().collect()
  imports.sort()
  {
    code: lines.join("\n") + "\n",
    imports,
    environment: self.environment.keys().collect(),
    diagnostics: self.report.sorted(),
  }
}

///|
/// A MoonBit program that makes the request and writes the body of the
/// response to the standard output, as curl does.
pub fn RequestPlan::emit(
  self : RequestPlan,
  target~ : Target = Async,
  secrets~ : Secrets = FromEnv,
) -> Emitted raise EmitError {
  let emitter = Emitter::{
    plan: self,
    report: Report::{ found: [], },
    environment: Map([]),
    imports: Map([]),
    helpers: Map([]),
    netrc_password: None,
  }
  match target {
    Async => emitter.emit(secrets)
  }
}

///|
/// The statements that write `body` where the response goes.
fn Emitter::output_statements(self : Emitter, indent : String) -> Array[String] {
  match self.plan.output_file {
    None => {
      self.import_package("moonbitlang/async/stdio")
      ["\{indent}@stdio.stdout.write(body)"]
    }
    Some(path) => {
      self.import_package("moonbitlang/async/fs")
      let out = []
      if self.plan.create_dirs && parent_directory(path) is Some(directory) {
        out.push(
          "\{indent}@fs.mkdir(\"\{escape_text(directory)}\", recursive=true, allow_exist=true)",
        )
      }
      if self.plan.no_clobber {
        let keep = if (self.plan.remove_on_error && self.plan.fail_with_body) ||
          self.writes("filename_effective") {
          "let written = "
        } else {
          "ignore("
        }
        let close = if keep == "ignore(" { ")" } else { "" }
        out.push(
          "\{indent}\{keep}write_new_file(\"\{escape_text(path)}\", body)\{close}",
        )
      } else {
        out.push(
          "\{indent}@fs.write_file(\"\{escape_text(path)}\", body, create_mode=CreateOrTruncate)",
        )
      }
      out
    }
  }
}

///|
/// The code that sends the request again as `retry` asks, in
/// `send_with_retries`, and the call of it.
fn Emitter::retry_code(
  self : Emitter,
  retry : Retry,
  attempt : String,
  lines : Array[String],
) -> String {
  let plan = self.plan
  self.import_package("moonbitlang/async")
  let start = retry.max_time_ms is Some(_)
  if start {
    self.import_package("moonbitlang/core/env")
  }
  lines.append([
    "", "///|", "/// The retries that are left, and the pause before the next one.",
    "struct Retries {", "  mut left : Int32",
  ])
  // A pause from --retry-delay stays the same.
  lines.push(
    if retry.delay_ms is None {
      "  mut pause : Int32"
    } else {
      "  pause : Int32"
    },
  )
  if start {
    lines.push("  start : UInt64")
  }
  lines.append([
    "}", "", "///|", "/// The pause before the next retry, or `None` if there is none.",
    "/// `retry_after` is the pause that the server asks for.", "fn Retries::next(self : Retries, retry_after : Int32?) -> Int32? {",
    "  if self.left == 0 {", "    return None", "  }", "  let mut pause = self.pause",
    "  if retry_after is Some(ms) && ms > pause {", "    pause = ms", "  }",
  ])
  if retry.max_time_ms is Some(max) {
    lines.append([
      "  let elapsed = (@env.now() - self.start).to_int()",
      "  if elapsed >= \{max} || (retry_after is Some(ms) && elapsed + ms > \{max}) {",
      "    return None",
      "  }",
      "  if pause > \{max} - elapsed {",
      "    pause = \{max} - elapsed",
      "  }",
    ])
  }
  lines.push("  self.left -= 1")
  if retry.delay_ms is None {
    lines.append([
      "  self.pause = if self.pause >= 300000 { 600000 } else { self.pause * 2 }",
    ])
  }
  lines.append([
    "  Some(pause)", "}", "", "///|", "/// The pause that `Retry-After` asks for, if it is a number of seconds.",
    "fn retry_after(response : @http.Response) -> Int32? raise {", "  guard response.headers.get(\"Retry-After\") is Some(text) else {",
    "    return None", "  }", "  let mut seconds = 0", "  for char in text {", "    guard char is ('0'..<='9') else {",
    "      fail(\"a Retry-After that is not a number of seconds is not supported: \\{text}\")",
    "    }", "    seconds = seconds * 10 + (char.to_int() - '0'.to_int())", "    if seconds > 999999 {",
    "      seconds = 999999", "    }", "  }", "  if text == \"\" {", "    None",
    "  } else {", "    Some(seconds * 1000)", "  }", "}", "", "///|", "/// Sends the request, and again as `--retry` asks.",
    "async fn send_with_retries(retries : Retries) -> (@http.Response, &@io.Data) {",
  ])
  let errors = if retry.all_errors {
    Some("_")
  } else if plan.max_time_ms is Some(_) || plan.connect_timeout_ms is Some(_) {
    Some("@async.TimeoutError")
  } else {
    None
  }
  match errors {
    Some(pattern) =>
      lines.append([
        "  let (response, body) = \{attempt} catch {",
        "    \{pattern} if retries.next(None) is Some(pause) => {",
        "      @async.sleep(pause)",
        "      return send_with_retries(retries)",
        "    }",
        "    error => raise error",
        "  }",
      ])
    None => lines.push("  let (response, body) = \{attempt}")
  }
  let codes = "response.code is (408 | 429 | 500 | 502 | 503 | 504 | 522 | 524)"
  let codes = if retry.all_errors && plan.fail_on_error {
    "(\{codes} || response.code >= 400)"
  } else {
    codes
  }
  lines.append([
    "  if \{codes} &&",
    "    retries.next(retry_after(response)) is Some(pause) {",
  ])
  // Every status that is retried is 400 or more, so -f writes nothing.
  if !plan.fail_on_error || plan.fail_with_body {
    lines.append(self.output_statements("    "))
  }
  lines.append([
    "    @async.sleep(pause)", "    return send_with_retries(retries)", "  }", "  (response, body)",
    "}",
  ])
  let pause = retry.delay_ms.unwrap_or(1000)
  if start {
    "send_with_retries(Retries::{ left: \{retry.count}, pause: \{pause}, start: @env.now() })"
  } else {
    "send_with_retries(Retries::{ left: \{retry.count}, pause: \{pause} })"
  }
}

///|
/// Whether `-w` writes `%{name}`.
fn Emitter::writes(self : Emitter, name : String) -> Bool {
  self.plan.write_out is Some(text) && writes_variable(text, name)
}

///|
/// How a program finds what `%{redirect_url}` of `-w` writes.
let redirect_url_code : String =
  #|///|
  #|/// Where the redirect of `response` to a request for `path` at `origin`
  #|/// leads, with its fragment, as %{redirect_url} of -w writes it.
  #|fn redirect_url(response : @http.Response, origin : String, path : String) -> String raise {
  #|  guard response.code is (300..<400) &&
  #|    response.headers.get("Location") is Some(location) &&
  #|    location.trim() != "" else {
  #|    return ""
  #|  }
  #|  let location = location.trim().to_owned()
  #|  let fragment = match location.find("#") {
  #|    Some(at) => location[at:].to_owned()
  #|    None => ""
  #|  }
  #|  let (origin, path) = redirect_target(origin, path, location)
  #|  origin + path + fragment
  #|}
  #|

///|
/// The fields of `Transfer` that `-w` needs: where a redirected request
/// went in the end.
fn Emitter::transfer_fields(self : Emitter) -> Array[String] {
  guard self.plan.follow_redirects &&
    self.plan.write_out is Some(text) &&
    parse_write_out(text) is Ok(parts) else {
    return []
  }
  let fields = []
  for
    variable_field in [
      ("num_redirects", "redirects"),
      ("url_effective", "url"),
      ("method", "verb"),
      ("scheme", "scheme"),
    ] {
    let (variable, field) = variable_field
    if parts.iter().any(part => part is Variable(name) && name == variable) {
      fields.push(field)
    }
  }
  fields
}

///|
/// The code that keeps where a redirected request went, for `-w`, with
/// only the fields that it writes, so that none is unused.
fn Emitter::transfer_code(self : Emitter) -> Array[String] {
  let fields = self.transfer_fields()
  if fields.is_empty() {
    return []
  }
  let declarations = []
  let values = []
  for field in fields {
    let (kind, value) = if field == "redirects" {
      ("Int32", "0")
    } else {
      ("String", "\"\"")
    }
    declarations.push("  mut \{field} : \{kind}")
    values.push("\{field}: \{value}")
  }
  [
    "///|",
    "/// Where the request went in the end, for -w.",
    "struct Transfer {",
    ..declarations,
    "}",
    "",
    "///|",
    "let transfer : Transfer = { \{values.join(", ")} }",
    "",
  ]
}

///|
/// The statements that write what `-w` asks for. `body_written` is false
/// where `-f` keeps the body from being written.
fn Emitter::write_out_statements(
  self : Emitter,
  indent : String,
  body_written~ : Bool,
) -> Array[String] {
  let plan = self.plan
  guard plan.write_out is Some(text) && parse_write_out(text) is Ok(parts) else {
    return []
  }
  self.import_package("moonbitlang/async/stdio")
  let out : Array[String] = []
  let lets : Map[String, String] = Map([])
  let pending = StringBuilder()
  let mut stream = "stdout"
  let flush = () => {
    let text = pending.to_string()
    if text != "" {
      out.push("\{indent}@stdio.\{stream}.write(\"\{text}\")")
      pending.reset()
    }
  }
  let write_part = (part : WriteOutPart, pending : StringBuilder) => {
    match part {
      Text(text) => pending.write_string(escape_text(text))
      ToStderr | ToStdout | ToFile(_, ..) => ()
      // The first value, where curl writes the first field of the name.
      Header(name) => {
        let variable = "header_\{lets.length()}"
        lets[variable] = "response.headers.get(\"\{name}\").unwrap_or(\"\")"
        pending.write_string("\\{\{variable}}")
      }
      Variable(name) if write_out_times.contains(name) =>
        pending.write_string(self.time_expression(name, lets, body_written~))
      Variable(name) => {
        let tracked = self.transfer_fields()
        let expression = match name {
          "http_code" | "response_code" => Some("response.code")
          "content_type" => {
            lets["content_type"] = "response.headers.get(\"Content-Type\").unwrap_or(\"\")"
            Some("content_type")
          }
          "size_download" if body_written => {
            lets["size_download"] = "body.binary().length()"
            Some("size_download")
          }
          "num_redirects" if tracked.contains("redirects") =>
            Some("transfer.redirects")
          "url_effective" if tracked.contains("url") => Some("transfer.url")
          "method" if tracked.contains("verb") => Some("transfer.verb")
          "scheme" if tracked.contains("scheme") => Some("transfer.scheme")
          "filename_effective" if plan.no_clobber && body_written =>
            Some("written")
          "redirect_url" if !plan.follow_redirects => {
            let origin = "\{plan.url.scheme}://\{plan.url.authority()}"
            lets["redirect_url"] = "redirect_url(response, \"\{escape_text(origin)}\", \"\{escape_text(plan.url.target())}\")"
            Some("redirect_url")
          }
          _ => None
        }
        match expression {
          Some(expression) => pending.write_string("\\{\{expression}}")
          None =>
            pending.write_string(
              escape_text(
                match name {
                  "size_download" | "num_redirects" | "urlnum" => "0"
                  "url_effective" => plan.url.to_string()
                  "scheme" => plan.url.scheme
                  "filename_effective" => plan.output_file.unwrap_or("")
                  // curl has followed it then.
                  "redirect_url" => ""
                  _ => plan.http_method
                },
              ),
            )
        }
      }
    }
  }
  if self.writes_to_files(parts) {
    let sink = self.write_out_sink_statements(indent, parts, write_part)
    let statements : Array[String] = lets
      .iter()
      .map(entry => "\{indent}let \{entry.0} = \{entry.1}")
      .collect()
    return statements + sink
  }
  let stderr = if plan.stderr_file is Some("-") { "stdout" } else { "stderr" }
  for part in parts {
    match part {
      ToStderr => {
        flush()
        stream = stderr
      }
      ToStdout => {
        flush()
        stream = "stdout"
      }
      _ => write_part(part, pending)
    }
  }
  flush()
  let statements = lets
    .iter()
    .map(entry => "\{indent}let \{entry.0} = \{entry.1}")
    .collect()
  statements + out
}

///|
/// The codes of redirects after which curl sends no body. It sends an
/// upload again after a 301 or 302, since it is not a POST, and a POST
/// after the codes of `--post301`, `--post302` and `--post303`.
fn Emitter::drops_body(self : Emitter) -> Array[Int32] {
  match self.plan.body {
    None => []
    Some(Upload(_)) => [303]
    Some(_) =>
      [301, 302, 303].filter(code => !self.plan.keep_post.contains(code))
  }
}

///|
/// What a program checks for `--max-filesize`.
let too_large_code : String =
  #|
  #|///|
  #|/// Whether the response is larger than `limit` bytes, by its Content-Length
  #|/// or by what arrived, as --max-filesize checks.
  #|fn too_large(response : @http.Response, body : &@io.Data, limit : Int64) -> Bool {
  #|  if body.binary().length().to_int64() > limit {
  #|    return true
  #|  }
  #|  guard response.headers.get("Content-Length") is Some(text) else {
  #|    return false
  #|  }
  #|  let mut length = 0L
  #|  for char in text.trim() {
  #|    guard char is ('0'..<='9') else { return false }
  #|    length = length * 10 + (char.to_int() - '0'.to_int()).to_int64()
  #|    if length > limit {
  #|      return true
  #|    }
  #|  }
  #|  false
  #|}

///|
/// How a program writes a file for `--no-clobber`.
let write_new_file_code : String =
  #|
  #|///|
  #|/// Writes `body` to `path` if there is no such file yet, or else to the
  #|/// first of `path.1` to `path.100` that does not exist, as --no-clobber
  #|/// does. Gives the name of the file.
  #|async fn write_new_file(path : String, body : &@io.Data) -> String {
  #|  for i = 0; i < 100; i = i + 1 {
  #|    let name = if i == 0 { path } else { "\{path}.\{i}" }
  #|    @fs.write_file(name, body, create_mode=CreateNew) catch {
  #|      @os_error.OSError(_) as err if err.is_EEXIST() => continue
  #|      err => raise err
  #|    }
  #|    return name
  #|  }
  #|  let name = "\{path}.100"
  #|  @fs.write_file(name, body, create_mode=CreateNew)
  #|  name
  #|}
