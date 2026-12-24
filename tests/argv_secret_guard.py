#!/usr/bin/env python3
"""No secret in the arguments of a process (AB-3305).

Every user of a server can read the command line of a running program when
/proc is not hidden, and the installer runs before it is. This test reads the
shell scripts and the run: steps of the workflows and fails when a variable
that holds a secret, or something made from one (its base64, a header), is in
the arguments of a program. A secret goes on stdin, from printf or a
here-string (bash does both itself), into a root-only file or through
"curl -K -".

It goes by names: SECRET_WORDS, SECRET_NAMES and what is assigned from them
in the same function. A function that puts its own arguments on a command line
counts as a program. Programs in other languages inside the scripts (awk,
PHP) are not read.

Needs python3 only: python3 tests/argv_secret_guard.py
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Finding: ticket and reason. One entry covers one place.
EXCEPTIONS = {
    "install.sh: option --ssh-key":
        "AB-3305: kept for existing scripts, an https:// address prints a warning; --ssh-key-file is the safe way",
}

SECRET_WORDS = {"pass", "password", "passwd", "passphrase", "pw", "pwd", "secret", "token", "credential",
                "credentials", "cred", "creds", "webhook", "hash", "license", "licence"}
SECRET_NAMES = re.compile(r"^ssh_key_arg$|(^|_)(api|private|access|deploy)_?key$", re.I)
# A name that ends so is not the secret itself.
HARMLESS_ENDS = {"file", "path", "dir", "tmp", "note", "name", "id", "type", "len", "count", "re", "given"}

# What bash does itself: no process, so nothing in the process list.
BUILTINS = set("printf echo [ [[ (( : test unset read return case for select set shift local declare readonly export "
               "typeset trap mapfile readarray let wait true false exit cd umask break continue hash type shopt".split())
DECLARE = {"local", "declare", "readonly", "export", "typeset"}
# Words before a command that leave it a command.
PREFIXES = {"if", "then", "elif", "else", "while", "until", "do", "!", "{", "time", "command", "builtin", "exec", "eval"}

PRINTS = "output_of_"
STORED = PRINTS + "stored_secret"  # what a program read from where a secret is kept
READERS = {"cat", "head", "tail", "sed", "awk", "grep", "cut", "tr", "jq", "base64"}
HERE = "\2"  # before the here-string of a read
QUOTED = "\1"  # a "$" in single quotes: bash does not expand it there, eval and bash -c do
ACTIONS_SECRET = r"\$\{\{[^}]*(?:\bsecrets\b|\bgithub\.token\b)"
VAR = re.compile(r"\$\{?[#!]?([A-Za-z_][A-Za-z0-9_]*|[1-9@*])")
ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)(?:\[[^\]]*\])?\+?=(.*)$", re.S)
OPTION = re.compile(r"^\s*(?:--[\w-]+=?\*?\s*\|\s*)*--([\w-]+)=\*", re.M)


def secret_name(name):
    if name.startswith(PRINTS):
        return name == STORED
    if SECRET_NAMES.search(name):
        return True
    if name in ("PWD", "OLDPWD"):
        return False
    words = re.sub(r"([a-z])([A-Z])", r"\1_\2", name).lower().replace("-", "_").split("_")
    return words[-1] not in HARMLESS_ENDS and any(w.rstrip("0123456789") in SECRET_WORDS for w in words)


def kept_secret(name):
    """$password_file holds a secret although its name is none."""
    words = name.split("_")
    return len(words) > 1 and words[-1].lower() in HARMLESS_ENDS - {"note", "re", "given", "len", "count"} and secret_name("_".join(words[:-1]))


class Parser:
    """Cuts a script into commands: lists of words with the quotes taken off.

    Text bash does not expand has no "$" left. The output of $(...) stands for
    the variables used in it. Targets of redirections and here-strings, the
    inside of <(...) and here-documents are no arguments and are left out."""

    def __init__(self, text):
        self.s = text
        self.i = 0
        self.commands = []
        self.scripts = []  # here-documents with a quoted end: scripts written to a file
        self.heredocs = []

    def parse(self, end=""):
        """Reads commands up to the character end; returns the text of them all."""
        s, words, word, seen = self.s, [], None, []
        piped = ""  # what the command before a "|" was given
        redirect = False

        def finish_word():
            nonlocal word, redirect
            if word is not None:
                if redirect:
                    if redirect == "<<<" and "read" in words:
                        words.append(HERE + word)
                    redirect = False
                else:
                    words.append(word)
                seen.append(word)
            word = None

        def finish(pipe=False):
            nonlocal words, piped
            finish_word()
            if "xargs" in words:  # makes arguments of what it reads
                words.append(piped)
            if words:
                self.commands.append(words)
            piped = " ".join(words + [piped]) if pipe else ""
            words = []

        while self.i < len(s):
            c = s[self.i]
            first = next((w for w in words if w not in PREFIXES), "")
            inside = first if first == "((" or first == "[[" and "]]" not in words and word != "]]" else ""
            if c == end and not inside:
                self.i += 1
                break
            if c == "\\":
                if s[self.i + 1:self.i + 2] != "\n":
                    word = (word or "") + s[self.i + 1:self.i + 2].replace("$", "")
                self.i += 2
            elif c in "'\"`$":
                word = (word or "") + self.expansion(c)
            elif c == "#" and word is None:
                while self.i < len(s) and s[self.i] != "\n":
                    self.i += 1
            elif c in " \t":
                finish_word()
                self.i += 1
            elif c == "\n":
                if inside:
                    finish_word()
                else:
                    finish()
                self.i += 1
                self.read_heredocs()
            elif inside:
                word = (word or "") + c
                self.i += 1
                if inside == "((" and s[self.i - 1:self.i + 1] == "))":
                    self.i += 1
                    finish()
            elif c in "<>" and s[self.i + 1:self.i + 2] == "(":
                self.i += 2
                self.parse(")")
                word = (word or "") + "/dev/fd/63"
            elif c in "<>":
                if word is not None and word.isdigit():
                    word = None
                finish_word()
                m = re.compile(r"<<<|<<-?|[<>]+[&|]?").match(s, self.i)
                self.i = m.end()
                if m.group() in ("<<", "<<-"):
                    m = re.compile(r"[ \t]*(['\"\\]?)([\w.]+)['\"]?").match(s, self.i)
                    self.heredocs.append((m.group(2), bool(m.group(1))))
                    self.i = m.end()
                else:
                    redirect = m.group()
            elif c == "&" and s[self.i + 1:self.i + 2] == ">":
                finish_word()
                self.i += 1
            elif c == "(" and word is not None and word.endswith("="):  # an array
                self.i += 1
                word += self.parse_array()
            elif s.startswith("((", self.i) and word is None and not first:
                words.append("((")
                self.i += 2
            elif c in ";|&()":
                finish(c == "|")
                self.i += 1
            else:
                word = (word or "") + c
                self.i += 1
        finish()
        return " ".join(seen)

    def parse_array(self):
        before = len(self.commands)
        text = self.parse(")")
        # The elements are no command; what ran in $(...) among them is one.
        if len(self.commands) > before:
            self.commands.pop()
        return text

    def expansion(self, c):
        s = self.s
        if c == "'":
            j = s.find("'", self.i + 1)
            j = len(s) if j < 0 else j
            text, self.i = s[self.i + 1:j], j + 1
            return text.replace("$", QUOTED)
        if c == '"':
            self.i += 1
            text = ""
            while self.i < len(s) and s[self.i] != '"':
                if s[self.i] == "\\":
                    text += s[self.i + 1:self.i + 2].replace("$", "")
                    self.i += 2
                elif s[self.i] in "$`":
                    text += self.expansion(s[self.i])
                else:
                    text += s[self.i]
                    self.i += 1
            self.i += 1
            return text
        if c == "`":
            self.i += 1
            return self.parse("`")
        if s.startswith("$'", self.i):  # \' does not end it
            m = re.compile(r"\$'(?:[^'\\]|\\.)*'", re.S).match(s, self.i)
            self.i = m.end()
            return ""
        if s.startswith("$((", self.i):
            return self.braces("(", ")")
        if s.startswith("$(", self.i):
            self.i += 2
            first = len(self.commands)
            names = VAR.findall(self.parse(")"))
            # What a function of the script prints: see printers in script_findings.
            inner = self.commands[first:]
            if any(secret_name(w) for words in inner for w in words[1:] if re.match(r"^\w+$", w)) or \
                    (not inner or any(READERS.intersection(words) for words in inner)) and any(kept_secret(n) for n in names):
                names.append(STORED)
            names += [PRINTS + w for words in inner for w in words if re.match(r"^\w+$", w)]
            return " ".join("${%s}" % name for name in names)
        if s.startswith("${", self.i):
            return self.braces("{", "}")
        self.i += 1
        return "$"

    def braces(self, left, right):
        s, start, depth = self.s, self.i, 0
        self.i += 1
        text = "$"
        while self.i < len(s):
            c = s[self.i]
            if c == "\\":
                self.i += 2
                continue
            if c == '"' or s.startswith("$(", self.i) or s.startswith("${", self.i):
                text += self.expansion(c)
                continue
            text += c
            self.i += 1
            depth += (c == left) - (c == right)
            if depth == 0:
                return text
        raise ValueError("no end of " + s[start:start + 40])

    def read_heredocs(self):
        for name, quoted in self.heredocs:
            m = re.compile(r"(.*?)^\t*%s$" % re.escape(name), re.S | re.M).match(self.s, self.i)
            if not m:
                raise ValueError("no end of here-document " + name)
            if quoted or m.group(1).startswith("#!"):
                self.scripts.append(m.group(1))
            self.i = m.end()
        self.heredocs = []


def functions(text):
    """The script as {function: its body}; "" holds the rest."""
    parts = {"": ""}
    name = until = ""
    for line in text.split("\n"):
        here = re.search(r"(?<!<)<<-?\s*['\"\\]?([A-Za-z_]\w*)", line)
        if until or here:  # a here-document may hold functions of its own
            parts[name] = parts.get(name, "") + line + "\n"
            until = "" if line.lstrip("\t") == until else until or here.group(1)
            continue
        m = re.match(r"^(\w+)\(\) *\{(.*)$", line)
        if m:
            one = re.match(r"^(.*)\}\s*(#.*)?$", m.group(2))
            if one:
                parts[m.group(1)] = one.group(1)
                continue
            name, line = m.group(1), m.group(2)
        elif line == "}":
            name = ""
            continue
        parts[name] = parts.get(name, "") + line + "\n"
    return parts


def leaks(commands, launchers, known, seeds=(), extra=(), printers=False):
    """The (variable, program) pairs of commands with a secret argument: one of
    seeds, or without them one with a secret name or in extra."""
    tainted = set(seeds) | set(extra)

    def secret(text):
        for name in VAR.findall(text):
            if name in tainted or not seeds and secret_name(name):
                return name
        return ""

    found = []
    for last in (False, False, False, True):
        for words in commands:
            words = list(words)
            while words and words[0] in PREFIXES:
                words.pop(0)
            if words[:1] == ["for"] and len(words) > 3 and secret(" ".join(words[3:])):
                tainted.add(words[1])
            if words[:2] == ["printf", "-v"] and secret(" ".join(words[3:])):
                tainted.add(words[2])
            if words[:1] == ["read"] and any(w.startswith(HERE) and secret(w) for w in words):
                tainted.update(w for w in words[1:] if re.match(r"^[A-Za-z_]\w*$", w))
            declares = bool(words) and words[0] in DECLARE
            for w in words[1:] if declares else words[:]:
                m = ASSIGN.match(w)
                if m and secret(m.group(2)) and re.split("_", m.group(1).lower())[-1] not in HARMLESS_ENDS:
                    tainted.add(m.group(1))
                if not declares:
                    if not m:
                        break
                    words.pop(0)
            if not last or not words or words[0] in BUILTINS and not printers or words[0] in known and words[0] not in launchers:
                continue
            for w in words:
                name = secret(w)
                if name and (not printers or words[0] in launchers):
                    found.append((name, words[0]))
                    break
    return found


def script_findings(path, text, extra=()):
    bodies, queue = [], [text]
    runs_text = {"eval"} | {name for name, body in functions(text).items() if name and re.search(r"\beval\b", body)}
    while queue:
        for name, body in functions(queue.pop()).items():
            p = Parser(body)
            p.parse()
            bodies.append((name, p.commands))
            queue += p.scripts
            for words in p.commands:
                if runs_text.intersection(words) or "-c" in words and {"bash", "sh"}.intersection(words):
                    queue += [w.replace(QUOTED, "$") for w in words if QUOTED in w]
    known = {name for name, _ in bodies if name}
    launchers = set()
    while True:
        more = {name for name, commands in bodies if name and leaks(commands, launchers, known, "123456789@*")}
        if more <= launchers:
            break
        launchers |= more
    # A function that prints a secret hands it to whoever reads its output.
    extra, before = set(extra), -1
    while len(extra) != before:
        before = len(extra)
        for name, commands in bodies:
            if name and leaks(commands, {"printf", "echo", "cat"}, known, extra=extra, printers=True):
                extra.add(PRINTS + name)
    found = []
    for name, commands in bodies:
        for variable, program in leaks(commands, launchers, known, extra=extra):
            found.append("%s: $%s in the arguments of %s%s" % (path, variable, program, " in " + name if name else ""))
    for option in OPTION.findall(text):
        if secret_name(option) or option.endswith("-key") or option == "key":
            found.append("%s: option --%s" % (path, option))
    return found


def workflow_findings(path, text):
    found, lines, i = [], text.split("\n"), 0
    # An environment variable made from a secret is one, whatever its name.
    extra = re.findall(r"(?m)^\s*(?:- )?([A-Za-z_]\w*):.*" + ACTIONS_SECRET, text)
    while i < len(lines):
        m = re.match(r"^(\s*(?:- )?)run:\s*(.*)$", lines[i])
        i += 1
        if not m:
            continue
        script = m.group(2)
        if re.match(r"^[|>]", script):
            script = ""
            while i < len(lines) and (not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > len(m.group(1))):
                script += lines[i] + "\n"
                i += 1
        if len(script) > 1 and script[0] == script[-1] and script[0] in "'\"":  # YAML's own quotes
            script = script[1:-1].replace("''", "'") if script[0] == "'" else script[1:-1].replace('\\"', '"')
        # GitHub puts the value into the script before bash sees it.
        if re.search(ACTIONS_SECRET, script) or \
                any(n in extra or secret_name(n) for n in re.findall(r"\$\{\{[^}]*\benv\.(\w+)", script)):
            found.append("%s: a secrets expression in a run step" % path)
        script = re.sub(r"\$\{\{.*?\}\}", "x", script)
        found += script_findings(path, re.sub(r"(?m)^ +", "", script), extra)
    return found


def lost_places(text):
    """The functions the parser does not read to their end (a quote or a
    bracket it got wrong): a secret planted there must be found."""
    lost = []
    for name, body in functions(text).items():
        p = Parser(body + 'planted "$token"\n')
        p.parse()
        if ("token", "planted") not in leaks(p.commands, set(), set()):
            lost.append(name)
    return lost


def check_repository():
    found, problems, read = [], [], 0
    for folder, dirs, files in os.walk(ROOT):
        dirs[:] = [d for d in dirs if d != ".git" and os.path.join(folder, d) != os.path.join(ROOT, "tests")]
        for name in sorted(files):
            full = os.path.join(folder, name)
            path = os.path.relpath(full, ROOT)
            check = {".sh": script_findings, ".yml": workflow_findings, ".yaml": workflow_findings}.get(os.path.splitext(name)[1])
            if check:
                with open(full, encoding="utf-8") as f:
                    text = f.read()
                found += check(path, text)
                if name.endswith(".sh"):
                    problems += ["guard: %s: %s is not read to its end" % (path, f or "the script") for f in lost_places(text)]
                read += 1
    if read < 4:
        problems.append("the guard did not read the repository: %d files" % read)
    for f in sorted(set(found)):
        if f not in EXCEPTIONS or found.count(f) > 1:
            problems.append(f + ": pass it on stdin, in a root-only file or with curl -K -")
    for e, why in EXCEPTIONS.items():
        if e not in found:
            problems.append("exception %r matches nothing any more: remove it" % e)
        if not re.match(r"^AB-\d+: .{20,}", why):
            problems.append("exception %r names no ticket and reason" % e)
    return problems


# The guard itself, on the defects it is there for and on their fixes.
BAD = {
    "the key download before the fix": 'f() {\n    if ! raw=$(curl -fsSL "$SSH_KEY_ARG"); then\n        return 1\n    fi\n}\n',
    "a variable made from it": 'f() {\n    local url="$SSH_KEY_ARG"\n    esc="${url//\\"/x}"\n    curl -fsSL "$esc"\n}\n',
    "a password option": 'mysql -uroot "-p$password" -e "SELECT 1"',
    "an encoded value": 'b64=$(printf %s "$token" | base64)\ncurl -H "Authorization: Basic $b64" https://example.com',
    "an encoded value, in place": 'curl -H "Authorization: Basic $(printf %s "$token" | base64)" https://example.com',
    "an argument list": 'args=(-u root)\nargs+=("-p$password")\nmysql "${args[@]}"',
    "through a function": 'run() {\n    timeout 5 "$@"\n}\nrun mysql "-p$password"',
    "through two functions": 'a() { b "$1"; }\nb() {\n    local x="$1"\n    curl "$x"\n}\na "$token"',
    "after a pipe": 'echo x | openssl dgst -hmac "$secret"',
    "over two lines": 'curl -fsS \\\n    -H "X: $token" https://example.com',
    "inside <(...)": 'curl -H @<(tool "$token") https://example.com',
    "an environment prefix does not hide it": 'LC_ALL=C curl "$token"',
    "a script in a here-document": "cat >x <<'EOF'\n#!/bin/bash\ncurl \"$token\"\nEOF\n",
    "a script written in parts": "{\n    printf '#!/bin/bash'\n    cat <<'EOF'\numask 077\ncurl \"$token\"\nEOF\n} >x",
    "printed by a function": 'get() {\n    printf %s "$password" | base64\n}\nvalue=$(get)\ntool "$value"',
    "encoded, through xargs": 'printf %s "$token" | base64 | xargs tool',
    "single quotes that a function evaluates": "run() {\n    eval \"$1\"\n}\nrun 'tool \"$password\"'",
    "bash -c": "bash -c 'tool \"$password\"'",
    "read from its file": 'curl -H "Authorization: Bearer $(cat "$token_file")" https://example.com',
    "read from its file by bash": 'mysql "-p$(<"$password_file")"',
    "read by a function": 'ini() { awk x "$1"; }\nmysqladmin -p"$(ini "$CNF" client password)" ping',
    "printf -v": "printf -v auth 'Basic %s' \"$token\"\ncurl -H \"$auth\" https://example.com",
    "read from a here-string": 'read -r value <<<"$token"\ncurl "$value"',
    "through xargs": 'printf %s "$token" | xargs tool',
    "an upper case name": 'tool "$API_KEY"',
    "an option": 'case "$arg" in\n    --api-token=*) x="${arg#--api-token=}" ;;\nesac',
}
GOOD = {
    "the key download": 'printf \'url = "%s"\\n\' "$SSH_KEY_ARG" | curl -q -fsL -K -',
    "a statement on stdin": "printf \"ALTER USER x IDENTIFIED BY '%s'\" \"$password\" | mysql --no-defaults 2>&1 >/dev/null",
    "a here-string": 'grep -c . <<<"$password"',
    "the environment": 'DB_PASS="$pass" awk \'{ print $1, ENVIRON["DB_PASS"] }\' file',
    "a file written": 'printf %s "$password" >"$login"; chmod 600 "$login"',
    "a test": 'if [[ -n "$pass" && "$user$pass" == *\\"* ]]; then echo no; fi',
    "a function that only prints": 'say() { echo "$1"; }\nsay "$password"',
    "a file name": 'cat "$password_file"',
    "a comment": '# curl "$token"\ntrue',
    "single quotes": "grep 'a $token' file",
    "a file option": 'case "$arg" in\n    --ssh-key-file=*) x=1 ;;\nesac',
}


def check_guard():
    problems = []
    for name, script in BAD.items():
        if len(script_findings("x.sh", script)) != 1:
            problems.append("guard: %s: want one finding, got %s" % (name, script_findings("x.sh", script)))
    for name, script in GOOD.items():
        if script_findings("x.sh", script):
            problems.append("guard: %s: found %s" % (name, script_findings("x.sh", script)))
    step = "steps:\n  - name: x\n    env:\n      T: ${{ secrets.T }}\n    run: |\n      %s\n  - run: true\n"
    got = workflow_findings("x.yml", "steps:\n  - run: 'tool \"$TOKEN\"'\n")
    if len(got) != 1:
        problems.append("guard: a quoted run step: want 1, got %s" % got)
    for script, want in (('curl "${{ secrets.T }}"', 1), ('curl "${{ secrets[\'T\'] }}"', 1), ('curl "${{ env.T }}"', 1), ('curl "${{ env.CHANNEL }}"', 0), ('curl "$GH_TOKEN"', 1), ('curl "$(printf %s "$T" | base64)"', 1), ('printf %s "$GH_TOKEN" | x', 0)):
        got = workflow_findings("x.yml", step.replace("%s", script, 1))
        if len(got) != want:
            problems.append("guard: workflow step %s: want %d, got %s" % (script, want, got))
    return problems


if __name__ == "__main__":
    failed = check_guard() + check_repository()
    for problem in failed:
        print("FAIL: " + problem)
    print("argv_secret_guard: %d cases and the repository checked, %d problems" % (len(BAD) + len(GOOD) + 8, len(failed)))
    sys.exit(1 if failed else 0)
