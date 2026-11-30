///|
/// `--netrc`, `--netrc-file` and `--netrc-optional`.
fn Settings::apply_netrc(self : Settings, option : Occurrence) -> Unit {
  match option.name {
    "netrc" => self.netrc = if option.on { Some(option.location) } else { None }
    "netrc-optional" =>
      self.netrc_optional = if option.on { Some(option.location) } else { None }
    _ => {
      guard self.text(option) is Some(path) else { return }
      if path == "" || path.contains("\u0000") {
        self.fail_at(
          option, "unsupported-value", "curl needs the name of a file",
        )
        return
      }
      self.netrc_file = Some((path, option.value_location))
      self.report.add(
        Note,
        "netrc-file",
        "the program reads the file when it runs; curl stops at once if it does not exist",
        location=option.value_location,
      )
    }
  }
}

///|
/// Whether the user information of the URL `text` has a colon, so that
/// it holds a password, even an empty one.
fn url_has_password(text : String) -> Bool {
  guard text.find("://") is Some(start) else { return false }
  let rest = text[start + 3:]
  let end = rest.find_by(c => c is ('/' | '?' | '#')).unwrap_or(rest.length())
  let authority = rest[:end]
  match authority.rev_find("@") {
    Some(at) => authority[:at].contains(":")
    None => false
  }
}

///|
/// What the plan keeps of the options for .netrc files. curl looks in the
/// file only without `-u`, and sends its user and password only without a
/// header line for Authorization or a bearer token, so the plan leaves the
/// file out then. With `--netrc-optional` a URL with a password does not
/// make curl look either.
fn Settings::build_netrc(self : Settings, parsed : ParsedUrl) -> Netrc? {
  let location = match (self.netrc_optional, self.netrc_file, self.netrc) {
    (Some(location), _, _) | (None, Some((_, location)), _) => location
    (None, None, Some(location)) => location
    (None, None, None) => return None
  }
  let optional = self.netrc_optional is Some(_)
  let reason = if self.user is Some(_) {
    "-u"
  } else if self.has_line("Authorization") {
    "a header line for Authorization"
  } else if self.bearer is Some(_) {
    "--oauth2-bearer"
  } else {
    ""
  }
  if reason != "" {
    self.report.add(
      Note,
      "no-effect",
      "curl does not send the user and password of a .netrc file with \{reason}",
      location~,
    )
    return None
  }
  let has_password = self.urls is [(url, _), ..] &&
    url.to_text() is Some(text) &&
    url_has_password(text)
  if optional && has_password {
    self.report.add(
      Note,
      "no-effect",
      "with --netrc-optional curl does not look in the file when the URL has a password",
      location~,
    )
    return None
  }
  let unsupported = (message : String) => {
    self.report.error("unsupported-option", message, location~)
    None
  }
  if self.location_trusted {
    return unsupported(
      "a .netrc file with --location-trusted is not supported, since curl sends the user and password of the first host to others",
    )
  }
  if !self.header_files.is_empty() {
    return unsupported(
      "a .netrc file with -H @FILE is not supported, since an Authorization line of the file would win",
    )
  }
  let decoded = (text : String) => {
    try {
      match @utf8.decode(percent_decode(text)) {
        text if text.iter().all(c => c >= ' ') => Some(text)
        _ => None
      }
    } catch {
      _ => None
    }
  }
  let (user, password) = match parsed.user_info {
    None => (None, None)
    Some(_) if self.follow =>
      return unsupported(
        "a .netrc file with -L and a user in the URL is not supported",
      )
    Some((user, password)) =>
      match (decoded(user), decoded(password)) {
        (Some(user), Some(password)) =>
          (Some(user), if has_password { Some(password) } else { None })
        _ =>
          return unsupported(
            "a user or password in the URL that is not text is not supported with a .netrc file",
          )
      }
  }
  Some({
    file: self.netrc_file.map(entry => entry.0),
    optional,
    user,
    password,
  })
}

///|
/// The statements that add the Authorization field from a .netrc file to
/// `headers`, for the host that `host` gives.
fn Emitter::netrc_statements(
  self : Emitter,
  indent : String,
  host : String,
) -> Array[String] {
  guard self.plan.netrc is Some(netrc) else { return [] }
  self.import_package("moonbitlang/core/encoding/base64")
  let user = match netrc.user {
    Some(user) => "Some(\{self.bytes_value(Value::literal(user))})"
    None => "None"
  }
  let password = match self.netrc_password {
    Some(value) => "Some(\{self.bytes_value(value)})"
    None => "None"
  }
  let file = match netrc.file {
    Some(path) => "Some(\"\{escape_text(path)}\")"
    None => "None"
  }
  [
    "\{indent}if netrc_credentials(\{file}, \{host}, \{user}, \{password}, required=\{!netrc.optional}) is Some(credentials) {",
    "\{indent}  headers[\"Authorization\"] = \"Basic \" + @base64.encode(credentials)",
    "\{indent}}",
  ]
}

///|
/// The host of the URL of the plan, as curl looks for it in the file.
/// Programs do not connect to IPv6 addresses, which have brackets here.
fn Emitter::netrc_host(self : Emitter) -> String {
  "\"\{escape_text(self.plan.url.host)}\""
}

///|
/// How a program reads a .netrc file, as curl 8.19 does.
let netrc_code : String =
  #|///|
  #|/// What curl finds in a .netrc file for a host.
  #|priv enum NetrcEntry {
  #|  /// The login and password of the entry; each may be missing.
  #|  Found(Bytes?, Bytes?)
  #|  NotFound
  #|  /// The file is not as curl reads it.
  #|  Broken
  #|}
  #|
  #|///|
  #|/// The bytes of `data` that curl keeps: all lines but those that start
  #|/// with # after blanks. `None` if a line or the whole is too long for curl.
  #|fn netrc_text(data : Bytes) -> Array[Byte]? {
  #|  let out : Array[Byte] = []
  #|  let mut start = 0
  #|  while start < data.length() {
  #|    let mut end = start
  #|    while end < data.length() && data[end] != b'\n' {
  #|      end = end + 1
  #|    }
  #|    if end < data.length() {
  #|      end = end + 1
  #|    }
  #|    if end - start >= 16384 {
  #|      return None
  #|    }
  #|    let mut first = start
  #|    while first < end && data[first] is (b' ' | b'\t') {
  #|      first = first + 1
  #|    }
  #|    if first == end || data[first] != b'#' {
  #|      for i in start..<end {
  #|        out.push(data[i])
  #|      }
  #|    }
  #|    start = end
  #|  }
  #|  if out.length() >= 128 * 1024 {
  #|    return None
  #|  }
  #|  Some(out)
  #|}
  #|
  #|///|
  #|/// Whether `token` is `word`, in any case of the ASCII letters.
  #|fn netrc_is(token : Array[Byte], word : String) -> Bool {
  #|  let chars = word.to_array()
  #|  guard token.length() == chars.length() else { return false }
  #|  for i, byte in token {
  #|    let lower = if byte >= b'A' && byte <= b'Z' {
  #|      byte.to_int() + 32
  #|    } else {
  #|      byte.to_int()
  #|    }
  #|    let char = chars[i].to_int()
  #|    let char = if char >= 'A'.to_int() && char <= 'Z'.to_int() {
  #|      char + 32
  #|    } else {
  #|      char
  #|    }
  #|    if lower != char {
  #|      return false
  #|    }
  #|  }
  #|  true
  #|}
  #|
  #|///|
  #|/// The entry of a .netrc file for `host`, read token by token as curl
  #|/// reads it. With `user`, only an entry with that login gives a password.
  #|fn netrc_entry(data : Bytes, host : String, user : Bytes?) -> NetrcEntry {
  #|  guard netrc_text(data) is Some(text) else { return Broken }
  #|  // A byte from 0x80 on ends a token too, as in curl on x86.
  #|  let at = (i : Int) => if i < text.length() { text[i] } else { b'\x00' }
  #|  let specific = user is Some(_)
  #|  let mut login = user
  #|  let mut password : Bytes? = None
  #|  // 0: nothing, 1: after machine, 2: our host, 3: in a macro.
  #|  let mut state = 0
  #|  // 0: none, 1: login, 2: password.
  #|  let mut keyword = 0
  #|  let mut found_login = false
  #|  let mut found_password = false
  #|  let mut our_login = false
  #|  let mut matched = false
  #|  let mut tok = 0
  #|  let mut done = false
  #|  while !done {
  #|    while at(tok) is (b' ' | b'\t') {
  #|      tok = tok + 1
  #|    }
  #|    if state == 3 && at(tok) is (b'\n' | b'\r') {
  #|      state = 0
  #|    }
  #|    if at(tok) == b'\n' {
  #|      tok = tok + 1
  #|      continue
  #|    }
  #|    if at(tok) == b'\x00' {
  #|      break
  #|    }
  #|    let token : Array[Byte] = []
  #|    let mut end = tok
  #|    if at(tok) != b'"' {
  #|      while at(end) > b' ' && at(end) < b'\x80' {
  #|        token.push(at(end))
  #|        end = end + 1
  #|      }
  #|      if token.is_empty() {
  #|        return Broken
  #|      }
  #|    } else {
  #|      end = end + 1
  #|      let mut escape = false
  #|      let mut closed = false
  #|      while at(end) != b'\x00' {
  #|        let mut byte = at(end)
  #|        if escape {
  #|          escape = false
  #|          byte = match byte {
  #|            b'n' => b'\n'
  #|            b'r' => b'\r'
  #|            b't' => b'\t'
  #|            _ => byte
  #|          }
  #|        } else if byte == b'\\' {
  #|          escape = true
  #|          end = end + 1
  #|          continue
  #|        } else if byte == b'"' {
  #|          end = end + 1
  #|          closed = true
  #|          break
  #|        }
  #|        token.push(byte)
  #|        end = end + 1
  #|      }
  #|      if escape || !closed {
  #|        return Broken
  #|      }
  #|    }
  #|    if token.length() >= 4096 {
  #|      return Broken
  #|    }
  #|    let word = Bytes::from_array(token)
  #|    match state {
  #|      0 =>
  #|        if netrc_is(token, "macdef") {
  #|          state = 3
  #|        } else if netrc_is(token, "machine") {
  #|          state = 1
  #|          keyword = 0
  #|          found_login = false
  #|          found_password = false
  #|          our_login = false
  #|          password = None
  #|          if !specific {
  #|            login = None
  #|          }
  #|        } else if netrc_is(token, "default") {
  #|          state = 2
  #|          matched = true
  #|        }
  #|      3 => if token.is_empty() { state = 0 }
  #|      1 =>
  #|        if netrc_is(token, host) {
  #|          state = 2
  #|          matched = true
  #|        } else {
  #|          state = 0
  #|        }
  #|      _ => {
  #|        if keyword == 1 {
  #|          if specific {
  #|            our_login = user == Some(word)
  #|          } else {
  #|            our_login = true
  #|            login = Some(word)
  #|          }
  #|          found_login = true
  #|          keyword = 0
  #|        } else if keyword == 2 {
  #|          password = Some(word)
  #|          if !specific || our_login {
  #|            found_password = true
  #|          }
  #|          keyword = 0
  #|        } else if netrc_is(token, "login") {
  #|          keyword = 1
  #|        } else if netrc_is(token, "password") {
  #|          keyword = 2
  #|        } else if netrc_is(token, "machine") {
  #|          if found_password {
  #|            break
  #|          }
  #|          state = 1
  #|          keyword = 0
  #|          found_login = false
  #|          found_password = false
  #|          password = None
  #|          if !specific {
  #|            login = None
  #|          }
  #|        } else if netrc_is(token, "default") {
  #|          state = 2
  #|          matched = true
  #|          password = None
  #|          if !specific {
  #|            login = None
  #|          }
  #|        }
  #|        if found_login && found_password && our_login {
  #|          done = true
  #|        }
  #|      }
  #|    }
  #|    // curl steps over the byte after a token.
  #|    tok = end + 1
  #|  }
  #|  if !matched {
  #|    return NotFound
  #|  }
  #|  if password is None && our_login {
  #|    password = Some(b"")
  #|  } else if login is None && password is None {
  #|    return NotFound
  #|  }
  #|  Found(login, password)
  #|}
  #|
  #|///|
  #|/// The files that curl reads for --netrc: that of NETRC, or else .netrc in
  #|/// the home directory, and _netrc there on Windows if .netrc is missing.
  #|fn netrc_paths() -> Array[String] {
  #|  if @env.get_env_var("NETRC") is Some(path) {
  #|    return [path]
  #|  }
  #|  let home = match @env.get_env_var("HOME") {
  #|    Some(home) => home
  #|    None =>
  #|      match @env.get_env_var("USERPROFILE") {
  #|        Some(home) => home
  #|        None => return []
  #|      }
  #|  }
  #|  if @env.get_env_var("OS") == Some("Windows_NT") {
  #|    [home + "\\.netrc", home + "\\_netrc"]
  #|  } else {
  #|    [home + "/.netrc"]
  #|  }
  #|}
  #|
  #|///|
  #|/// The user and password, joined by a colon, that curl sends to `host`
  #|/// with a .netrc file, or `None`. `user` and `password` are those of the
  #|/// URL; without `required`, a missing or broken file is no error.
  #|async fn netrc_credentials(
  #|  file : String?,
  #|  host : String,
  #|  user : Bytes?,
  #|  password : Bytes?,
  #|  required~ : Bool,
  #|) -> Bytes? {
  #|  let paths = match file {
  #|    Some(path) => [path]
  #|    None => netrc_paths()
  #|  }
  #|  let mut data : Bytes? = None
  #|  for path in paths {
  #|    let read = @fs.read_file(path) catch { _ => continue }
  #|    data = Some(read.binary())
  #|    break
  #|  }
  #|  let entry = match data {
  #|    Some(data) => netrc_entry(data, host, user)
  #|    None if file is Some(path) =>
  #|      fail("the file \{path} for --netrc-file does not exist")
  #|    None if required => fail(".netrc error: no such file")
  #|    None => NotFound
  #|  }
  #|  let (login, secret) = match entry {
  #|    Found(login, secret) => {
  #|      for part in [login, secret] {
  #|        if part is Some(bytes) && bytes.iter().any(byte => byte < b'\x20') {
  #|          fail("control code detected in .netrc credentials")
  #|        }
  #|      }
  #|      (if user is Some(_) { user } else { login }, secret)
  #|    }
  #|    NotFound => (user, None)
  #|    Broken if required => fail(".netrc error: syntax error")
  #|    Broken => (user, None)
  #|  }
  #|  let secret = match secret {
  #|    Some(secret) => Some(secret)
  #|    None => password
  #|  }
  #|  match (login, secret) {
  #|    (Some(login), secret) => Some(login + b":" + secret.unwrap_or(b""))
  #|    (None, Some(secret)) => Some(b":" + secret)
  #|    (None, None) => None
  #|  }
  #|}
  #|

///|
/// How a program finds the host of an origin after a redirect.
let origin_host_code : String =
  #|///|
  #|/// The host of `origin`, as curl looks for it in a .netrc file.
  #|fn origin_host(origin : String) -> String {
  #|  let rest = origin[origin.find("://").unwrap() + 3:].to_owned()
  #|  match rest.rev_find(":") {
  #|    Some(at) => rest[:at].to_owned()
  #|    None => rest
  #|  }
  #|}
  #|
