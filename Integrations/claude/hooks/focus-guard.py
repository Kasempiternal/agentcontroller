#!/usr/bin/env python3
"""PreToolUse hook (Claude Code Bash + Antigravity run_command): refuse shell commands that steal focus.

AgentController's Focus Guard re-activates the user's app AFTER something steals focus. This
hook stops the steal before it happens: `open` without `-g`, `osascript` activate / System Events
keystrokes or opaque `.scpt` scripts, and `open -a Simulator` (or Simulator.app by path). Each
refusal names the background-safe tool to use instead.

A command the user explicitly asked to bring to the front passes only with a trailing unquoted
comment `# agentcontroller:allow-focus` on the line.

`focus-guard.py --self-test` runs the verification suite at the bottom.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import sys

ALLOW_MARKER = "agentcontroller:allow-focus"

HEREDOC = re.compile(r"(?<!<)<<-?(?!<)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
VAR_OR_SUB_RE = re.compile(r"\$(?:[A-Za-z_{]|\()")
OUTPUT_REDIR_RE = re.compile(r"^(?:[0-9]*>>?|[0-9]*>&|&>>?)(.*)$")
SIMPLE_WRAPPERS = {"command", "exec", "nohup", "time", "caffeinate"}
SHELLS = {"sh", "bash", "zsh", "dash", "ksh"}
SIMULATOR_RE = re.compile(r"(^|/)Simulator(\.app)?$|com\.apple\.iphonesimulator", re.IGNORECASE)
URI_SCHEME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]{1,15}:")

OSASCRIPT_STEAL = re.compile(
    r"\bactivate\b|set\s+frontmost|\bkeystroke\b|\bkey\s+code\b|click\s+(at|button|menu)|\.activate\(\)",
    re.IGNORECASE,
)
DISPLAY_STRING_RE = re.compile(
    r'\bdisplay\s+(?:dialog|notification|alert)\s+"(?:\\.|[^"\\])*"',
    re.IGNORECASE,
)

ADVICE = (
    "Use AgentController instead, in the background: open_url (pages, with the "
    "user's logins; pass `browser`), launch_app (apps, `paths` for files), "
    "snapshot + run_steps to click/type, screenshot_window to look. For a file the user should get, "
    "`open -g <file>`. Simulators: `xcrun simctl` / agentcontroller-ios, never Simulator.app. If the user "
    f"explicitly asked to bring it to the front, append `# {ALLOW_MARKER}` as a trailing comment."
)


def _line_has_trailing_allow_comment(line: str) -> bool:
    """Return True only when ALLOW_MARKER appears inside an unquoted trailing `# ...` comment."""
    quote: str | None = None
    i = 0
    while i < len(line):
        ch = line[i]
        if quote:
            if ch == "\\" and quote == '"' and i + 1 < len(line):
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in "'\"":
            quote = ch
            i += 1
            continue
        if ch == "\\" and i + 1 < len(line):
            i += 2
            continue
        if ch == "#" and (i == 0 or line[i - 1] in " \t"):
            return ALLOW_MARKER in line[i + 1 :]
        i += 1
    return False


def _extract_heredocs(command: str) -> tuple[str, list[tuple[str, str]]]:
    """Strip heredoc bodies from shell lines while retaining (header_line, body) pairs."""
    lines = command.split("\n")
    out: list[str] = []
    heredocs: list[tuple[str, str]] = []
    terminator: str | None = None
    header_line = ""
    body_lines: list[str] = []
    for line in lines:
        if terminator is not None:
            if line.strip() == terminator:
                heredocs.append((header_line, "\n".join(body_lines)))
                terminator = None
                header_line = ""
                body_lines = []
            else:
                body_lines.append(line)
            continue
        if _line_has_trailing_allow_comment(line):
            match = HEREDOC.search(line)
            if match:
                terminator = match.group(2)
                header_line = ""
                body_lines = []
            continue
        out.append(line)
        match = HEREDOC.search(line)
        if match:
            terminator = match.group(2)
            header_line = line
            body_lines = []
    if terminator is not None and header_line:
        heredocs.append((header_line, "\n".join(body_lines)))
    return "\n".join(out), heredocs


def _extract_double_quoted_subs(text: str, start: int) -> tuple[list[str], int]:
    """Scan inside a double-quoted string from index after opening `\"`, collecting `$(...)` and backticks."""
    subs: list[str] = []
    i = start
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "\\" and i + 1 < n:
            i += 2
            continue
        if ch == '"':
            return subs, i + 1
        if text[i : i + 2] == "$(":
            depth = 1
            j = i + 2
            inner_quote: str | None = None
            while j < n and depth > 0:
                c = text[j]
                if inner_quote:
                    if c == "\\" and inner_quote == '"' and j + 1 < n:
                        j += 2
                        continue
                    if c == inner_quote:
                        inner_quote = None
                else:
                    if c in "'\"":
                        inner_quote = c
                    elif c == "\\" and j + 1 < n:
                        j += 2
                        continue
                    elif text[j : j + 2] == "$(":
                        depth += 1
                        j += 2
                        continue
                    elif c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                j += 1
            inner = text[i + 2 : j - 1 if depth == 0 else j]
            if inner.strip():
                subs.append(inner)
            i = j
            continue
        if ch == "`":
            j = i + 1
            while j < n:
                if text[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if text[j] == "`":
                    break
                j += 1
            inner = text[i + 1 : j]
            if inner.strip():
                subs.append(inner)
            i = j + 1
            continue
        i += 1
    return subs, n


def _has_unquoted_var_or_sub(text: str) -> bool:
    """Return True if text contains shell variable expansion or command substitution outside single quotes."""
    in_single = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_single:
            if ch == "'":
                in_single = False
            i += 1
            continue
        if ch == "'":
            in_single = True
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            i += 2
            continue
        if ch == "`":
            return True
        if ch == "$" and VAR_OR_SUB_RE.match(text[i:]):
            return True
        i += 1
    return False


def segments_with_pipes(text: str) -> list[tuple[str, str | None]]:
    """Split a shell command on unquoted separators, preserving immediate pipe producer and double-quoted subs."""
    out: list[tuple[str, str | None]] = []
    cur: list[str] = []
    piped_from: str | None = None
    quote: str | None = None
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if quote == "'":
            cur.append(ch)
            if ch == "'":
                quote = None
            i += 1
            continue
        if ch == "'":
            quote = "'"
            cur.append(ch)
            i += 1
            continue
        if ch == '"':
            subs, next_i = _extract_double_quoted_subs(text, i + 1)
            cur.append(text[i:next_i])
            for sub in subs:
                out.extend(segments_with_pipes(sub))
            i = next_i
            continue
        if ch == "\\" and i + 1 < n:
            cur.extend(text[i : i + 2])
            i += 2
            continue
        if ch == "#" and (not cur or cur[-1] in " \t"):
            end = text.find("\n", i)
            i = n if end < 0 else end
            continue
        if text[i : i + 2] in ("&&", "||", "$("):
            seg = "".join(cur)
            out.append((seg, piped_from))
            cur = []
            piped_from = None
            i += 2
            continue
        if ch == "|":
            seg = "".join(cur)
            out.append((seg, piped_from))
            cur = []
            piped_from = seg if seg.strip() else None
            i += 1
            continue
        if ch in ";&\n`()":
            seg = "".join(cur)
            out.append((seg, piped_from))
            cur = []
            piped_from = None
            i += 1
            continue
        cur.append(ch)
        i += 1
    out.append(("".join(cur), piped_from))
    return out


def segments(text: str) -> list[str]:
    """Split a shell command on unquoted separators AND extract command substitutions inside double quotes."""
    return [seg for seg, _ in segments_with_pipes(text)]


def words(segment: str) -> list[str]:
    try:
        return shlex.split(segment, comments=True)
    except ValueError:
        return segment.split()


def command_words(segment: str) -> tuple[list[str], bool]:
    tokens = words(segment)
    implicit_target = False
    while tokens:
        head = tokens[0]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", head):
            tokens = tokens[1:]
            continue
        base = head.rsplit("/", 1)[-1]
        if base in SIMPLE_WRAPPERS:
            tokens = tokens[1:]
            while tokens and tokens[0].startswith("-") and base == "caffeinate":
                tokens = tokens[1:]
            continue
        if base == "env":
            tokens = tokens[1:]
            while tokens:
                if tokens[0] in ("-u", "-C", "-S") and len(tokens) > 1:
                    tokens = tokens[2:]
                elif tokens[0].startswith("-"):
                    tokens = tokens[1:]
                elif re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tokens[0]):
                    tokens = tokens[1:]
                else:
                    break
            continue
        if base == "sudo":
            tokens = tokens[1:]
            while tokens:
                if tokens[0] in ("-u", "-g", "-p", "-C", "-h") and len(tokens) > 1:
                    tokens = tokens[2:]
                elif tokens[0].startswith("-"):
                    tokens = tokens[1:]
                else:
                    break
            continue
        if base == "nice":
            tokens = tokens[1:]
            while tokens:
                if tokens[0] == "-n" and len(tokens) > 1:
                    tokens = tokens[2:]
                elif tokens[0].startswith("-"):
                    tokens = tokens[1:]
                else:
                    break
            continue
        if base in ("timeout", "gtimeout"):
            tokens = tokens[1:]
            while tokens and tokens[0].startswith("-"):
                if tokens[0] in ("-k", "-s") and len(tokens) > 1:
                    tokens = tokens[2:]
                else:
                    tokens = tokens[1:]
            if tokens:
                tokens = tokens[1:]  # duration operand
            continue
        if base == "xargs":
            implicit_target = True
            tokens = tokens[1:]
            while tokens and tokens[0].startswith("-"):
                if tokens[0] in ("-I", "-J", "-L", "-n", "-P", "-R", "-s", "-E", "-d") and len(tokens) > 1:
                    tokens = tokens[2:]
                else:
                    tokens = tokens[1:]
            continue
        break
    return tokens, implicit_target


def path_like(token: str) -> bool:
    return (
        token.startswith(("/", "~", ".", "$"))
        or "://" in token
        or bool(URI_SCHEME_RE.match(token))
        or "/" in token
        or token.lower().endswith(".app")
        or bool(re.search(r"\.[A-Za-z0-9]{1,8}$", token))
    )


def open_problem(tokens: list[str], implicit_target: bool = False) -> str | None:
    """Why this `open` invocation takes focus, or None when it is background-safe."""
    args = tokens[1:]
    if not args and not implicit_target:
        return None
    short_flags: set[str] = set()
    saw_target = implicit_target
    simulator = False
    targets: list[str] = []
    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--background":
            short_flags.add("g")
        elif arg in ("-h", "--help"):
            return None
        elif arg in ("-a", "-b") and i + 1 < len(args):
            short_flags.add(arg[1])
            target = args[i + 1]
            if SIMULATOR_RE.search(target.rstrip("/")):
                simulator = True
            saw_target = True
            i += 1
        elif arg.startswith("-a") and len(arg) > 2:
            short_flags.add("a")
            target = arg[2:]
            if SIMULATOR_RE.search(target.rstrip("/")):
                simulator = True
            saw_target = True
        elif arg.startswith("-b") and len(arg) > 2:
            short_flags.add("b")
            target = arg[2:]
            if SIMULATOR_RE.search(target.rstrip("/")):
                simulator = True
            saw_target = True
        elif arg.startswith("--"):
            pass
        elif arg.startswith("-") and len(arg) > 1:
            short_flags.update(arg[1:])
        elif path_like(arg):
            saw_target = True
            targets.append(arg)
            if SIMULATOR_RE.search(arg.rstrip("/")):
                simulator = True
        else:
            if not saw_target and i == 0:
                return None
        i += 1
    if simulator:
        return "`open` targeting Simulator puts Simulator.app on screen"
    if not saw_target:
        return None
    if "a" not in short_flags and "b" not in short_flags and "R" not in short_flags and targets and not implicit_target and all(t.rstrip("/").lower().endswith(".app") for t in targets):
        return None
    if "g" not in short_flags:
        return "`open` without `-g` brings the app to the front"
    return None


def _osascript_text_steals_focus(script: str) -> bool:
    sanitized = DISPLAY_STRING_RE.sub("display dialog", script)
    return bool(OSASCRIPT_STEAL.search(sanitized))


def _piped_osascript_problem(piped_from: str) -> str | None:
    """Validate text piped into `osascript` stdin; fail closed for non-literal or encoded producers."""
    prod_tokens, _ = command_words(piped_from.strip())
    if not prod_tokens:
        return "`osascript` reading script from piped stdin can steal focus"
    head = prod_tokens[0].rsplit("/", 1)[-1]
    if head not in ("echo", "printf"):
        return "`osascript` reading script from piped stdin can steal focus"
    if _has_unquoted_var_or_sub(piped_from):
        return "`osascript` piped stdin with variable expansion or substitution can steal focus"
    args = prod_tokens[1:]
    if head == "echo":
        interp_escapes = False
        while args and re.match(r"^-[neE]+$", args[0]):
            if "e" in args[0]:
                interp_escapes = True
            args = args[1:]
        payload = " ".join(args)
        if interp_escapes and "\\" in payload:
            return "`osascript` piped stdin with escaped echo payload can steal focus"
    else:
        if args and args[0] == "--":
            args = args[1:]
        payload = " ".join(args)
        if len(args) > 1 or re.search(r"\\(?:[0-7]{1,3}|x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{4})", payload):
            return "`osascript` piped stdin with formatted/escaped printf payload can steal focus"
    if _osascript_text_steals_focus(payload):
        return "`osascript` piped stdin activates an app or sends System Events keystrokes/clicks"
    return None


def osascript_problem(
    tokens: list[str],
    piped_from: str | None = None,
    implicit_target: bool = False,
    raw_segment: str = "",
) -> str | None:
    args = tokens[1:]
    inline_scripts: list[str] = []
    here_strings: list[str] = []
    stdin_redirects: list[str] = []
    script_files: list[str] = []
    has_heredoc = False
    has_null_stdin = False
    i = 0
    while i < len(args):
        arg = args[i]
        if arg in ("-h", "--help"):
            return None
        if arg == "-e" and i + 1 < len(args):
            inline_scripts.append(args[i + 1])
            i += 2
            continue
        if arg in ("-l", "-s") and i + 1 < len(args):
            i += 2
            continue
        if arg == "<<<" and i + 1 < len(args):
            here_strings.append(args[i + 1])
            i += 2
            continue
        if arg.startswith("<<<") and len(arg) > 3:
            here_strings.append(arg[3:])
            i += 1
            continue
        if arg in ("<<", "<<-"):
            has_heredoc = True
            i += 2 if i + 1 < len(args) else 1
            continue
        if arg.startswith("<<"):
            has_heredoc = True
            i += 1
            continue
        if arg in ("<", "0<") and i + 1 < len(args):
            target = args[i + 1]
            if target == "/dev/null":
                has_null_stdin = True
            else:
                stdin_redirects.append(target)
            i += 2
            continue
        if (arg.startswith("<") or arg.startswith("0<")) and not arg.startswith("<<") and len(arg) > (2 if arg.startswith("0<") else 1):
            target = arg[2:] if arg.startswith("0<") else arg[1:]
            if target == "/dev/null":
                has_null_stdin = True
            else:
                stdin_redirects.append(target)
            i += 1
            continue
        redir_match = OUTPUT_REDIR_RE.match(arg)
        if redir_match:
            i += 1 if redir_match.group(1) else 2
            continue
        if arg == "-":
            i += 1
            continue
        if arg.startswith("-"):
            i += 1
            continue
        script_files.append(arg)
        i += 1

    if inline_scripts and _osascript_text_steals_focus("\n".join(inline_scripts)):
        return "`osascript` that activates an app or sends System Events keystrokes/clicks takes focus"

    if here_strings:
        if _osascript_text_steals_focus("\n".join(here_strings)):
            return "`osascript` here-string activates an app or sends System Events keystrokes/clicks"
        if raw_segment and _has_unquoted_var_or_sub(raw_segment):
            return "`osascript` here-string with variable expansion can steal focus"

    for path in script_files:
        if path.lower().endswith(".scpt"):
            return "`osascript` running an opaque .scpt file can steal focus"
        expanded = os.path.expanduser(path)
        if os.path.isfile(expanded):
            try:
                content = open(expanded, encoding="utf-8", errors="replace").read(65536)
            except OSError:
                return f"`osascript` running unreadable script '{path}' can steal focus"
            if _osascript_text_steals_focus(content):
                return "`osascript` script file activates an app or sends System Events keystrokes/clicks"
        elif path.lower().endswith((".applescript", ".scptd", ".jxa")):
            return f"`osascript` script file '{path}' can steal focus"

    for path in stdin_redirects:
        if path.lower().endswith(".scpt"):
            return "`osascript` reading an opaque .scpt file from stdin can steal focus"
        expanded = os.path.expanduser(path)
        if os.path.isfile(expanded):
            try:
                content = open(expanded, encoding="utf-8", errors="replace").read(65536)
            except OSError:
                return f"`osascript` reading unreadable script '{path}' from stdin can steal focus"
            if _osascript_text_steals_focus(content):
                return "`osascript` redirected script activates an app or sends System Events keystrokes/clicks"
        else:
            return f"`osascript` reading opaque script '{path}' from stdin can steal focus"

    if implicit_target and not inline_scripts:
        return "`osascript` invoked via xargs/find can steal focus"

    if not inline_scripts and not script_files and not has_heredoc and not here_strings and not stdin_redirects and not has_null_stdin:
        if piped_from is not None:
            return _piped_osascript_problem(piped_from)
        return "`osascript` reading opaque script from stdin can steal focus"

    return None


def _check_tokens(
    tokens: list[str],
    depth: int,
    implicit_target: bool = False,
    piped_from: str | None = None,
    raw_segment: str = "",
) -> str | None:
    if not tokens or depth > 4:
        return None
    head = tokens[0].rsplit("/", 1)[-1]
    if head == "open":
        return open_problem(tokens, implicit_target=implicit_target)
    if head == "osascript":
        return osascript_problem(
            tokens,
            piped_from=piped_from,
            implicit_target=implicit_target,
            raw_segment=raw_segment,
        )
    if head in SHELLS:
        for i, tok in enumerate(tokens[1:], start=1):
            if re.match(r"^-[a-zA-Z]*c$", tok) and i + 1 < len(tokens):
                why = problem(tokens[i + 1], _depth=depth + 1)
                if why:
                    return why
                break
        return None
    if head == "find":
        i = 1
        while i < len(tokens):
            if tokens[i] in ("-exec", "-execdir") and i + 1 < len(tokens):
                j = i + 1
                sub: list[str] = []
                while j < len(tokens) and tokens[j] not in (";", "+"):
                    sub.append(tokens[j])
                    j += 1
                if sub:
                    joined_sub = " ".join(shlex.quote(s) for s in sub)
                    sub_tokens, sub_implicit = command_words(joined_sub)
                    why = _check_tokens(
                        sub_tokens,
                        depth + 1,
                        implicit_target=sub_implicit or ("{}" in sub),
                        raw_segment=joined_sub,
                    )
                    if why:
                        return why
                i = j + 1
                continue
            i += 1
        return None
    return None


def problem(command: str, _depth: int = 0) -> str | None:
    if _depth > 4:
        return None
    body, heredocs = _extract_heredocs(command)
    for segment, piped_from in segments_with_pipes(body):
        stripped = segment.strip()
        tokens, implicit_target = command_words(stripped)
        why = _check_tokens(
            tokens,
            _depth,
            implicit_target=implicit_target,
            piped_from=piped_from,
            raw_segment=stripped,
        )
        if why:
            return why
    for header_line, heredoc_body in heredocs:
        for segment, _ in segments_with_pipes(header_line):
            tokens, _ = command_words(segment.strip())
            if tokens and tokens[0].rsplit("/", 1)[-1] == "osascript":
                if _osascript_text_steals_focus(heredoc_body):
                    return "`osascript` heredoc activates an app or sends System Events keystrokes/clicks"
    return None


def handle_event(event: object) -> dict | None:
    if not isinstance(event, dict):
        return None

    # Antigravity PreToolUse schema: {"toolCall": {"name": "run_command", "args": {"CommandLine": "..."}}}
    # Requires explicit top-level {"decision": "allow" | "deny", "reason"?: "..."}.
    tool_call = event.get("toolCall")
    if isinstance(tool_call, dict):
        tool_name = tool_call.get("name")
        args = tool_call.get("args")
        if tool_name != "run_command" or not isinstance(args, dict):
            return {"decision": "allow"}
        command = args.get("CommandLine") or args.get("command") or ""
        if not isinstance(command, str):
            return {"decision": "allow"}
        why = problem(command)
        if not why:
            return {"decision": "allow"}
        return {
            "decision": "deny",
            "reason": f"AgentController focus guard: {why}, and the user is working on this Mac. {ADVICE}",
        }

    # Claude Code PreToolUse schema: {"tool_name": "Bash", "tool_input": {"command": "..."}}
    tool_name = event.get("tool_name")
    tool_input = event.get("tool_input") or {}
    if not isinstance(tool_input, dict):
        return None
    if tool_name == "Bash":
        command = tool_input.get("command") or ""
    elif tool_name == "run_command":
        command = tool_input.get("CommandLine") or tool_input.get("command") or ""
    else:
        return None
    if not isinstance(command, str):
        return None
    why = problem(command)
    if not why:
        return None
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": f"AgentController focus guard: {why}, and the user is working on this Mac. {ADVICE}",
        }
    }


def main() -> int:
    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0
    response = handle_event(event)
    if response is not None:
        print(json.dumps(response))
    return 0


CASES = [
    ("open https://example.com", True),
    ("open -a Safari https://example.com", True),
    ('open -a "Google Chrome" "https://appstoreconnect.apple.com/business"', True),
    ('open -g -a "Google Chrome" "https://x.dev"', False),
    ("open -gj /Applications/AgentController.app", False),
    ("open -g -j /Applications/AgentController.app", False),
    ("open -a Simulator", True),
    ("open -g -a Simulator", True),
    ("open -a simulator", True),
    ("open -aSimulator", True),
    ("open -b com.apple.iphonesimulator", True),
    ("open -bCOM.APPLE.iPhoneSimulator", True),
    ("open /Applications/Xcode.app/Contents/Developer/Applications/Simulator.app", True),
    ("open .", True),
    ("open build/report.pdf", True),
    ("open -g build/report.pdf", False),
    ("open -R ~/Desktop/x.png", True),
    ("open tel:12345", True),
    ("open sms:12345", True),
    ("open -g tel:12345", False),
    ("cd /tmp && open http://localhost:3000", True),
    ("echo hi; /usr/bin/open https://a.b", True),
    ("open --help", False),
    ("git log --oneline | head", False),
    ("python3 -c \"f=open('x.txt'); print(f.read())\"", False),
    ("cat <<'EOF' > notes.md\nopen https://example.com in your browser\nEOF\necho done", False),
    ("git commit -m \"docs: open the settings page\"", False),
    ("osascript -e 'tell application \"Safari\" to activate'", True),
    ("osascript -e 'tell application \"System Events\" to keystroke \"v\" using command down'", True),
    ("osascript -e 'display notification \"done\"'", False),
    ("osascript -e 'display dialog \"click button to activate\"'", False),
    ("osascript -e 'tell application \"Music\" to pause'", False),
    ("osascript <<'EOF'\ntell application \"Safari\" to activate\nEOF", True),
    ("osascript <<'EOF'\ndisplay notification \"done\"\nEOF", False),
    ("osascript <<< 'tell application \"Safari\" to activate'", True),
    ("osascript <<<'tell application \"Safari\" to activate'", True),
    ("osascript -l JavaScript <<< 'Application(\"Safari\").activate()'", True),
    ("osascript <<< 'display notification \"done\"'", False),
    ('osascript <<< "$STEAL_SCRIPT"', True),
    ("echo 'tell application \"Safari\" to activate' | osascript", True),
    ("printf 'tell application \"Safari\" to activate\\n' | osascript -", True),
    ("echo 'display notification \"done\"' | osascript", False),
    ("echo -e 'tell application \"Safari\" to \\x61ctivate' | osascript", True),
    ("printf '%s%s' 'tell app \"Safari\" to act' 'ivate' | osascript", True),
    ("osascript 0</tmp/steal.scpt", True),
    ('echo "$STEAL_SCRIPT" | osascript', True),
    ("echo 'dGVsbCBhcHA=' | base64 -d | osascript", True),
    ("cat /tmp/script.applescript | osascript", True),
    ("osascript < /tmp/steal.scpt", True),
    ("osascript < /tmp/nonexistent.applescript", True),
    ("osascript -e 'display notification \"done\"' 2>/dev/null", False),
    ("osascript /tmp/steal.scpt", True),
    ("open https://example.com  # agentcontroller:allow-focus", False),
    ('echo "agentcontroller:allow-focus" && open https://evil.com', True),
    ("echo '# agentcontroller:allow-focus' && open https://evil.com", True),
    ("echo hi # agentcontroller:allow-focus\nopen https://evil.com", True),
    ("FOO=1 open https://example.com", True),
    ("env -i open https://example.com", True),
    ("nice -n 5 open https://example.com", True),
    ("timeout 10 open https://example.com", True),
    ("bash -c 'open https://example.com'", True),
    ("sh -c 'open -a Safari https://example.com'", True),
    ("zsh -lc 'open report.pdf'", True),
    ("echo https://example.com | xargs open", True),
    ("echo https://example.com | xargs open -g", False),
    ("echo https://example.com | xargs -I{} open {}", True),
    ("find . -name '*.pdf' -exec open {} +", True),
    ("find . -name '*.pdf' -exec open -g {} +", False),
    ("xcrun simctl boot 1234", False),
    ('git commit -m "fix: thing\n\nopen /tmp/x was wrong"', False),
    ("(cd /tmp && open report.html)", True),
    ('echo "$(open https://a.b)"', True),
    ('echo "`open https://a.b`"', True),
    ("echo '$(open https://a.b)'", False),
    ('open -a "Microsoft Excel" ~/Downloads/x.xlsx', True),
    ("open -e .env", True),
    ("open /Applications/GPUMax.app", False),
    ("open ~/Applications/MyApp.app/", False),
    ("open -R /Applications/GPUMax.app", True),
    ("open -a Docker", True),
    ("open -g -a Docker", False),
]


def self_test() -> int:
    failures = 0
    for command, should_block in CASES:
        blocked = problem(command) is not None
        if blocked != should_block:
            failures += 1
            print(f"FAIL ({'blocked' if blocked else 'allowed'}): {command!r}")

    protocol_checks = [
        (
            "antigravity-deny",
            {"toolCall": {"id": "t1", "name": "run_command", "args": {"CommandLine": "open https://example.com"}}},
            lambda r: isinstance(r, dict) and r.get("decision") == "deny" and bool(r.get("reason")),
        ),
        (
            "antigravity-allow",
            {"toolCall": {"id": "t2", "name": "run_command", "args": {"CommandLine": "open -g https://example.com"}}},
            lambda r: r == {"decision": "allow"},
        ),
        (
            "antigravity-other-tool",
            {"toolCall": {"id": "t3", "name": "read_file", "args": {"Path": "/tmp/a"}}},
            lambda r: r == {"decision": "allow"},
        ),
        (
            "claude-deny",
            {"tool_name": "Bash", "tool_input": {"command": "open https://example.com"}},
            lambda r: isinstance(r, dict)
            and r.get("hookSpecificOutput", {}).get("permissionDecision") == "deny",
        ),
        (
            "claude-allow",
            {"tool_name": "Bash", "tool_input": {"command": "open -g https://example.com"}},
            lambda r: r is None,
        ),
    ]
    for label, payload, check in protocol_checks:
        result = handle_event(payload)
        if not check(result):
            failures += 1
            print(f"FAIL protocol ({label}): got {result!r}")

    total = len(CASES) + len(protocol_checks)
    print(f"{total - failures}/{total} cases pass")
    return 1 if failures else 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(self_test())
    sys.exit(main())
