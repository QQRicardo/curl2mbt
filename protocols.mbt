///|
/// Which of http and https a list of `--proto` or `--proto-redir` allows,
/// starting from both, as proto2num of curl 8.19 reads it: tokens between
/// commas, each with `+` (or nothing) to allow, `-` to deny or `=` to allow
/// only it, and `all` for every protocol. Other protocols do not matter to
/// programs, which only speak HTTP.
fn protocol_set(text : String) -> (Bool, Bool) {
  let mut http = true
  let mut https = true
  for token in text.split(",") {
    if token.is_empty() {
      continue
    }
    let (action, name) = match token.get_char(0) {
      Some('=') => ('=', token[1:])
      Some('-') => ('-', token[1:])
      Some('+') => ('+', token[1:])
      _ => ('+', token)
    }
    let name = name.to_owned().to_lower()
    if name == "all" {
      let on = action != '-'
      http = on
      https = on
      continue
    }
    if action == '=' {
      http = false
      https = false
    }
    let on = action != '-'
    match name {
      "http" => http = on
      "https" => https = on
      _ => ()
    }
  }
  (http, https)
}

///|
/// `--proto`, `--proto-redir` and `--proto-default`.
fn Settings::apply_protocols(self : Settings, option : Occurrence) -> Unit {
  guard self.text(option) is Some(text) else { return }
  match option.name {
    "proto" => self.proto = Some((protocol_set(text), option.value_location))
    "proto-redir" =>
      self.proto_redir = Some((protocol_set(text), option.value_location))
    _ =>
      match text.to_lower() {
        "http" | "https" => self.proto_default = Some(text.to_lower())
        _ =>
          self.fail_at(
            option, "unsupported-protocol", "programs only speak http and https",
          )
      }
  }
}

///|
/// The schemes that redirects may lead to, or an error if curl would not
/// make the request at all.
fn Settings::allowed_redirects(self : Settings, url : Url) -> Array[String] {
  let (http, https) = match self.proto {
    Some(((http, https), location)) => {
      let allowed = if url.scheme == "https" { https } else { http }
      if !allowed {
        self.report.error(
          "disabled-protocol",
          "--proto does not allow \{url.scheme}, so curl makes no request",
          help="allow \{url.scheme} with --proto, or leave it out",
          location~,
        )
      }
      (http, https)
    }
    None => (true, true)
  }
  let (redir_http, redir_https) = match self.proto_redir {
    Some(((false, false), location)) => {
      self.report.error(
        "unsupported-value",
        "programs follow redirects only to http and https, which --proto-redir does not allow",
        help="allow http or https with --proto-redir",
        location~,
      )
      (true, true)
    }
    Some((set, _)) => set
    None => (true, true)
  }
  let out : Array[String] = []
  if http && redir_http {
    out.push("http")
  }
  if https && redir_https {
    out.push("https")
  }
  out
}

///|
/// The statements in the loop of redirects that refuse a scheme that
/// `--proto` or `--proto-redir` does not allow.
fn Emitter::redirect_protocol_statements(self : Emitter) -> Array[String] {
  match self.plan.redirect_protocols {
    ["http", "https"] => []
    ["https"] =>
      [
        "    if next_origin.has_prefix(\"http:\") {", "      fail(\"curl does not follow a redirect to http here\")",
        "    }",
      ]
    ["http"] =>
      [
        "    if next_origin.has_prefix(\"https:\") {", "      fail(\"curl does not follow a redirect to https here\")",
        "    }",
      ]
    _ =>
      [
        "    if next_origin != \"\" {", "      fail(\"curl follows no redirect here\")",
        "    }",
      ]
  }
}
