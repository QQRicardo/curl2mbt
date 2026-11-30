///|
/// `--stderr FILE`: where curl writes what goes to the standard error,
/// among it `%{stderr}` of `-w`. `-` is the standard output.
fn Settings::apply_stderr(self : Settings, option : Occurrence) -> Unit {
  guard self.text(option) is Some(path) else { return }
  if path == "" || path.contains("\u0000") {
    self.fail_at(
      option, "unsupported-value", "--stderr needs the name of a file",
    )
    return
  }
  if self.stderr_file is Some(_) {
    self.fail_at(
      option,
      "conflicting-options",
      "curl makes the file of each --stderr, and programs only one",
      help="give --stderr once",
    )
    return
  }
  self.stderr_file = Some(path)
  self.report.add(
    Note,
    "stderr-file",
    "programs write what -w sends to the standard error into the file, but their own errors still go to the standard error",
    location=option.value_location,
  )
}

///|
/// Whether `-w` writes to a file, with `%output{}` or because `--stderr`
/// names one.
fn Emitter::writes_to_files(
  self : Emitter,
  parts : Array[WriteOutPart],
) -> Bool {
  parts.iter().any(part => part is ToFile(_, ..)) ||
  (
    self.plan.stderr_file is Some(path) &&
    path != "-" &&
    parts.iter().any(part => part is ToStderr)
  )
}

///|
/// Whether the program needs `Sink`, to write to files.
fn Emitter::needs_sink(self : Emitter) -> Bool {
  (self.plan.stderr_file is Some(path) && path != "-") ||
  (
    self.plan.write_out is Some(text) &&
    parse_write_out(text) is Ok(parts) &&
    self.writes_to_files(parts)
  )
}

///|
/// The statements at the start of `main` that make the file of `--stderr`,
/// as curl does before anything else.
fn Emitter::stderr_statements(self : Emitter) -> Array[String] {
  guard self.plan.stderr_file is Some(path) && path != "-" else { return [] }
  let open = "open_sink(\"\{escape_text(path)}\", append=false, Stderr, owned=false)"
  let uses = self.plan.write_out is Some(text) &&
    parse_write_out(text) is Ok(parts) &&
    parts.iter().any(part => part is ToStderr)
  if uses {
    ["  let stderr_sink = \{open}"]
  } else {
    ["  ignore(\{open})"]
  }
}

///|
/// The statements of `-w` for a text that switches between the standard
/// output, the standard error and files.
fn Emitter::write_out_sink_statements(
  self : Emitter,
  indent : String,
  parts : Array[WriteOutPart],
  write_part : (WriteOutPart, StringBuilder) -> Unit,
) -> Array[String] {
  let out : Array[String] = []
  let switches = parts
    .iter()
    .any(part => part is (ToFile(_, ..) | ToStderr | ToStdout))
  let keyword = if switches { "let mut" } else { "let" }
  out.push("\{indent}\{keyword} sink : Sink = Stdout")
  let pending = StringBuilder()
  let flush = () => {
    let text = pending.to_string()
    if text != "" {
      out.push("\{indent}sink.write(\"\{text}\")")
      pending.reset()
    }
  }
  let stderr = match self.plan.stderr_file {
    Some("-") => "Stdout"
    Some(_) => "stderr_sink"
    None => "Stderr"
  }
  for part in parts {
    match part {
      ToFile(path, append~) => {
        flush()
        out.push(
          "\{indent}sink = open_sink(\"\{escape_text(path)}\", append=\{append}, sink, owned=true)",
        )
      }
      ToStderr => {
        flush()
        out.push("\{indent}sink.close()")
        out.push("\{indent}sink = \{stderr}")
      }
      ToStdout => {
        flush()
        out.push("\{indent}sink.close()")
        out.push("\{indent}sink = Stdout")
      }
      _ => write_part(part, pending)
    }
  }
  flush()
  if switches {
    out.push("\{indent}sink.close()")
  }
  out
}

///|
/// How a program writes the text of `-w` to the standard output, the
/// standard error or files.
let sink_code : String =
  #|///|
  #|/// Where -w writes.
  #|pub(all) enum Sink {
  #|  Stdout
  #|  Stderr
  #|  /// A file of %output{}, which is closed when -w writes elsewhere, or
  #|  /// that of --stderr, which is not.
  #|  File(@fs.File, owned~ : Bool)
  #|}
  #|
  #|///|
  #|/// Opens the file of %output{} or --stderr, or keeps writing to `previous`
  #|/// if it cannot be opened, as curl does.
  #|pub async fn open_sink(path : String, append~ : Bool, previous : Sink, owned~ : Bool) -> Sink {
  #|  let file = @fs.open(
  #|    path,
  #|    mode=WriteOnly,
  #|    append~,
  #|    create_mode=if append { OpenOrCreate } else { CreateOrTruncate },
  #|  ) catch {
  #|    _ => return previous
  #|  }
  #|  previous.close()
  #|  File(file, owned~)
  #|}
  #|
  #|///|
  #|pub async fn Sink::write(self : Sink, text : String) -> Unit {
  #|  match self {
  #|    Stdout => @stdio.stdout.write(text)
  #|    Stderr => @stdio.stderr.write(text)
  #|    File(file, ..) => file.write(text)
  #|  }
  #|}
  #|
  #|///|
  #|pub fn Sink::close(self : Sink) -> Unit {
  #|  if self is File(file, owned=true) {
  #|    file.close()
  #|  }
  #|}
  #|
