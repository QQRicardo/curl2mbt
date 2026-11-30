# curl2mbt

Turns a curl command, as API documentation and browsers give them, into a
MoonBit program that makes the same HTTP request with
[moonbitlang/async](https://mooncakes.io/docs/moonbitlang/async), or into a
typed description of the request. If a part of the command cannot be reproduced
faithfully, the command is rejected, with the place and the reason. Nothing is
sent, and nothing leaves your machine.

It is for those who call HTTP APIs from MoonBit, and for MoonBit programs that
take requests as curl commands (API testers, agents, proxies, documentation
tools).

```text
$ moon run cmd/main -- --text 'curl https://api.example.com/v1/items \
    -H "Authorization: Bearer $API_TOKEN" --json "{\"name\": \"apple\"}"'
// Needs moonbitlang/async 0.22: moon add moonbitlang/async
// Imports for moon.pkg, with pkgtype(kind: "executable"):
//   import {
//     "moonbitlang/async/io",
//     "moonbitlang/core/env",
//     "moonbitlang/async/http",
//     "moonbitlang/async/stdio",
//     "moonbitlang/core/encoding/utf8",
//   }
// Environment variables: API_TOKEN

///|
/// The value of the environment variable `name`.
fn env(name : String) -> String raise {
  match @env.get_env_var(name) {
    Some(value) => value
    None => fail("the environment variable \{name} is not set")
  }
}

///|
/// POST https://api.example.com/v1/items
async fn send_request() -> (@http.Response, &@io.Data) {
  let env_api_token = env("API_TOKEN")
  let text =
    #|{"name": "apple"}
  let body = @utf8.encode(text)
  let client = @http.Client("https://api.example.com")
  defer client.close()
  client.request(Post, "/v1/items", extra_headers={
    "Authorization": "Bearer \{env_api_token}",
    "Content-Type": "application/json",
    "Accept": "application/json",
    "Content-Length": body.length().to_string(),
  })
  client.write(body)
  let response = client.end_request()
  (response, client.read_all())
}

///|
async fn main {
  let (response, body) = send_request()
  ignore(response)
  @stdio.stdout.write(body)
}
```

## Installation

The library is on [mooncakes](https://mooncakes.io/docs/QQRicardo/curl2mbt):

```text
$ moon add QQRicardo/curl2mbt
```

It has no dependency. The programs it writes need moonbitlang/async 0.22
(`moon add moonbitlang/async`) and run on native and wasm. The command line
tool is the module in `cmd/`, which `moon run cmd/main` runs in a checkout of
this repository.

## The command line tool

Put `curl2mbt` before the command, or give it the text:

```text
$ moon run cmd/main -- curl -u user:pass -d a=1 https://example.com/
$ moon run cmd/main -- --text 'curl -H "X-Key: $KEY" https://example.com/'
$ moon run cmd/main -- --file request.sh
$ moon run cmd/main -- --shell cmd --file request.txt
$ moon run cmd/main -- --shell cmd --to-curl posix --file request.txt
$ moon run cmd/main -- --config request.conf
```

`--shell cmd` is for commands that were copied for the prompt of Windows, and
`--config` for a config file of curl, which `curl -K` reads. The
tool prints a program. With `--plan` it prints the request as JSON instead, and
with `--to-curl posix` or `--to-curl cmd` as a curl command for that shell. It
exits with 1 if the command is rejected, with every reason.

Passwords, tokens and cookies of the command do not go into the program, which
reads them from environment variables instead; comments at its start name them.
What counts are `-u`, `--oauth2-bearer`, `-b` and header fields such as
`Authorization`, `Cookie` and `X-Api-Key`. Secrets in a URL or a body stay where
they are; for some query parameters there is a warning. `--inline-secrets`
writes everything into the program.

`examples/` holds programs that the tool wrote for a few typical commands,
which CI keeps up to date and builds.

## The library

```mbt check
///|
test "read a command" {
  let text =
    #|curl https://api.example.com/v1/items \
    #|  -H "Authorization: Bearer $API_TOKEN" \
    #|  --json '{"name": "apple"}'
  let plan = @curl2mbt.parse(text).plan
  inspect(plan.http_method, content="POST")
  inspect(plan.url.authority(), content="api.example.com")
  // Variables stay references; nothing is expanded.
  assert_eq(plan.headers[0].value.env_names(), ["API_TOKEN"])
  // `--json` also sets two header fields.
  inspect(
    plan.headers.map(header => header.name).join(", "),
    content="Authorization, Content-Type, Accept",
  )
}

///|
test "write a program" {
  let plan = @curl2mbt.parse("curl -u user:pass https://example.com/").plan
  let emitted = plan.emit()
  assert_true(emitted.code.contains("@http.Client(\"https://example.com\")"))
  // The packages to import, and the variables the program reads.
  assert_true(emitted.imports.contains("moonbitlang/async/http"))
  assert_eq(emitted.environment, ["BASIC_AUTH"])
}

///|
test "write the command for another shell" {
  let text = "curl -H \"X-Key: %KEY%\" -d \"a=1&b=2\" https://example.com/"
  let plan = @curl2mbt.parse(text, shell=Cmd).plan
  inspect(
    plan.to_curl(shell=Posix),
    content="curl -H 'X-Key: '\"${KEY}\" --data-raw 'a=1&b=2' https://example.com/",
  )
}

///|
test "read a config file" {
  let text =
    #|# As curl -K reads it.
    #|url = "https://api.example.com/v1/items"
    #|header = "Accept: application/json"
    #|-u user:password
  let plan = @curl2mbt.parse_config(text).plan
  inspect(plan.headers[0].name, content="Accept")
  assert_true(plan.auth is Some(Basic(_)))
}

///|
test "what cannot be represented" {
  let text = "curl --digest -u user:pass https://example.com/{id} | jq ."
  let found = @curl2mbt.parse(text).diagnostics catch {
      CurlError(found) => found
    }
  inspect(
    found.map(item => item.render(source=text)).join("\n"),
    content=(
      #|error[unsupported-option] at 1:6: --digest is not supported
      #|error[url-globbing] at 1:28: curl expands {} and [] in a URL into several requests
      #|  help: replace placeholders by values; for literal braces or brackets use -g or percent-encode them
      #|error[shell-syntax] at 1:53: a pipeline is not part of the request
      #|  help: keep only the curl command
    ),
  )
}
```

`parse` reads the text of a command, for a POSIX shell or with `shell=Cmd` for
the prompt of Windows, and `parse_argv` a command that has been split into
arguments. `parse_config` reads a config file of curl, as `curl -K` does. All
give a `Parsed`: the `plan`, and warnings and notes about the
command. `RequestPlan::to_json` and `RequestPlan::from_json` keep plans in
JSON. Messages never repeat option values, which may hold passwords.

`RequestPlan::to_curl` writes the plan as a curl command for a POSIX shell or
cmd. Before it returns the text, it reads the text back and checks that curl
sends the same request; header fields that curl adds on its own may then be
written as options. What no command for the shell can say, such as bytes that
are not UTF-8 for cmd, raises `ToCurlError`.

`RequestPlan::emit` writes the program, or raises `EmitError` with every reason
why moonbitlang/async cannot make the request. The library itself has no
dependency and works on every backend; the programs run on native and wasm.

## What is read

| | |
|---|---|
| Shell | POSIX shell and bash words: quotes, `$'...'`, continued lines, comments, and `"$NAME"` or `"${NAME}"` as references to environment variables |
| Windows cmd | the prompt, not batch files: carets, quotes, continued lines, and `"%NAME%"` as a reference to an environment variable |
| Config files | what `-K` reads: an option on each line, with or without dashes, its value after blanks, `=` or `:`, in quotes with `\t`, `\n`, `\r` and `\v`, or without; comments; CR LF; values are literal |
| Method | `-X`, `-I`, `-G` |
| URL | http and https; `--url`, `--url-query`, `-g`, `--path-as-is`, user information; `--proto-default` with http or https; `--request-target` with visible ASCII characters, which the request line has instead of the path and query, also after redirects, as in curl |
| Header fields | `-H` with all its forms, also `-H @FILE` with a file of header lines, `-A`, `-e`, also with `;auto`, `-b` with cookies or a file of cookies, `-r` |
| Body | `-d`, `--data-ascii`, `--data-binary`, `--data-raw`, `--data-urlencode`, `--json`, any number of them, also from files with `@` and from the standard input with `@-` |
| Uploads | `-T` with a file, which becomes the last part of a URL that ends with `/`; with `--path-as-is`, `-T` and `--url-query` are rejected, because curl then normalizes the path anyway |
| Forms | `-F` with text, files (`@`, `<`), `;type=` and `;filename=`; `--form-string` |
| Authentication | Basic (`-u`), bearer tokens (`--oauth2-bearer`); `--netrc`, `--netrc-file` and `--netrc-optional` |
| How it is sent | `-L`, `--proto` and `--proto-redir`, `--location-trusted`, `--post301`, `--post302`, `--post303`, `--max-redirs`, `-k`, `-f`, `--fail-with-body`, `-m`, `--connect-timeout`, `--compressed` |
| Proxies | `-x` with an http or https proxy, through a tunnel that `CONNECT` makes: for https URLs, and with `-p` for all; `-U`, or the user and password in the proxy URL, which win over `-U` as in curl; `--proxy-basic` |
| Retries | `--retry`, `--retry-delay`, `--retry-max-time`, `--retry-all-errors`; `--retry-connrefused` only together with `--retry-all-errors` |
| Where the response goes | `-o`, `-O`, `--remote-name-all`, `--output-dir`, `--create-dirs`, `--no-clobber`, `--remove-on-error`, `--max-filesize`; the first of `-o` and `-O` counts, and a later one is reported; `--no-clobber` and `--remove-on-error` not together with `--retry`; `-C` with a number or, with a file, `-` |
| ETags | `--etag-compare` and `--etag-save` with the name of a file |
| Time conditions | `-z` with a date, read with the rules of curl, or the name of a file, after `-`, `=` or `+` |
| What is written after the body | `-w` with `%{http_code}`, `%{response_code}`, `%{content_type}`, `%{size_download}`, `%{num_redirects}`, `%{url_effective}`, `%{method}`, `%{scheme}`, `%{urlnum}`, `%{filename_effective}`, `%{redirect_url}`, `%{time_total}`, `%{time_starttransfer}`, `%{time_redirect}`, `%{speed_download}`, `%header{name}`, `%{stderr}`, `%{stdout}` and `%output{FILE}`, `%%` and the escapes of curl; `--stderr` |
| Variables | `--variable` with `name=value` or `%NAME`, which stays a reference to the environment variable; `--expand-` before any option that takes a value, with `{{name}}` and the functions `trim`, `json`, `url`, `b64` and `64dec` |
| Reported as without effect on the request | options about headers in the output, progress and connection reuse |

Everything else is rejected: the other options of curl 8.19.0, `-K` inside a
command, the standard input other than for data, reading it twice or with `--retry`, which sends the body again, header fields and cookies from the standard input, forms inside
forms, several URLs, variables in URLs and file names, pipelines, redirections
and substitutions, other protocols, header lines that change how the message is
framed, and URLs that clients read differently.

In config files, lines that curl reads otherwise than they look are rejected:
blanks before the option, a value that goes on after a blank without quotes,
text after the closing quote, a quote that is not closed, and CR, vertical
tabs or form feeds inside a line. So are lines that end with CR LF and have
only blanks, or nothing after the option, because curl 8.19 takes the CR into
the option where later versions do not.

Of proxies, SOCKS proxies, proxies at IPv6 addresses, `--noproxy` and the
other proxy options are rejected, and so is a request that curl would send to
the proxy as it is: an http URL without `-p`, or `-L` without `-p`, which can
lead to one. So is an empty user name and password, which some versions of curl
send and others do not.

Of variables, those that curl would replace with nothing are rejected, and so
are variables from files, defaults for environment variables, ranges of bytes,
functions on environment variables, and `\{{` and `{{` without `}}`, which
versions of curl read differently. Braces around what is not a name stay as
they are, with a warning, as curl leaves them.

Three things differ from a shell on purpose. An unset variable is an empty string
to a shell; here it stays a reference, and whoever sends the request decides.
Unquoted `*`, `?` and `[` are taken literally, with a warning, since no file
names are known. Two `\u` escapes that are the halves of a surrogate pair, as
Chrome writes them, are read as one character, with a warning.

For cmd, `%NAME%` stays a reference in the same way, and its value is used as it
is, while cmd would give a meaning to quotes and `&` in it. `%C3%A9` is taken for
percent-encoding and not for a variable named `C3`. Characters outside ASCII are
UTF-8, where curl for Windows may use the code page of the system. All of this
comes with a warning where it can matter.

## What programs do

A program writes the body of the response to the standard output, as curl does,
or to the file that `-o` or `-O` names, which it replaces. With `-f` a status of
400 or more ends the program before anything is written; with `--fail-with-body`
after the body is written. `-i` and `-I` do not put the header lines in the file.
What `-w` asks for comes after the body; with `-f` it is written before the
program ends, with a `%{size_download}` of 0, as curl does.

With `-C N`, or `-C -` and the size of the output file when the program
runs, the program asks for the rest of the file with `Range: bytes=N-`, also
after redirects, and appends the body, as curl 8.19 does: it makes the file
before the request, takes a 416 as a file that is complete, also with `-f`,
appends all of a response whose Content-Range has no number, and fails with
the message of curl for any other response without the part it asked for,
unless the response is exactly as long as the part that is there. `-C 0`,
and `-C -` with a file that is missing or empty, download the whole file.
curl refuses `-C` with `-r`, `--remove-on-error`, `--no-clobber`, `-d` and
`-F`; with `-T`, `-I`, `--retry`, `-z` and `--max-filesize` it is rejected.

With `--no-clobber` a file that exists stays, and the body goes to the first of
`NAME.1` to `NAME.100` that does not exist, as curl does on Linux, where a
directory counts as a file that exists. With `--remove-on-error` the file that
`--fail-with-body` wrote is removed when the program fails; programs write a
file only after the whole body has arrived, so there is never a part of one.
With `--max-filesize` a response that is larger, by its Content-Length, also
of `-I`, or by what arrives, ends the program before anything of the body is
written; curl 8.22 writes the first bytes of a response without a
Content-Length before it stops. The size takes the units of curl, `k` for
1024 bytes up to `p`, and is at most 2^53 bytes here.

With `--retry` it sends the request again after a timeout of `-m`, or after a
status of 408, 429, 500, 502, 503, 504, 522 or 524, as curl does: it waits one
second, twice as long each time, or what `--retry-delay` says, or longer if
`Retry-After` asks for it in seconds; a date there ends the program with an
error. Like curl, it writes the body of each attempt to the standard output, and
only the last one stays in a file. `-m` limits each attempt.
`--connect-timeout` limits the making of each connection, also after a
redirect: the TCP connection, the `CONNECT` of a proxy and the TLS handshake,
as curl counts them. A timeout is sent again by `--retry`, as in curl. Without
the option curl gives up after 300 seconds, and programs wait as long as the
system does.
With `--etag-compare` the program reads the file when it runs and sends its
text, without line breaks, in If-None-Match after the other fields, as curl
does: `""` if there is no such file or it is empty, and no field if it has only
line breaks and blanks. A control character in it ends the program with an
error. With `--etag-save` it makes the file before the request, with the
directories that `--create-dirs` asks for, and keeps what is in it. After each
response with a status from 200 to 399, also of a redirect, it writes the ETag
there, without the blanks around it, and a line break. Where a response has
several ETag fields, curl writes the last one, and programs all of them, joined
with commas, as moonbitlang/async gives them.
With `-z` the program sends If-Modified-Since, If-Unmodified-Since for `-z -`
or Last-Modified for `-z =`, with the date of the command or the time the file
was last modified when the program runs; without such a file there is no
condition, as in curl, which takes what it cannot read as a date for a file.
Like curl, a program answers 304 itself, with no body and no file from `-o`,
when Last-Modified of the last response shows that the condition is not met,
unless `-f` fails first. It reads Last-Modified with the rules of curl and
the time zones GMT, UT, UTC and Z or a numeric offset; curl knows more names.
`-z` with a date before 1970, together with `-r`, and together with a header
line for the same field are rejected.
With `-H @FILE` the program reads the file when it runs and takes its lines
as curl does: it skips empty lines and lines that start with `#`, and lines
without a colon unless they are `Name;`. A field of the file replaces or
removes one that curl adds on its own, such as Accept or the Content-Type of
`-d`, and Authorization and Cookie of the file go only to the first host,
unless `--location-trusted` sends them to every host, as in curl. A field that
the command sets too, which curl would send twice, a field that occurs twice
in the files, a line that starts with a blank or has a control character,
such as the CR of a CR LF, which curl on Linux would send, and the fields
Host, Connection, Content-Length, Transfer-Encoding, Upgrade, TE, Expect with
a value and `User-Agent:` end the program with an error.
With `-b FILE`, a value without `=`, the program reads the file of cookies
in the format of Netscape when it runs and sends the cookies that curl 8.19
would send, before those of `-b NAME=VALUE`: those whose domain, path and
`secure` match the URL and that have not expired, in the order of curl, by
the length of the path, of the domain and of the name, and then the newer
first. A file that cannot be read has no cookies, as in curl. Lines of
`Set-Cookie:` in the file, more than 150 cookies or a Cookie field longer than
curl sends end the program with an error, and so does a control character in
a cookie that is sent. A header line for Cookie beside a file of cookies is
rejected, because curl would send two Cookie fields.
With `--netrc`, `--netrc-file` or `--netrc-optional`, the program reads the
.netrc file before each request, as curl 8.19 reads it, and sends the login
and password of the entry for the host of the request, or of `default`, as
Basic authentication. A user in the URL is the login to look for, sent with
an empty password, or that of the URL, if the file has none for it; with
`--netrc-optional` a URL with a password keeps curl from looking at all. A
missing file ends the program with an error, unless `--netrc-optional` names
none, and so does a broken one without `--netrc-optional`. `--netrc` reads
the file that the environment variable NETRC names, or else `.netrc` in HOME,
or in USERPROFILE without HOME, and `_netrc` there if `.netrc` is missing
and the environment variable OS is `Windows_NT`; curl on Linux takes the home
directory from the system if HOME is not set. After a redirect the program
looks for the new host, as curl does. `-u`, a header line for Authorization
and `--oauth2-bearer` leave the file out, as in curl; `-L` with a user in the
URL, `--location-trusted` and `-H @FILE` are rejected with a .netrc file.
curl 8.22 reads .netrc files with a new parser, which differs from that of
curl 8.19 in some cases: for a user of the URL, 8.19 takes the password of a
later entry for the host with another login, and 8.19 on x86 ends a token at
a byte from 0x80 on, which makes a login that is not ASCII a syntax error.
Files that the command names are read when the program runs, relative to where
it runs, and held in memory. So is the standard input of `@-`, all of it,
before the request; as with a proxy, such programs are for native and wasm,
where moonbitlang/async has a standard input. curl for Windows reads it as
text for `--json`, without the CR of each CR LF, where programs keep every
byte, as curl does elsewhere. The boundary of a form is one that occurs in none of
its parts.

With `-L` it follows redirects as curl does: what becomes of the method and the
body after each status, which header fields are kept, and no credentials for
another host, unless `--location-trusted` sends them to every host. After a 301,
302 or 303 a POST becomes a GET without its body, unless `--post301`,
`--post302` or `--post303` keeps it, as in curl; an upload is sent again after
a 301 or 302. A redirect it cannot resolve with certainty ends the program with
an error.
With `-e` that ends with `;auto` the Referer after each redirect is the URL that
redirected, without its fragment, as in curl; a header line for Referer wins
over it, also as in curl, and a variable at the end of `-e` is rejected,
since it could end with `;auto`.
`--proto` and `--proto-redir` are read as curl 8.19 reads them; a program
ends with an error at a redirect to http or https that they do not allow,
as curl does, and a command whose URL `--proto` does not allow is rejected,
since curl makes no request. `--proto-default` takes the place of the
scheme that curl guesses for a URL without one.

Plans that moonbitlang/async 0.22 cannot send as they are get no program:
methods other than GET, HEAD, POST, PUT, DELETE, OPTIONS, TRACE and PATCH,
a header field that occurs twice, `Host`, `Upgrade`, `TE` other than `trailers`,
no User-Agent at all, IPv6 addresses in URLs, and `-L` together with `-b`.

Programs differ from curl in this:

- Unless the command sets them, User-Agent and Accept-Encoding are those of
  moonbitlang/async. It asks for gzip and decompresses it.
- A variable that is not set is an error, where a shell takes an empty string.
- `-I` and `-i` do not print the header fields of the response.
- There is no `Expect: 100-continue`, which curl adds to large bodies.
- Certificates are checked by the TLS library of the system, which may trust
  others than curl does.
- curl takes a proxy from environment variables such as `https_proxy` when the
  command has no `-x`; programs do not.
- The `CONNECT` request to a proxy has the Host and User-Agent of
  moonbitlang/async, unless the command sets a User-Agent, and no
  `Proxy-Connection`. On the JavaScript backend moonbitlang/async ignores the
  proxy, so programs with one are for native and wasm.
- `%output{FILE}` and `%output{>>FILE}` make the file anew or append to it,
  and a name that cannot be opened leaves the text where it went, as in
  curl. curl for Windows opens these files, and that of `--stderr`, as text,
  so that each line break becomes CR LF; programs write the bytes as they
  are. `--stderr FILE` makes the file before anything else and gets what
  `%{stderr}` writes, and `-` is the standard output; the errors of the
  program itself still go to the standard error.
- `%header{name}` writes the value of the field, and where the last
  response has several fields of that name, programs write all their values
  joined with commas, as moonbitlang/async gives them, where curl writes the
  first. `%{redirect_url}` ends the program with an error for a redirect
  that it cannot resolve with certainty.
- `%{url_effective}` is rejected for a URL with a fragment, and a program
  that writes it stops at a redirect with a fragment, because curl writes the
  fragment.
- Programs measure `%{time_total}`, `%{time_starttransfer}`,
  `%{time_redirect}` and `%{speed_download}` with the clock of
  moonbitlang/async, which counts milliseconds, so the last three digits of
  a time are always `000` where curl counts microseconds. A program starts
  its clock when it starts the request, after it has read files and
  variables, and again for each retry, and `%{time_starttransfer}` ends when
  the head of the last response has been read, where curl ends it at its
  first byte. `%{speed_download}` counts the body of the last response over
  the time since its request started, at least one millisecond. The times of
  name lookup, connecting, TLS and the upload are rejected, since
  moonbitlang/async does all of that inside one call.

## How it is checked

- `moon test` on wasm, wasm-gc, js and native.
- `tools/compare.py` runs command lines through the installed curl against a
  local server and compares what arrives with the plan, and runs texts through
  bash and compares the arguments. Listed and random cases; CI runs it with the
  curl and bash of Ubuntu 26.04. Not compared: the User-Agent curl sends by
  default, Host unless the command sets it, and blanks around header values.
  Config files go to `curl -K` in the same way, listed and random ones.
  What `--to-curl posix` writes for each command goes through bash and curl
  again, and the request must be the same.
- `tools/compare_programs.py` builds the programs for a list of commands, runs
  them and curl against local servers, and compares the requests, the output and
  whether the run succeeds, also through a local proxy that tunnels. CI does
  this on native and wasm, on Linux. With TLS
  only `-k` and the rejection of a self-signed certificate are compared, with
  HTTP/1.1 only.
- `tools/compare_cmd.py` gives texts to the prompt of cmd.exe with the curl.exe
  of Windows and compares what arrives with the plan, also for what
  `--to-curl cmd` writes. Listed and random cases of ASCII characters; CI runs
  it on Windows.
- `tools/examples.py --check` fails if a program in `examples/` is not what the
  tool writes now; CI also builds them on native and wasm.

## Status

Implemented: all of the above. Not planned: requests that are not HTTP, and batch
files.

## License

Apache-2.0. The list of options in `options_table.mbt` was made from the output
of `curl --help all`; no code of curl or of another converter is used.
