///|
/// `-b FILE`: a value without `=` names a file of cookies in the format of
/// Netscape, which curl reads before the request. The program reads it when
/// it runs.
fn Settings::apply_cookie_file(self : Settings, option : Occurrence) -> Unit {
  guard option.value.to_text() is Some(path) && !path.contains("\u0000") else {
    self.fail_at(
      option,
      "variable-may-name-file",
      "curl reads a file if the value has no =, which is not known here",
      help="write the name of the file out, or use -H \"Cookie: ...\"",
    )
    return
  }
  self.cookie_engine = true
  // An empty name only turns the cookie engine on.
  if path == "" {
    return
  }
  if path == "-" {
    self.fail_at(
      option,
      "file-not-supported",
      "reading cookies from the standard input is not supported",
      help="name the file of cookies",
    )
    return
  }
  self.cookie_files.push((path, option.value_location))
  self.report.add(
    Note,
    "cookie-file",
    "the program reads the cookies from the file when it runs, and sends those that curl would",
    location=option.value_location,
  )
}

///|
/// Checks that the cookies of files can go with the other options.
fn Settings::check_cookie_files(self : Settings) -> Unit {
  guard self.cookie_files is [(_, location), ..] else { return }
  if self.header_lines.iter().any(line => same_name(line.name, "Cookie")) {
    self.report.error(
      "conflicting-options",
      "curl sends the cookies of the file in a Cookie field of its own, beside that of the header line",
      help="put all cookies in the file, or in the header line",
      location~,
    )
  }
}

///|
/// The statement that adds the cookies of the files to `headers`, before
/// those of `-b NAME=VALUE`, as curl does.
fn Emitter::cookie_file_statements(
  self : Emitter,
  indent : String,
) -> Array[String] {
  let plan = self.plan
  if plan.cookie_files.is_empty() {
    return []
  }
  let host = plan.url.host
  let secure = plan.url.scheme == "https" ||
    host.to_lower() == "localhost" ||
    host == "127.0.0.1"
  let is_ip = is_ipv4(host)
  let files = plan.cookie_files
    .map(path => "\"\{escape_text(path)}\"")
    .join(", ")
  [
    "\{indent}let cookies = file_cookies([\{files}], \"\{escape_text(host)}\", \"\{escape_text(plan.url.path)}\", secure=\{secure}, is_ip=\{is_ip})",
    "\{indent}if cookies != \"\" {",
    "\{indent}  headers[\"Cookie\"] = match headers.get(\"Cookie\") {",
    "\{indent}    Some(more) => cookies + \"; \" + more",
    "\{indent}    None => cookies",
    "\{indent}  }",
    "\{indent}}",
  ]
}

///|
/// Whether `host` is an IPv4 address of four decimal numbers.
fn is_ipv4(host : String) -> Bool {
  let parts = host.split(".").collect()
  parts.length() == 4 &&
  parts
  .iter()
  .all(part => {
    part.length() is (1..<=3) &&
    part.iter().all(is_digit) &&
    part.iter().fold(init=0, (n, c) => n * 10 + (c.to_int() - '0')) <= 255
  })
}

///|
/// How a program reads cookie files and picks the cookies to send, as
/// curl 8.19 does.
let cookie_file_code : String =
  #|
  #|///|
  #|/// A cookie of a cookie file.
  #|priv struct FileCookie {
  #|  domain : String
  #|  tailmatch : Bool
  #|  path : String
  #|  secure : Bool
  #|  expires : Int64
  #|  name : String
  #|  value : String
  #|  created : Int
  #|}
  #|
  #|///|
  #|/// Whether `field` is what curl takes for `word`: a prefix of it, in any
  #|/// case, also the empty one.
  #|fn is_prefix_of(field : String, word : String, any_case~ : Bool) -> Bool {
  #|  if any_case {
  #|    word.to_lower().has_prefix(field.to_lower())
  #|  } else {
  #|    word.has_prefix(field)
  #|  }
  #|}
  #|
  #|///|
  #|/// The cookie of a line of a cookie file, as curl reads it, or `None`.
  #|fn netscape_cookie(line : String, created : Int) -> FileCookie? {
  #|  let line = if line.has_prefix("#HttpOnly_") { line[10:].to_owned() } else { line }
  #|  if line.has_prefix("#") {
  #|    return None
  #|  }
  #|  // A field ends at a tab, and the last one at CR or LF.
  #|  let fields = line.split("\t").map(field => field.to_owned()).collect()
  #|  let mut domain = ""
  #|  let mut tailmatch = false
  #|  let mut path = "/"
  #|  let mut secure = false
  #|  let mut expires = 0L
  #|  let mut name = ""
  #|  let mut value : String? = None
  #|  let mut index = 0
  #|  for field in fields {
  #|    match index {
  #|      0 => domain = if field.has_prefix(".") { field[1:].to_owned() } else { field }
  #|      1 => tailmatch = is_prefix_of(field, "TRUE", any_case=true)
  #|      2 if !is_prefix_of(field, "TRUE", any_case=false) &&
  #|        !is_prefix_of(field, "FALSE", any_case=false) => path = cookie_path(field)
  #|      2 | 3 => {
  #|        // Without a path, this field says whether the cookie is secure.
  #|        if index == 2 {
  #|          index = 3
  #|        }
  #|        secure = is_prefix_of(field, "TRUE", any_case=true)
  #|      }
  #|      4 => {
  #|        let digits = field.iter().take_while(char => char is ('0'..='9')).collect()
  #|        if digits.is_empty() || digits.length() > 18 {
  #|          return None
  #|        }
  #|        expires = digits.fold(init=0L, (n, c) => n * 10 + (c.to_int() - '0').to_int64())
  #|      }
  #|      5 => name = field
  #|      6 => value = Some(field)
  #|      _ => ()
  #|    }
  #|    index = index + 1
  #|  }
  #|  // Six fields are a cookie without a value; more than seven are none.
  #|  if index == 6 {
  #|    value = Some("")
  #|    index = 7
  #|  }
  #|  guard index == 7 && value is Some(value) else { return None }
  #|  let lower = name.to_lower()
  #|  if lower.has_prefix("__secure-") && !secure {
  #|    return None
  #|  }
  #|  if lower.has_prefix("__host-") && !(secure && path == "/" && !tailmatch) {
  #|    return None
  #|  }
  #|  Some({ domain, tailmatch, path, secure, expires, name, value, created })
  #|}
  #|
  #|///|
  #|/// The path of a cookie, without quotes and a trailing slash.
  #|fn cookie_path(field : String) -> String {
  #|  let mut path = field
  #|  if path.has_prefix("\"") {
  #|    path = path[1:].to_owned()
  #|    if path.has_suffix("\"") {
  #|      path = path[:path.length() - 1].to_owned()
  #|    }
  #|  }
  #|  if !path.has_prefix("/") {
  #|    return "/"
  #|  }
  #|  if path.length() > 1 && path.has_suffix("/") {
  #|    path = path[:path.length() - 1].to_owned()
  #|  }
  #|  path
  #|}
  #|
  #|///|
  #|/// The length of `text` in UTF-8, as curl counts it.
  #|fn byte_length(text : String) -> Int {
  #|  text.iter().fold(init=0, (n, char) => {
  #|    let code = char.to_int()
  #|    n + (if code < 0x80 { 1 } else if code < 0x800 { 2 } else if code < 0x10000 { 3 } else { 4 })
  #|  })
  #|}
  #|
  #|///|
  #|/// The bucket of curl's table of cookies that a domain falls into.
  #|fn cookie_bucket(domain : String, is_ip : Bool) -> UInt64 {
  #|  if is_ip {
  #|    return 0
  #|  }
  #|  // From the second last dot on, as curl hashes it.
  #|  let top = match domain.rev_find(".") {
  #|    Some(last) =>
  #|      match domain[:last].rev_find(".") {
  #|        Some(first) => domain[first + 1:].to_owned()
  #|        None => domain
  #|      }
  #|    None => domain
  #|  }
  #|  let mut hash = 5381UL
  #|  for byte in @utf8.encode(top) {
  #|    let upper = if byte >= b'a' && byte <= b'z' { byte - 32 } else { byte }
  #|    hash = hash + (hash << 5)
  #|    hash = hash ^ upper.to_uint64()
  #|  }
  #|  hash % 63
  #|}
  #|
  #|///|
  #|fn is_ip_text(host : String) -> Bool {
  #|  let parts = host.split(".").collect()
  #|  parts.length() == 4 &&
  #|  parts.iter().all(part => part.length() is (1..=3) && part.iter().all(char => char is ('0'..='9'))) &&
  #|  parts.iter().all(part => part.iter().fold(init=0, (n, c) => n * 10 + (c.to_int() - '0')) <= 255)
  #|}
  #|
  #|///|
  #|/// Whether the domain of a cookie matches the end of `host`.
  #|fn tail_matches(domain : String, host : String) -> Bool {
  #|  let domain = domain.to_lower()
  #|  let host = host.to_lower()
  #|  host == domain || host.has_suffix("." + domain)
  #|}
  #|
  #|///|
  #|/// Whether the path of a cookie matches the path of the URL.
  #|fn path_matches(cookie : String, path : String) -> Bool {
  #|  if cookie.length() == 1 {
  #|    return true
  #|  }
  #|  let path = if path.has_prefix("/") { path } else { "/" }
  #|  path == cookie || path.has_prefix(cookie + "/")
  #|}
  #|
  #|///|
  #|/// The cookies of the files that curl sends to `host` for `path`, as the
  #|/// value of a Cookie field, or "" for none. A file that cannot be read
  #|/// has no cookies, as in curl.
  #|async fn file_cookies(
  #|  files : Array[String],
  #|  host : String,
  #|  path : String,
  #|  secure~ : Bool,
  #|  is_ip~ : Bool,
  #|) -> String {
  #|  let jar : Array[FileCookie] = []
  #|  let mut created = 0
  #|  for file in files {
  #|    let text = @fs.read_file(file).text() catch {
  #|      _ => continue
  #|    }
  #|    for line in text.split("\n") {
  #|      let line = match line.find("\r") {
  #|        Some(at) => line[:at].to_owned()
  #|        None => line.to_owned()
  #|      }
  #|      if line.to_lower().has_prefix("set-cookie:") {
  #|        fail("lines of Set-Cookie in \{file} are not supported")
  #|      }
  #|      if byte_length(line) >= 4999 {
  #|        fail("a line of \{file} is longer than curl reads")
  #|      }
  #|      created = created + 1
  #|      guard netscape_cookie(line, created) is Some(cookie) else { continue }
  #|      // A cookie of the same name, domain and path replaces the earlier
  #|      // one, and keeps its age.
  #|      match jar.search_by(old => {
  #|          old.name == cookie.name &&
  #|          old.domain.to_lower() == cookie.domain.to_lower() &&
  #|          old.tailmatch == cookie.tailmatch &&
  #|          old.path.to_lower() == cookie.path.to_lower()
  #|        }) {
  #|        Some(at) => {
  #|          let old = jar.remove(at)
  #|          jar.push({ ..cookie, created: old.created })
  #|        }
  #|        None => jar.push(cookie)
  #|      }
  #|    }
  #|  }
  #|  let now = (@env.now() / 1000).reinterpret_as_int64()
  #|  let bucket = cookie_bucket(host, is_ip)
  #|  let matches = jar.filter(cookie => {
  #|    (cookie.expires == 0L || cookie.expires >= now) &&
  #|    (!cookie.secure || secure) &&
  #|    cookie_bucket(cookie.domain, is_ip_text(cookie.domain)) == bucket &&
  #|    (
  #|      if cookie.tailmatch && !is_ip {
  #|        tail_matches(cookie.domain, host)
  #|      } else {
  #|        cookie.domain.to_lower() == host.to_lower()
  #|      }
  #|    ) &&
  #|    path_matches(cookie.path, path)
  #|  })
  #|  if matches.length() > 150 {
  #|    fail("curl sends at most 150 cookies")
  #|  }
  #|  // Longer paths, domains and names first, then the newer cookies.
  #|  matches.sort_by((a, b) => {
  #|    let by_path = byte_length(b.path).compare(byte_length(a.path))
  #|    let by_domain = byte_length(b.domain).compare(byte_length(a.domain))
  #|    let by_name = byte_length(b.name).compare(byte_length(a.name))
  #|    if by_path != 0 {
  #|      by_path
  #|    } else if by_domain != 0 {
  #|      by_domain
  #|    } else if by_name != 0 {
  #|      by_name
  #|    } else {
  #|      b.created.compare(a.created)
  #|    }
  #|  })
  #|  let out = StringBuilder()
  #|  let mut length = 8
  #|  for cookie in matches {
  #|    let add = byte_length(cookie.name) + byte_length(cookie.value) + 1
  #|    if length + add >= 8190 {
  #|      fail("the cookies are more than curl sends in one field")
  #|    }
  #|    for char in cookie.name + cookie.value {
  #|      if (char < ' ' && char != '\t') || char == '\u{7F}' {
  #|        fail("a cookie of the files has a control character")
  #|      }
  #|    }
  #|    if length > 8 {
  #|      out.write_string("; ")
  #|      length = length + 2
  #|    }
  #|    out.write_string("\{cookie.name}=\{cookie.value}")
  #|    length = length + add
  #|  }
  #|  out.to_string()
  #|}
