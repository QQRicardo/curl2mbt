"""Compares the programs curl2mbt emits with curl.

    python3 tools/compare_programs.py TARGET CLI...

Builds the program for each command in `CASES` for TARGET (native or wasm),
runs it and curl against a server on 127.0.0.1, and compares the requests that
arrive, the output and whether the run succeeds. Needs a recent curl, moon, and
for the https case openssl.

Differences that are left out on purpose: the User-Agent curl sends by default,
Accept-Encoding unless the command sets it, the order of header fields, and
blanks around their values.
"""

import glob
import json
import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import urllib.parse

TARGET = sys.argv[1]
CLI = sys.argv[2:]
CURL = shutil.which("curl")
MOON = shutil.which("moon")
ASYNC = "moonbitlang/async@0.22.10"
SECRETS = {
    "TOKEN": "t0k en", "A": "x=y", "BEARER_TOKEN": "sec ret", "BASIC_AUTH": "u:p\u00e9",
    "COOKIE": "c=1; d=2", "X_API_KEY": "k\u00e9y", "BASIC_CREDENTIALS": "dTpw",
    "AUTHORIZATION_VALUE": "v", "BEARER_TOKEN_2": "other", "PROXY_AUTH": "uA:p:",
    # The file of --netrc.
    "NETRC": "netrc", "NETRC_URL_PASSWORD": "pw",
}

# Each case is a command line, or a text for a POSIX shell; with the codes of
# the reasons if it must be rejected.
# What programs and curl get on the standard input.
STDIN = b"from stdin \xe9\r\nx&y=z\0\n"

CASES = [
    ["U"],
    ["-d", "@-", "U"],
    ["--data-binary", "@-", "U"],
    ["--data-urlencode", "q@-", "U"],
    ["--data-urlencode", "@-", "U"],
    ["--json", "@-", "U"],
    ["-d", "a=1", "-d", "@-", "U"],
    (["-d", "@-", "--data-binary", "@-", "U"], ["conflicting-options"]),
    (["--retry", "1", "-d", "@-", "U"], ["conflicting-options"]),
    ["U/a/../b?x=1&y=%20#f"],
    ["U/a|b\"<>^`c"],
    ["-g", "U/{a}?[b]"],
    ["-I", "U"],
    ["-X", "DELETE", "U"],
    ["-X", "OPTIONS", "U"],
    ["-X", "TRACE", "U"],
    ["-X", "PATCH", "-d", "x", "U"],
    ["-X", "GET", "-d", "x", "U"],
    ["-X", "POST", "U"],
    ["-X", "PUT", "-d", "", "U"],
    ["-d", "a=1", "-d", "b=2", "U"],
    ["--data-binary", "line\n\"quoted\" \\x41 \\{y}\n  #|\ttab\r\n", "U"],
    ["--data-binary", "first\n\nlast\n", "U"],
    ["--json", '{"a": "\u00e9 \U0001f600", "b": "\\u0041"}', "U"],
    ["--data-raw", "\x01\x7f\u00ad\u200e\u202e\ufeff$\\", "U"],
    ["--data-raw", "x" * 20000, "U"],
    ["--data-urlencode", "a=b c&d", "-G", "U/q?z"],
    ["-H", "X: a \"b\" \\ \\{c} \u00e9", "-H", "Y;", "U"],
    ["-H", "Accept:", "-A", "agent/1", "-e", "http://r/", "U"],
    ["-H", "Content-Type:", "-d", "x", "U"],
    ["-H", "TE: trailers", "-H", "Connection: close", "U"],
    ["-H", "Expect:", "-d", "x", "U"],
    ["-u", "u:p\u00e9", "U"],
    ["--oauth2-bearer", "sec ret", "U"],
    ["-H", "Authorization: Bearer sec ret", "-H", "X-Api-Key: k\u00e9y", "U"],
    ["-H", "Authorization: Basic dTpw", "U"],
    ["-H", "@hdr", "-d", "x", "U"],
    ["-b", "jar", "U/p/q/r"],
    ["-L", "--proto", "=http", "U/r/302?to=//HOSTV/x"],
    ["-L", "-e", ";auto", "U/r/302?to=/r/301%3Fto%3D/t"],
    ["-L", "-e", "http://first/;auto", "U/r/302?to=//HOSTV/x"],
    ["-e", "x;auto", "U"],
    ["-L", "-e", "a;b", "U/r/302?to=/t"],
    ["-L", "-e", ";auto", "-H", "Referer: c", "U/r/302?to=/t"],
    ["-L", "-e", ";auto", "U/r/302?to=/t#f"],
    ["-L", "--proto-redir", "=https", "U/r/302?to=/t"],
    ["-L", "--proto", "-https", "--proto-redir", "-http", "U/r/302?to=/t"],
    ["--proto-default", "http", "HOSTV/x"],
    ["--proto-default", "https", "-k", "HOSTS/x"],
    (["--proto", "=https", "U"], ["disabled-protocol"]),
    ["-w", "a%output{wo}b%{http_code}%output{>>wo}c%{stdout}d", "U"],
    ["-w", "x%output{>>old}y%{stderr}z", "U"],
    ["-w", "%output{exists}x%output{}y", "U"],
    ["--stderr", "err", "-w", "a%{stderr}b%output{wo}c%{stderr}d", "U"],
    ["--stderr", "-", "-w", "%{stderr}x", "U"],
    ["--stderr", "err", "U"],
    ["-f", "--stderr", "err", "-w", "%{stderr}%{http_code}", "U/s/404"],
    ["-b", "jar", "U/"],
    ["-b", "jar", "-b", "c=1; d=2", "U/px?a=b"],
    ["-b", "nofile", "U"],
    ["-b", "jar", "-b", "jar2", "U/p"],
    ["-b", "jar2", "-H", "@hdr", "S/p"],
    ["-H", "@hdr", "-H", "@hdr2", "-A", "agent", "U"],
    ["-H", "@hdr2", "-L", "U/r/302?to=//HOSTV/x"],
    ["-H", "@hdr2", "--location-trusted", "U/r/302?to=//HOSTV/x"],
    ["-H", "@hdr2", "-L", "-d", "x", "U/r/303?to=/t"],
    ["-H", "Authorization: token v", "U"],
    ["-b", "c=1; d=2", "U"],
    ["-r", "0-3", "U"],
    ["--compressed", "U/gzip"],
    ["--compressed", "-H", "Accept-Encoding: br", "U/gzip"],
    ["-f", "U/status/404"],
    ["-f", "U/status/204"],
    ["U/status/500"],
    ["-m", "20", "U"],
    ["-m", "0.5", "U/slow"],
    ["-k", "S/secure"],
    ["S/secure"],
    # Redirects
    ["-L", "U"],
    ["-L", "U/r/302?to=/t"],
    ["-L", "-d", "x", "U/r/301?to=/t"],
    ["-L", "-d", "x", "U/r/302?to=/t"],
    ["-L", "-d", "x", "U/r/303?to=/t"],
    ["-L", "-d", "x", "U/r/300?to=/t"],
    ["-L", "-d", "x", "U/r/307?to=/t"],
    ["-L", "-d", "x", "U/r/308?to=/t"],
    ["-L", "-X", "PUT", "-d", "x", "U/r/302?to=/t"],
    ["-L", "-X", "POST", "-d", "x", "U/r/303?to=/t"],
    ["-L", "-X", "GET", "-d", "x", "U/r/301?to=/t"],
    ["-L", "-X", "DELETE", "U/r/302?to=/t"],
    ["-L", "-I", "U/r/302?to=/t"],
    ["-L", "--json", "{}", "U/r/302?to=/t"],
    ["-L", "-H", "Content-Type: a/b", "-d", "x", "U/r/302?to=/t"],
    ["-L", "-d", "", "-H", "Content-Type;", "U/r/302?to=/t"],
    ["-L", "-u", "u:p\u00e9", "-d", "x", "U/r/307?to=V/t"],
    ["-L", "-u", "u:p\u00e9", "U/r/302?to=/t"],
    ["-L", "--oauth2-bearer", "sec ret", "U/r/302?to=V/t"],
    ["-L", "-H", "Cookie: c=1; d=2", "-H", "X-Api-Key: k\u00e9y", "U/r/302?to=V/t"],
    ["-L", "-H", "Cookie: c=1; d=2", "U/r/302?to=V/r/302%3Fto=U/t"],
    ["-L", "-A", "agent", "-e", "ref", "-r", "0-1", "U/r/302?to=V/t"],
    ["-L", "U/r/302?to=t"],
    ["-L", "U/r/302?to=./t/./x"],
    ["-L", "U/r/302?to=../../t"],
    ["-L", "U/r/302?to=%3Fq=1"],
    ["-L", "U/r/302?to=V"],
    ["-L", "U/r/302?to=V%3Fz"],
    ["-L", "U/r/302?to=//HOSTV/x"],
    ["-L", "U/r/302?to=/t%23frag"],
    ["-L", "U/r/302?to=/t%3F"],
    ["-L", "U/r/302?to=/%252e%252e/t//u/.."],
    ["-L", "U/r/302?to="],
    ["-L", "U/r/304"],
    ["-L", "U/loop"],
    ["-L", "--max-redirs", "0", "U/r/302?to=/t"],
    ["-L", "--max-redirs", "2", "U/loop"],
    ["-L", "--max-redirs", "0", "U"],
    ["-L", "-f", "U/r/302?to=/status/404"],
    ["--location-trusted", "-u", "u:pé", "U/r/302?to=V/t"],
    ["-L", "--location-trusted", "-H", "Cookie: c=1; d=2", "-H", "X-Api-Key: kéy", "U/r/302?to=V/t"],
    ["-L", "--location-trusted", "--no-location-trusted", "-u", "u:pé", "U/r/302?to=V/t"],
    ["-L", "--post301", "-d", "x", "U/r/301?to=/t"],
    ["-L", "--post301", "-d", "x", "U/r/302?to=/t"],
    ["-L", "--post302", "-d", "x", "U/r/302?to=/t"],
    ["-L", "--post303", "-F", "a=1", "U/r/303?to=/t"],
    ["-L", "--post301", "--post302", "--post303", "--json", "{}", "U/r/301?to=/r/302%3Fto=/r/303%253Fto=/t"],
    ["-L", "--post303", "-T", "f", "U/r/303?to=/t"],
    ["-L", "--post303", "-X", "PUT", "-d", "x", "U/r/303?to=/t"],
    ["-L", "--post301", "-w", "[%{method}][%{num_redirects}]", "-d", "x", "U/r/301?to=/t"],
    ["--post301", "-d", "x", "U/r/301?to=/t"],
    ["-L", "U/r/302?to=javascript:1"],
    # Files and forms
    ["-d", "@f", "U"],
    ["--data-binary", "@f", "-X", "PUT", "U"],
    ["--json", "@f", "--json", "x", "U"],
    ["-d", "a=1", "--data-urlencode", "n@f", "--data-urlencode", "n@empty", "U"],
    ["--data-urlencode", "@f", "U"],
    ["-d", "@missing", "U"],
    ["-F", "a=1", "-F", "b=\u00e9 \"x\"", "U"],
    ["-F", "a\n\"\u00e9=b;type=text/html;filename=\"x;\\\"\u202e\"", "U"],
    ["-F", "a=@f", "-F", "b=<f", "-F", "c=@empty;filename=p.png", "U"],
    ["-F", "a=@missing", "U"],
    ["--form-string", "a=@f;", "--form-string", "b=--------------------------form", "U"],
    ["-F", "a=1", "-H", "Content-Type: multipart/form-data", "-X", "PUT", "U"],
    ["-T", "f", "U/up/"],
    ["-T", "f", "-X", "POST", "--url-query", "a=b c", "U/up"],
    ["-T", "missing", "U/up"],
    ["-L", "-T", "f", "U/r/301?to=/t"],
    ["-L", "-T", "f", "U/r/302?to=/t"],
    ["-L", "-T", "f", "U/r/303?to=/t"],
    ["-L", "-T", "f", "U/r/307?to=V/t"],
    ["-L", "-T", "f", "-X", "POST", "U/r/303?to=/t"],
    ["-L", "-F", "a=@f", "U/r/307?to=V/t"],
    ["-L", "-F", "a=@f", "U/r/302?to=/t"],
    ["-L", "-d", "@f", "U/r/308?to=/t"],
    ["-L", "-d", "@f", "U/r/303?to=/t"],
    # Output
    ["-o", "out", "U"],
    ["-o", "old", "U/empty"],
    ["-o", "-", "U"],
    ["-o", "sub/out", "U"],
    ["--create-dirs", "-o", "sub/deeper/out", "U"],
    ["-o", "exists", "U"],
    ["-O", "U/x/a%20b.txt?q=1"],
    ["-O", "U/x/"],
    ["-O", "U"],
    ["--output-dir", "exists", "-O", "U/x/f.txt"],
    ["--output-dir", "nodir", "-o", "out", "U"],
    ["--output-dir", "nodir", "--create-dirs", "-O", "U/f.txt"],
    ["-f", "-o", "out", "U/status/404"],
    ["-f", "-o", "old", "U/status/404"],
    ["--fail-with-body", "-o", "out", "U/status/404"],
    ["--fail-with-body", "U/status/404"],
    ["-f", "--fail-with-body", "U/status/500"],
    ["-o", "out", "U/status/404"],
    ["-L", "-o", "out", "U/r/302?to=/t"],
    ["-O", "-o", "b", "U/x/a"],
    ["--remote-name-all", "-o", "x", "U/y"],
    ["--remote-name-all", "--no-remote-name", "U/y"],
    ["-O", "--no-remote-name", "U/y"],
    # Write-out
    ["-w", "[%{http_code}][%{response_code}][%{content_type}][%{size_download}][%{url_effective}][%{method}]\\n", "U/a?q=1"],
    (["-w", "%{url_effective}", "U/a#f"], ["unsupported-value"]),
    ["-w", "%%|%x|\\t|\\\\|\\x|%{stderr}to err%{stdout}|%{num_redirects}", "-d", "x", "U"],
    ["-L", "-w", "[%{num_redirects}][%{url_effective}][%{method}][%{http_code}]", "-d", "x", "U/r/302?to=/t"],
    ["-L", "-w", "[%{num_redirects}][%{url_effective}][%{method}]", "-d", "x", "U/r/307?to=/t%3Fz=1"],
    ["-L", "-w", "[%{num_redirects}][%{url_effective}]", "U"],
    ["-f", "-w", "[%{http_code}][%{size_download}]", "U/status/404"],
    ["--fail-with-body", "-w", "[%{http_code}][%{size_download}]", "U/status/404"],
    ["-I", "-w", "[%{size_download}][%{method}]", "U"],
    ["-o", "out", "-w", "[%{size_download}]", "U"],
    ["-w", "[%{scheme}][%{urlnum}][%{filename_effective}][%{redirect_url}][%header{etag}][%header{X-None}]", "U/a?etag=%22e%22"],
    ["-w", "[%{redirect_url}][%header{location}]", "U/r/302?to=/t%3Fx=1%23frag"],
    ["-w", "[%{redirect_url}]", "U/r/301?to=../x/./y"],
    ["-w", "[%{redirect_url}]", "U/r/307?to=V/t"],
    ["-w", "[%{redirect_url}]", "U/r/304"],
    ["-w", "[%{redirect_url}]", "U/status/200?etag=x"],
    # -C
    ["-C", "3", "-o", "old", "U/bytes"],
    ["-C", "-", "-o", "old", "U/bytes"],
    ["-C", "-", "-o", "tag", "U/bytes"],
    ["-C", "-", "-o", "new", "U/bytes"],
    ["-C", "-", "-o", "empty", "U/bytes"],
    ["-C", "4", "U/bytes"],
    ["-C", "4", "-o", "x", "U/bytes?norange"],
    ["-C", "10", "-o", "y", "U/bytes?norange"],
    ["-f", "-C", "-", "-o", "old", "U/bytes"],
    ["-f", "-C", "3", "-o", "old", "U/status/404"],
    ["-C", "3", "-o", "old", "U/status/404"],
    ["-L", "-C", "2", "U/r/302?to=/bytes"],
    ["--create-dirs", "-C", "3", "-o", "d/e", "U/bytes"],
    ["-C", "0", "-o", "old", "U/bytes"],
    (["-C", "3", "-r", "1-2", "U"], ["conflicting-options"]),
    (["-C", "3", "-d", "x", "U"], ["conflicting-options"]),
    (["-C", "-", "U"], ["unsupported-option"]),
    (["-C", "x", "U"], ["unsupported-value"]),
    # .netrc files
    ["--netrc-file", "nrc1", "U"],
    ["--netrc", "U"],
    ["--netrc-optional", "U"],
    ["--netrc-file", "nrc2", "U"],
    ["--netrc-file", "nrc3", "http://u@HOSTV/x"],
    ["--netrc-file", "nrc3", "http://u:pw@HOSTV/x"],
    ["--netrc-optional", "--netrc-file", "nrc3", "http://u@HOSTV/x"],
    ["--netrc-optional", "--netrc-file", "nrc1", "http://u:p%C3%A9@HOSTV/x"],
    ["--netrc-optional", "--netrc-file", "nrc4", "U"],
    ["--netrc-file", "nrc4", "U"],
    ["--netrc-file", "nrc5", "U"],
    ["--netrc-file", "nrc6", "U"],
    ["--netrc-optional", "--netrc-file", "missing", "U"],
    ["-L", "--netrc-file", "nrc1", "U/r/302?to=//HOSTV/x"],
    ["-u", "u:p\u00e9", "--netrc-file", "nrc1", "U"],
    (["-L", "--netrc", "http://u@HOSTV/x"], ["unsupported-option"]),
    (["--location-trusted", "--netrc", "U"], ["unsupported-option"]),
    # Times differ from run to run: the comparison takes what is in <> as
    # a number of that form, and [] as it is.
    ["-w", "<%{time_total}><%{time_starttransfer}><%{speed_download}>[%{time_redirect}]", "U"],
    ["-L", "-w", "<%{time_total}><%{time_redirect}><%{speed_download}>[%{num_redirects}]", "U/r/302?to=/t"],
    ["-L", "-d", "x", "-w", "<%{time_starttransfer}>%{stderr}<%{time_total}>", "U/r/303?to=/t"],
    (["-w", "%{time_connect}", "U"], ["unsupported-value"]),
    (["-w", "%{size_upload}", "-d", "x", "U"], ["unsupported-value"]),
    ["-L", "-w", "[%{scheme}][%{redirect_url}][%header{etag}]", "U/r/302?to=/t%3Fetag=%2522f%2522&etag=%22r%22"],
    ["-o", "out", "-w", "[%{filename_effective}]", "U"],
    ["--no-clobber", "-o", "old", "-w", "[%{filename_effective}]", "U"],
    ["--output-dir", "exists", "-O", "-w", "[%{filename_effective}]", "U/x/f.txt"],
    ["-f", "-o", "out", "-w", "[%{filename_effective}][%{redirect_url}][%header{etag}]", "U/status/404?etag=%22n%22"],
    ["-k", "-w", "[%{scheme}]", "S/"],
    (["-w", "%output{f", "U"], ["unsupported-value"]),
    # Proxies
    ["-p", "-x", "P", "U/a?b=1"],
    ["-p", "-x", "HOSTP", "U/a"],
    ["-p", "-x", "http://u%41:p%3a@HOSTP", "U/a"],
    ["-p", "-x", "P", "-U", "uA:p:", "-A", "agent", "-d", "x", "U/a"],
    (["-p", "-x", "P", "-U", ":", "U/a"], ["unsupported-value"]),
    ["-p", "-x", "P", "-L", "U/r/302?to=V/t"],
    ["-p", "-x", "P", "-f", "U/status/404"],
    ["-p", "-x", "P", "http://127.0.0.1:1/"],
    ["-k", "-x", "P", "S/"],
    ["-k", "-x", "P", "-L", "-p", "S/"],
    ["-x", "", "U/direct"],
    (["-x", "P", "U"], ["proxy-without-tunnel"]),
    (["-x", "P", "-L", "-k", "S/"], ["proxy-without-tunnel"]),
    (["-x", "socks5://HOSTP", "-p", "U"], ["unsupported-proxy"]),
    (["-x", "http://[::1]:1", "-p", "U"], ["unsupported-proxy"]),
    # Connect timeouts: Z takes connections and never answers.
    ["--connect-timeout", "2", "U/a"],
    ["--connect-timeout", "0.5", "-k", "Z/"],
    ["--connect-timeout", "0.5", "-p", "-x", "http://HOSTZ", "U/a"],
    ["--connect-timeout", "2", "-p", "-x", "P", "U/a"],
    ["-L", "--connect-timeout", "2", "U/r/302?to=V/t"],
    ["--retry", "1", "--retry-delay", "0.2", "--connect-timeout", "0.3", "-k", "Z/"],
    ["--connect-timeout", "0", "U/a"],
    (["--connect-timeout", "1e3", "U"], ["unsupported-value"]),
    # ETags: etag= in the query makes the server send one.
    ["--etag-compare", "tag", "U"],
    ["--etag-compare", "tags", "U"],
    ["--etag-compare", "missing", "U"],
    ["--etag-compare", "empty", "U"],
    ["--etag-compare", "blank", "U"],
    ["-L", "--etag-compare", "tag", "U/r/302?to=V/t"],
    ["--etag-save", "new", "U/a?etag=%22e1%22"],
    ["--etag-save", "new", "U/a?etag=%20%20W/%22w%22%20"],
    ["--etag-save", "new", "U/a"],
    ["--etag-save", "old", "U/a"],
    ["--etag-save", "old", "U/status/404?etag=%22no%22"],
    ["--etag-save", "old", "U/status/304?etag=%22yes%22"],
    ["--etag-save", "old", "U/status/204?etag=%22yes%22"],
    ["-f", "--etag-save", "new", "U/status/500?etag=%22no%22"],
    ["--etag-save", "new", "U/r/302?to=/t&etag=%22r%22"],
    ["-L", "--etag-save", "new", "U/r/302?to=/t&etag=%22r%22"],
    ["-L", "--etag-save", "new", "U/r/302?to=/t%3Fetag=%2522t%2522&etag=%22r%22"],
    ["-I", "--etag-save", "new", "U/a?etag=%22h%22"],
    ["--etag-save", "nodir/e", "U/a?etag=%22e%22"],
    ["--create-dirs", "--etag-save", "nodir/e", "U/a?etag=%22e%22"],
    ["--etag-compare", "tag", "--etag-save", "tag", "U/a?etag=%22t2%22"],
    ["--retry", "1", "--retry-delay", "0.2", "--etag-save", "new", "U/flaky/503/1?etag=%22f%22"],
    (["--etag-save", "-", "U"], ["unsupported-value"]),
    (["--etag-compare", "tag", "-H", "If-None-Match: x", "U"], ["duplicate-header"]),
    # Time conditions: lm= in the query makes the server send Last-Modified.
    ["-z", "1 Jan 2000", "-w", "[%{http_code}][%{size_download}]", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "1 Jan 1990", "-w", "[%{http_code}][%{size_download}]", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "Sun, 06 Nov 1994 08:49:37 GMT", "-w", "[%{http_code}]", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "-1 Jan 1990", "-w", "[%{http_code}]", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "-1 Jan 2000", "-w", "[%{http_code}]", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "=1 Jan 2000", "-w", "[%{http_code}]", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "1 Jan 2000", "-o", "out", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "1 Jan 2000", "-o", "old", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "1 Jan 1990", "-o", "old", "U/a?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-f", "-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/status/404?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["--fail-with-body", "-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/status/404?lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/r/302?to=/t&lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-L", "-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/r/302?to=/t&lm=Sun,%2006%20Nov%201994%2008:49:37%20GMT"],
    ["-L", "-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/r/302?to=/t%3Flm=Sun,%252006%2520Nov%25201994%252008:49:37%2520GMT"],
    ["-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/a?lm=Sunday,%2006-Nov-94%2008:49:37%20GMT"],
    ["-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/a?lm=Sun%20Nov%20%206%2008:49:37%201994"],
    ["-z", "1 Jan 2000", "-w", "[%{http_code}]", "U/a?lm=whenever"],
    ["-z", "6 Nov 1994 08:49:37 PST", "U/a"],
    ["-z", "19941106", "U/a"],
    ["-z", "f", "U/a"],
    ["-z", "-f", "-w", "[%{http_code}]", "U/a?lm=Sun,%2006%20Nov%202095%2008:49:37%20GMT"],
    ["-z", "missing", "U/a"],
    ["-z", "1994-11-06", "U/a"],
    (["-z", "1 Jan 1969", "U"], ["unsupported-value"]),
    (["-z", "1 Jan 2000", "-r", "0-1", "U"], ["conflicting-options"]),
    # Request targets
    ["-X", "OPTIONS", "--request-target", "*", "U"],
    ["--request-target", "/x?y=1", "-w", "[%{url_effective}]", "U/a?b"],
    ["-L", "--max-redirs", "2", "--request-target", "/r/302?to=V/t", "-w", "[%{num_redirects}][%{url_effective}]", "U/a"],
    ["-p", "-x", "P", "--request-target", "/x", "U/a"],
    # Output options
    ["--no-clobber", "-o", "old", "U"],
    ["--no-clobber", "-o", "new", "U"],
    ["--no-clobber", "-O", "U/old"],
    ["--no-clobber", "-o", "exists", "U"],
    ["--no-clobber", "--create-dirs", "-o", "sub/old", "U"],
    ["--no-clobber", "-o", "-", "U"],
    ["--clobber", "-o", "old", "U"],
    ["--remove-on-error", "--fail-with-body", "-o", "old", "U/status/404"],
    ["--remove-on-error", "--fail-with-body", "--no-clobber", "-o", "old", "U/status/404"],
    ["--remove-on-error", "--no-remove-on-error", "--fail-with-body", "-o", "old", "U/status/404"],
    ["--remove-on-error", "-o", "out", "U"],
    ["--max-filesize", "5", "U"],
    ["--max-filesize", "7", "-o", "out", "U"],
    ["--max-filesize", "1k", "U"],
    ["--max-filesize", "0", "U"],
    ["--max-filesize", "5", "-I", "U"],
    ["--max-filesize", "5", "-f", "U/status/404"],
    ["--max-filesize", "5", "--fail-with-body", "-o", "old", "U/status/404"],
    ["--max-filesize", "5", "-w", "[%{http_code}][%{size_download}]", "U"],
    # Retries
    ["--retry", "2", "--retry-delay", "0.2", "U/flaky/503/1"],
    ["--retry", "1", "--retry-delay", "0.2", "U/flaky/503/3"],
    ["--retry", "2", "--retry-delay", "0.2", "-o", "out", "U/flaky/429/1"],
    ["--retry", "1", "--retry-delay", "0.2", "-o", "out", "U/flaky/408/3"],
    ["--retry", "2", "--retry-delay", "0.2", "-f", "U/flaky/500/1"],
    ["--retry", "1", "--retry-delay", "0.2", "-f", "-o", "out", "U/flaky/502/5"],
    ["--retry", "1", "--retry-delay", "0.2", "--fail-with-body", "U/flaky/504/5"],
    ["--retry", "1", "--retry-delay", "0.2", "U/flaky/522/1"],
    ["--retry", "1", "--retry-delay", "0.2", "U/flaky/524/1"],
    ["--retry", "1", "--retry-delay", "0.2", "U/flaky/501/1"],
    ["--retry", "1", "--retry-delay", "0.2", "U/flaky/404/1"],
    ["--retry", "1", "--retry-delay", "0.2", "--retry-all-errors", "-f", "U/flaky/404/1"],
    ["--retry", "1", "--retry-delay", "0.2", "--retry-all-errors", "U/flaky/404/1"],
    ["--retry", "2", "U/flaky/503/1"],
    ["--retry", "1", "--retry-delay", "0.2", "U/flaky/503/1?ra=1"],
    ["--retry", "3", "--retry-delay", "0.4", "--retry-max-time", "0.6", "U/flaky/503/9"],
    ["--retry", "1", "--retry-delay", "0.2", "-L", "U/r/302?to=/flaky/503/1"],
    ["--retry", "1", "--retry-delay", "0.2", "-d", "x", "U/flaky/503/1"],
    ["--retry", "1", "--retry-delay", "0.2", "-m", "0.5", "U/slow"],
    ["--retry", "1", "--retry-delay", "0.2", "--retry-all-errors", "-m", "0.5", "U/slow"],
    ["--retry", "0", "U/flaky/503/1"],
    "curl U --form-string \"a=$TOKEN\" --form-string 'b=x'\"$A\"",
    "curl U --data-raw \"$A\" ",
    "curl U -d \"x$A\" -d @f",
    # Texts
    "curl U -H \"Authorization: Bearer $TOKEN\" -H 'Authorization-Extra: y'",
    "curl U --data-raw \"$A$TOKEN\" -u \"$TOKEN:${A}\"",
    "curl U --data-raw \"{\\\"k\\\": \\\"$TOKEN\\\"}\" -H \"X: \\\"$A\\\" $A\"",
    "curl U --data-raw $'\\xff\\xfe\\\\\"\\n\\x01'",
    "curl U --data-raw $'\\xff'\"$A\"",
    "curl U -H \"A: $BEARER_TOKEN\" --oauth2-bearer other",
    # Rejected
    (["-X", "PURGE", "U"], ["unsupported-method"]),
    (["-X", "get", "U"], ["unsupported-method"]),
    (["-X", "CONNECT", "U"], ["unsupported-method"]),
    (["-A", "", "U"], ["unsupported-header"]),
    (["-H", "User-Agent:", "U"], ["unsupported-header"]),
    (["-H", "X: 1", "-H", "x: 2", "U"], ["duplicate-header"]),
    (["-H", "Host: x", "U"], ["unsupported-header"]),
    (["-H", "TE: gzip", "-H", "Upgrade: h2c", "U"], ["unsupported-header"] * 2),
    (["-L", "-b", "a=b", "U"], ["unsupported-redirects"]),
    (["http://[::1]/"], ["unsupported-host"]),
    (["-o", "", "U"], ["unsupported-value"]),
    (["--retry", "1", "--retry-connrefused", "U"], ["unsupported-option"]),
    (["--retry", "1.5", "U"], ["unsupported-value"]),
    (["-J", "-O", "U"], ["unsupported-option"]),
    (["--no-clobber", "--retry", "1", "-o", "old", "U"], ["conflicting-options"]),
    (["--max-filesize", "1.5", "U"], ["unsupported-value"]),
    ("curl U -d $'\\xff\\x00y'", ["shell-syntax"]),
]


class Proxy:
    """A proxy that tunnels CONNECT requests to 127.0.0.1, except to port 1."""

    def __init__(self):
        self.socket = socket.socket()
        self.socket.bind(("127.0.0.1", 0))
        self.socket.listen(16)
        self.authority = "127.0.0.1:%d" % self.socket.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            connection, _ = self.socket.accept()
            threading.Thread(target=self.handle, args=(connection,), daemon=True).start()

    def handle(self, connection):
        connection.settimeout(3)
        data = b""
        try:
            while b"\r\n\r\n" not in data:
                chunk = connection.recv(65536)
                if not chunk:
                    return
                data += chunk
            head, _, rest = data.partition(b"\r\n\r\n")
            lines = head.split(b"\r\n")
            # The request line, and what the command decides of the rest.
            kept = [lines[0]] + [
                line for line in lines[1:]
                if line.split(b":")[0].lower() in (b"proxy-authorization", b"user-agent")
            ]
            REQUESTS.append(("proxy", b"\r\n".join(kept) + b"\r\n\r\n"))
            target = lines[0].split(b" ")[1].decode()
            host, _, port = target.rpartition(":")
            if lines[0].split(b" ")[0] != b"CONNECT" or host != "127.0.0.1" or port == "1":
                connection.sendall(b"HTTP/1.1 403 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            upstream = socket.create_connection((host, int(port)), timeout=3)
            connection.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
            if rest:
                upstream.sendall(rest)

            def pipe(source, sink):
                try:
                    while True:
                        chunk = source.recv(65536)
                        if not chunk:
                            break
                        sink.sendall(chunk)
                except OSError:
                    pass
                for end in (source, sink):
                    try:
                        end.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass

            back = threading.Thread(target=pipe, args=(upstream, connection), daemon=True)
            back.start()
            pipe(connection, upstream)
            back.join(5)
            upstream.close()
        except OSError:
            pass
        finally:
            connection.close()


class Silent:
    """Takes connections and keeps them open without a word."""

    def __init__(self):
        self.socket = socket.socket()
        self.socket.bind(("127.0.0.1", 0))
        self.socket.listen(16)
        self.authority = "127.0.0.1:%d" % self.socket.getsockname()[1]
        self.connections = []
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            self.connections.append(self.socket.accept()[0])


class Server:
    def __init__(self, context=None):
        self.socket = socket.socket()
        self.socket.bind(("127.0.0.1", 0))
        self.socket.listen(16)
        self.context = context
        self.authority = "127.0.0.1:%d" % self.socket.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            connection, _ = self.socket.accept()
            threading.Thread(target=self.handle, args=(connection,), daemon=True).start()

    def handle(self, connection):
        connection.settimeout(3)
        data = b""
        try:
            if self.context:
                connection = self.context.wrap_socket(connection, server_side=True)
            while not complete(data):
                chunk = connection.recv(65536)
                if not chunk:
                    break
                data += chunk
            if data:
                REQUESTS.append((self.authority, data))
                connection.sendall(answer(data))
        except OSError:
            pass
        connection.close()


REQUESTS = []


def complete(data):
    head, end, body = data.partition(b"\r\n\r\n")
    if not end:
        return False
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        if name.lower() == b"content-length":
            return len(body) >= int(value)
    return True


def answer(data):
    method, target = data.split(b" ", 2)[:2]
    parts = urllib.parse.urlsplit(target.decode())
    status, fields, body = 200, [], b"answer\n"
    if parts.path[:3] == "/r/" and parts.path[3:].isdigit():
        status = int(parts.path[3:])
        for pair in parts.query.split("&"):
            if pair.startswith("to="):
                fields.append("Location: " + urllib.parse.unquote(pair[3:]))
    elif parts.path.startswith("/flaky/"):
        # Fails the first times it is asked for.
        code, times = parts.path.split("/")[2:4]
        seen = sum(1 for _, d in REQUESTS if d.split(b" ", 2)[1] == target)
        status = int(code) if seen <= int(times) else 200
        body = b"attempt %d\n" % seen
        if "ra=" in parts.query:
            fields.append("Retry-After: " + parts.query.split("ra=")[1])
    elif parts.path == "/bytes":
        # Ten bytes, of which it sends the part that Range asks for, unless
        # the query has norange.
        body = b"0123456789"
        wanted = [l for l in data.split(b"\r\n") if l.lower().startswith(b"range: bytes=")]
        if wanted and "norange" not in parts.query:
            start = int(wanted[0].split(b"=", 1)[1].split(b"-")[0])
            if start >= len(body):
                status, fields, body = 416, ["Content-Range: bytes */10"], b"not satisfiable\n"
            else:
                status, fields, body = 206, ["Content-Range: bytes %d-9/10" % start], body[start:]
    elif parts.path == "/loop":
        status, fields = 302, ["Location: /loop"]
    elif parts.path.startswith("/status/"):
        status = int(parts.path[8:])
    elif parts.path == "/slow":
        import time

        time.sleep(2)
    elif parts.path == "/gzip":
        import gzip

        offered = [l for l in data.split(b"\r\n") if l.lower().startswith(b"accept-encoding:")]
        if offered and b"gzip" in offered[0]:
            fields, body = ["Content-Encoding: gzip"], gzip.compress(body)
    for pair in parts.query.split("&"):
        if pair.startswith("etag="):
            fields.append("ETag: " + urllib.parse.unquote(pair[5:]))
        if pair.startswith("lm="):
            fields.append("Last-Modified: " + urllib.parse.unquote(pair[3:]))
    if method == b"HEAD" or status in (204, 304):
        length, body = len(body), b""
        fields.append("Content-Length: %d" % (0 if status == 204 else length))
    else:
        fields.append("Content-Length: %d" % len(body))
    if status == 204:
        fields.pop()
    head = ["HTTP/1.1 %d X" % status, "Connection: close"] + fields
    return ("\r\n".join(head) + "\r\n\r\n").encode() + body


def normal(requests, plan):
    """The requests without what is left out on purpose."""
    names = {header["name"].lower() for header in plan["headers"]}
    out = []
    for authority, data in requests:
        head, _, body = data.partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        fields = []
        for line in lines[1:]:
            name, _, value = line.partition(b":")
            name = name.lower().decode()
            if name == "user-agent" and name not in names:
                continue
            if name == "accept-encoding" and (name not in names or plan.get("compressed")):
                continue
            fields.append((name, value.strip(b" \t")))
        for i, (name, value) in enumerate(fields):
            start, found, boundary = value.partition(b"; boundary=")
            if name == "content-type" and found:
                # The boundary is not the same, nor is the length then.
                if boundary in body.replace(b"--" + boundary, b""):
                    raise AssertionError("the boundary occurs in a part")
                fields[i] = (name, start)
                body = body.replace(b"--" + boundary, b"--BOUNDARY")
                fields = [(n, b"" if n == "content-length" else v) for n, v in fields]
        out.append((authority, lines[0], sorted(fields), body))
    return out


def measured(output):
    """What is written, with each time or speed in <> in place of its value."""
    output = re.sub(rb"<[0-9]+\.[0-9]{6}>", b"<time>", output)
    return re.sub(rb"<[0-9]+>", b"<speed>", output)


def run_in(files, command, environment):
    """Runs `command` in a new copy of `files`, with a directory `exists` and
    a file `old`, and gives what it changed there: `None` for what it
    removed."""
    directory = tempfile.mkdtemp()
    work = os.path.join(directory, "w")
    shutil.copytree(files, work)
    os.mkdir(os.path.join(work, "exists"))
    with open(os.path.join(work, "old"), "wb") as file:
        file.write(b"old content")
    before = snapshot(work)
    result = subprocess.run(command, input=STDIN, capture_output=True, env=environment, cwd=work)
    after = snapshot(work)
    shutil.rmtree(directory, ignore_errors=True)
    changed = {k: v for k, v in after.items() if before.get(k) != v}
    # And what was removed.
    changed.update({k: None for k in before if k not in after})
    return result, changed


def snapshot(directory):
    out = {}
    for root, directories, names in os.walk(directory):
        for name in directories:
            out[os.path.relpath(os.path.join(root, name), directory) + "/"] = b""
        for name in names:
            path = os.path.join(root, name)
            with open(path, "rb") as file:
                out[os.path.relpath(path, directory)] = file.read()
    return out


def cli(arguments):
    result = subprocess.run(CLI + arguments, capture_output=True)
    if result.returncode not in (0, 1):
        raise SystemExit(result.stdout.decode() + result.stderr.decode())
    return result.returncode == 0, result.stdout.decode()


def main():
    directory = tempfile.mkdtemp()
    servers = {"U": Server(), "V": Server(), "P": Proxy(), "Z": Silent()}
    if shutil.which("openssl"):
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
             "-subj", "/CN=localhost", "-keyout", directory + "/key", "-out", directory + "/cert"],
            check=True, capture_output=True,
        )
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(directory + "/cert", directory + "/key")
        servers["S"] = Server(context)

    def fill(text):
        text = text.replace("HOSTV", servers["V"].authority)
        text = text.replace("HOSTP", servers["P"].authority)
        text = text.replace("HOSTZ", servers["Z"].authority)
        if "S" in servers:
            text = text.replace("HOSTS", servers["S"].authority)
        for name, server in servers.items():
            scheme = "https" if name in ("S", "Z") else "http"
            for before in ("", "=", " "):
                for after in ("/", "?", "%", ""):
                    old = before + name + after
                    new = before + scheme + "://" + server.authority + after
                    if after == "":
                        if text == old:
                            text = new
                        elif text.endswith(old) and before:
                            text = text[: -len(old)] + new
                    elif before == "":
                        if text.startswith(old):
                            text = new + text[len(old):]
                    else:
                        text = text.replace(old, new)
        return text

    failures, programs, rejected = [], [], 0
    files = os.path.join(directory, "files")
    os.mkdir(files)
    for name, data in (
        ("f", b"a b\r\nc\0d&\xff\n"), ("empty", b""), ("tag", b'"t1"\n'),
        ("tags", b'"x"\r\n"y"\n'), ("blank", b" \n"),
        ("hdr", b"X-File: one \xc3\xa9  \n# comment\n\n \t\nAccept: text/x\nX-Empty;\n"
                b"Content-Type:\nno colon\nExpect:"),
        ("hdr2", b"Authorization: Bearer t\nCookie: c=1\n  # indented comment\nContent-Type: text/y\n"),
        ("jar", b"# Netscape HTTP Cookie File\n"
                b"127.0.0.1\tFALSE\t/\tFALSE\t0\ta\t1\n"
                b"127.0.0.1\tFALSE\t/p\tFALSE\t0\tlonger\t2\n"
                b"127.0.0.1\tFALSE\t/p/q/\tFALSE\t0\tb\t3\n"
                b"#HttpOnly_127.0.0.1\tFALSE\t/\tTRUE\t0\th\t4\n"
                b"127.0.0.1\tFALSE\t/\tFALSE\t1\texpired\t5\n"
                b"127.0.0.1\tfalse\t/\tFALSE\t0\tnovalue\n"
                b"127.0.0.1\tFALSE\tFALSE\t0\tnopath\t6\n"
                b"other.example\tTRUE\t/\tFALSE\t0\tother\t7\n"
                b".127.0.0.1\tTRUE\t/\tFALSE\t0\tdot\t8\n"
                b"127.0.0.1\tFALSE\t/\tFALSE\t0\ta\t9\n"
                b"127.0.0.1\tFALSE\t\"/p\"\tFALSE\t99999999999\tfar\t10\r\n"
                b"127.0.0.1\tFALSE\t/\tFALSE\t0\t__Secure-x\t11\n"
                b"127.0.0.1\tFALSE\t/\tFALSE\t0\ttoo\tmany\tfields\n"
                b"127.0.0.1\tFALSE\t/\tFALSE\tsoon\tbad\t12\n"
                b"\n"
                b"127.0.0.1\tT\trelative\tTRUE\t0\tr\t\xc3\xa9 sp"),
        ("netrc", b"machine 127.0.0.1 login fromenv password p\n"),
        ("nrc1", b"# comment\nmacdef init\n  machine 127.0.0.1 login no password no\n\n"
                 b"machine other.example login o password po\nMACHINE 127.0.0.1\n"
                 b"  login a password \"p w\\\"x\\\\y\"\ndefault login d password pd\n"),
        ("nrc2", b"default login d password pd\n"),
        ("nrc3", b"machine 127.0.0.1 login a password pa\r\nmachine 127.0.0.1 login u password pu\r\n"),
        ("nrc4", b"machine 127.0.0.1 login a password \"unclosed\n"),
        ("nrc5", b"machine 127.0.0.1 login onlyme\n"),
        ("nrc6", b"  # indented comment\nmachine 127.0.0.1 password secret"),
        ("jar2", b"127.0.0.1\tFALSE\t/\tFALSE\t0\ta\tfrom jar2\nlocalhost\tFALSE\t/\tTRUE\t0\tlh\t1\n"),
    ):
        with open(os.path.join(files, name), "wb") as file:
            file.write(data)
    project = os.path.join(directory, "programs")
    os.mkdir(project)
    with open(project + "/moon.mod", "w") as file:
        file.write('name = "test/programs"\n\nversion = "0.1.0"\n\nimport {\n  "%s",\n}\n' % ASYNC)
    for number, case in enumerate(CASES):
        case, codes = case if isinstance(case, tuple) else (case, None)
        if isinstance(case, str):
            text = case.replace("curl U", "curl http://" + servers["U"].authority)
            arguments = ["--text", text]
        else:
            if any(a.startswith("S/") or "HOSTS" in a for a in case) and "S" not in servers:
                print("skipped, no openssl: %r" % case)
                continue
            arguments = ["curl"] + [fill(a) for a in case]
        ok, output = cli(arguments)
        if codes is not None or not ok:
            found = [l[6 : l.index("]")] for l in output.splitlines() if l.startswith("error[")]
            if ok or found != codes:
                failures.append("%r: wanted %r, got %r" % (case, codes, found if not ok else "a program"))
            rejected += 1
            continue
        plan = json.loads(cli(["--plan"] + arguments)[1])["plan"]
        package = "case%d" % number
        os.mkdir(os.path.join(project, package))
        imports = [l[8:] for l in output.splitlines() if l.startswith('//     "')]
        with open(os.path.join(project, package, "moon.pkg"), "w") as file:
            file.write("import {\n%s\n}\n\npkgtype(kind: \"executable\")\n" % "\n".join('  "' + i for i in imports))
        with open(os.path.join(project, package, "main.mbt"), "w", encoding="utf-8", newline="\n") as file:
            file.write(output)
        programs.append((case, arguments, plan, package))
    build = [MOON, "-C", project, "build", "--target", TARGET, "--deny-warn"]
    result = subprocess.run(build, capture_output=True)
    if result.returncode != 0:
        raise SystemExit(result.stdout.decode() + result.stderr.decode())
    same = 0
    for case, arguments, plan, package in programs:
        extension = "exe" if TARGET == "native" else "wasm"
        path = "%s/_build/%s/**/%s/%s.%s" % (project, TARGET, package, package, extension)
        binary = glob.glob(path, recursive=True)[0]
        command = [binary] if TARGET == "native" else [shutil.which("moonrun"), binary]
        environment = dict(os.environ, **SECRETS, LC_ALL="C.UTF-8")
        REQUESTS.clear()
        ours, our_files = run_in(files, command, environment)
        our_requests = normal(REQUESTS, plan)
        options = " -q -sS"
        if arguments[0] == "--text":
            script = directory + "/script"
            with open(script, "w", encoding="utf-8", newline="") as file:
                file.write(arguments[1].replace("curl", "curl" + options, 1))
            run = [shutil.which("bash"), "--norc", script]
        else:
            run = [CURL, "-q", "-sS"] + arguments[1:]
        REQUESTS.clear()
        theirs, their_files = run_in(files, run, environment)
        their_requests = normal(REQUESTS, plan)
        # With -I and -f, curl shows other things than the body.
        output = ("-I" in case or (theirs.returncode != 0)
                  or measured(ours.stdout) == measured(theirs.stdout))
        if (our_requests != their_requests or not output or our_files != their_files
                or (ours.returncode == 0) != (theirs.returncode == 0)):
            failures.append("%r\nprogram %r %r %d %r %r\ncurl    %r %r %d %r %r" % (
                case, our_requests[:4], ours.stdout, ours.returncode, ours.stderr[-300:], our_files,
                their_requests[:4], theirs.stdout, theirs.returncode, theirs.stderr[-300:], their_files))
        else:
            same += 1
    for failure in failures:
        print(failure)
        annotate(failure)
    print("%s: %d programs behave like curl, %d commands rejected, %d failures" % (TARGET, same, rejected, len(failures)))
    shutil.rmtree(directory, ignore_errors=True)
    if failures:
        raise SystemExit(1)



def annotate(text):
    """Shows a failure on the page of a GitHub Actions run, where anyone can
    read it."""
    if os.environ.get("GITHUB_ACTIONS"):
        line = text.replace("%", "%25").replace(chr(13), "%0D").replace(chr(10), "%0A")
        print("::error title=%s programs::%s" % (TARGET, line[:3000]))


try:
    main()
except BaseException:
    import traceback
    annotate(traceback.format_exc()[-2500:])
    raise
