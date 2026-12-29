#!/usr/bin/env python3
"""Stop workers from loosening lint, compiler, or validation settings.

Usage:
  fm-checks-guard.py --staged [--repo <dir>]
  fm-checks-guard.py --diff <A>..<B> [--repo <dir>]
  fm-checks-guard.py --commit <SHA> [--repo <dir>]
  fm-checks-guard.py --hook-command [--script <path>]
  fm-checks-guard.py --env-file <out-file> [--script <path>]
  fm-checks-guard.py --clear-env-file <out-file>
  fm-checks-guard.py                      (PreToolUse JSON on stdin)
  fm-checks-guard.py --help

Controls:
  - No-op (exit 0) when FM_TASK_ID is unset (non-worker shells and secondmates).
  - Global off-switch: ${XDG_CONFIG_HOME:-$HOME/.config}/firstmate/checks-guard.off.
  - Per-task waiver: non-empty state/<task-id>.checks-allowed.
  - Merge commits (--staged / --commit): skips a settings file only when it is
    identical to a merged-in side (or deleted by a merged-in side); modified,
    unrelated, and HEAD-only deletions are still checked.
  - Stdlib only (Python 3.10+).
"""
import json, os, sys, tempfile

SEV = {"off": 0, "allow": 0, "ignore": 0, "none": 0, "disabled": 0, "silent": 0,
       "info": 1, "hint": 1, "note": 1, "warn": 2, "warning": 2, "error": 3, "deny": 3, "forbid": 4}
SC_SEV = {"error": 1, "warning": 2, "info": 3, "style": 4}
IGNORE_K = {"ignore", "ignores", "extend_ignore", "ignorepatterns", "ignore_patterns", "exclude", "excludes",
            "extend_exclude", "disable", "disabled", "skip", "skips", "per_file_ignores",
            "extend_per_file_ignores", "suppress", "suppressions", "norecursedirs",
            "testpathignorepatterns", "coveragepathignorepatterns", "pathignorepatterns"}
INCLUDE_K = {"select", "extend_select", "include", "files", "extends", "enable", "protected_paths"}
PERM_BOOL = {"skiplibcheck", "skipdefaultlibcheck", "allowjs", "allowunreachablecode", "allowunusedlabels",
             "suppressimplicitanyindexerrors", "ignore_errors", "ignore_missing_imports", "allow_redefinition",
             "allow_untyped_globals", "allow_untyped_defs", "allow_incomplete_defs", "allow_untyped_calls",
             "allow_any_generics", "no_ci", "unsafe_fixes", "skip", "ignore", "disabled"}
NONCHECK_BOOL = {"declaration", "declarationmap", "sourcemap", "inlinesourcemap", "inlinesources", "incremental",
                 "composite", "removecomments", "importhelpers", "esmoduleinterop", "allowsyntheticdefaultimports",
                 "resolvejsonmodule", "isolatedmodules", "noemit", "emitdeclarationonly", "singlequote", "semi",
                 "bracketspacing", "jsxsinglequote", "fullyparallel", "headless", "store_in_repo"}
STRICT_FALSE = {"active", "enabled", "live_evidence", "recommended", "allrules", "warningsaserrors", "failonerror",
                "forceconsistentcasinginfilenames", "exactoptionalpropertytypes", "alwaysstrict",
                "external_sources", "trim_trailing_whitespace", "insert_final_newline", "disable_project_settings"}
MIN_NUM = {"fail_under", "coverage", "cov_fail_under", "min_coverage"}
COV_SUB = {"branches", "functions", "lines", "statements"}
RETRY_K = {"retries", "retry", "max_retries"}
MAX_NUM = {"line_length", "max_line_length", "printwidth", "max_width", "max",
           "cognitive_complexity_threshold", "type_complexity_threshold"}

HOOK_KEYS = ("hook.fm-checks-guard.event", "hook.fm-checks-guard.command")


class ParseErr(Exception): pass
def nk(k): return str(k).lower().replace("-", "_")


def classify(path):
    n = os.path.basename(path)
    if (n.startswith("tsconfig") and n.endswith(".json")) or n in ("biome.json", "biome.jsonc"): return "jsonc"
    if n in ("ruff.toml", ".ruff.toml", "clippy.toml", ".clippy.toml", "rustfmt.toml", ".rustfmt.toml"): return "toml"
    if n in ("pyproject.toml", "Cargo.toml"): return n.split(".")[0].lower()
    if n in ("mypy.ini", ".mypy.ini", ".editorconfig"): return "ini"
    if n == ".shellcheckrc": return "shellcheck"
    if n == "checkstyle.xml": return "xml"
    if n in ("detekt.yml", "detekt.yaml", ".no-mistakes.yaml", ".no-mistakes.yml"): return "yaml"
    if n in (".eslintrc", ".prettierrc"): return "json_or_yaml"
    for p in (".eslintrc.", ".prettierrc.", "eslint.config.", "playwright.config.", "vitest.config.", "jest.config."):
        if n.startswith(p):
            ext = os.path.splitext(n)[1].lower()
            return {".json": "jsonc", ".jsonc": "jsonc", ".yml": "yaml", ".yaml": "yaml", ".toml": "toml"}.get(ext, "opaque")
    return None


def _split_top(s, sep, first_only=False):
    out, buf, q, esc, d = [], [], None, False, 0
    for i, ch in enumerate(s):
        if esc: buf.append(ch); esc = False; continue
        if q:
            buf.append(ch); esc = (ch == "\\" and q == '"')
            if not esc and ch == q: q = None
            continue
        if ch in ('"', "'"): q = ch; buf.append(ch)
        elif ch in "[{(": d += 1; buf.append(ch)
        elif ch in "]})": d -= 1; buf.append(ch)
        elif ch == sep and d == 0 and (sep != ":" or i + 1 == len(s) or s[i + 1].isspace()):
            out.append("".join(buf))
            if first_only: out.append(s[i + 1:]); return out
            buf = []
        else: buf.append(ch)
    if q or d != 0: raise ParseErr("unbalanced delimiter")
    out.append("".join(buf))
    return out


def _strip_comment(line, ws_before=False):
    q, esc = None, False
    for i, ch in enumerate(line):
        if esc: esc = False; continue
        if q:
            esc = (ch == "\\" and q == '"')
            if not esc and ch == q: q = None
        elif ch in ('"', "'"): q = ch
        elif ch == "#" and (not ws_before or i == 0 or line[i - 1].isspace()): return line[:i]
    return line


def _set_dotted(d, key_str, val):
    parts = [p.strip().strip('"').strip("'") for p in _split_top(key_str.strip(), ".")]
    for p in parts[:-1]: d = d.setdefault(p, {})
    d[parts[-1]] = val


def _scalar(s, mode="yaml"):
    s = s.strip()
    if mode == "yaml" and (not s or s.lower() in ("null", "~")): return None
    if mode == "yaml" and s[0] in ("&", "*", "!"): raise ParseErr("unsupported yaml feature")
    if s.startswith(('"""', "'''")) and len(s) >= 6: return s[3:-3]
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"': return json.loads(s)
    if len(s) >= 2 and s[0] == "'" and s[-1] == "'": return s[1:-1].replace("''", "'") if mode == "yaml" else s[1:-1]
    if len(s) >= 2 and s[0] == "[" and s[-1] == "]":
        inner = s[1:-1].strip()
        return [_scalar(x, mode) for x in _split_top(inner, ",") if x.strip()] if inner else []
    if len(s) >= 2 and s[0] == "{" and s[-1] == "}":
        d, inner, sep = {}, s[1:-1].strip(), ("=" if mode == "toml" else ":")
        for item in (_split_top(inner, ",") if inner else []):
            if not item.strip(): continue
            p = _split_top(item, sep, first_only=True)
            if len(p) < 2: raise ParseErr("bad inline map")
            if mode == "toml": _set_dotted(d, p[0], _scalar(p[1], mode))
            else: d[str(_scalar(p[0], mode))] = _scalar(p[1], mode)
        return d
    low = s.lower()
    if low in ("true", "false"): return low == "true"
    if mode != "toml" and low in ("yes", "on", "no", "off"): return low in ("yes", "on")
    for fn in (int, float):
        try: return fn(s.replace("_", ""))
        except ValueError: pass
    if mode == "toml": raise ParseErr(f"bad toml value {s!r}")
    return s


def parse_jsonc(text):
    out, i, n, q, esc = [], 0, len(text), None, False
    while i < n:
        c = text[i]
        if q:
            out.append(c); esc = (not esc and c == "\\")
            if not esc and c == q: q = None
            i += 1
        elif c == '"': q = '"'; out.append(c); i += 1
        elif text[i:i + 2] == "//": i = text.find("\n", i); i = n if i < 0 else i
        elif text[i:i + 2] == "/*":
            j = text.find("*/", i + 2)
            if j < 0: raise ParseErr("unclosed comment")
            i = j + 2
        else: out.append(c); i += 1
    s, res, q, esc = "".join(out), [], None, False
    for i, c in enumerate(s):
        if q:
            res.append(c); esc = (not esc and c == "\\")
            if not esc and c == q: q = None
        elif c == '"': q = '"'; res.append(c)
        elif c == ",":
            j = i + 1
            while j < len(s) and s[j].isspace(): j += 1
            if j >= len(s) or s[j] not in "}]": res.append(c)
        else: res.append(c)
    try: return json.loads("".join(res))
    except Exception as e: raise ParseErr(str(e))


def parse_toml(text):
    try:
        import tomllib
        return tomllib.loads(text)
    except ImportError: pass
    root, cur, buf, depth, tri = {}, None, [], 0, None
    cur = root
    for raw in text.splitlines():
        if tri:
            buf.append(raw)
            if tri in raw: tri = None
            continue
        line = _strip_comment(raw).strip()
        if not line: continue
        buf.append(line)
        q, esc = None, False
        for i, ch in enumerate(line):
            if esc: esc = False
            elif q: esc = (ch == "\\" and q == '"'); q = None if (not esc and ch == q) else q
            elif line[i:i + 3] in ('"""', "'''"):
                if line.find(line[i:i + 3], i + 3) < 0: tri = line[i:i + 3]
                break
            elif ch in ('"', "'"): q = ch
            elif ch in "[{": depth += 1
            elif ch in "]}": depth -= 1
        if depth > 0 or tri: continue
        stmt, buf = "\n".join(buf).strip(), []
        if stmt.startswith("[[") and stmt.endswith("]]"):
            ps = [p.strip().strip('"').strip("'") for p in _split_top(stmt[2:-2], ".")]
            d = root
            for p in ps[:-1]: d = d.setdefault(p, {})
            d.setdefault(ps[-1], []).append({}); cur = d[ps[-1]][-1]
        elif stmt.startswith("[") and stmt.endswith("]"):
            d = root
            for p in [p.strip().strip('"').strip("'") for p in _split_top(stmt[1:-1], ".")]: d = d.setdefault(p, {})
            cur = d
        else:
            p = _split_top(stmt, "=", first_only=True)
            if len(p) < 2: raise ParseErr("bad toml line")
            _set_dotted(cur, p[0], _scalar(p[1], "toml"))
    if buf or depth != 0 or tri: raise ParseErr("unclosed toml block")
    return root


def parse_yaml(text):
    lines = text.splitlines()
    def nxt(i):
        while i < len(lines):
            c = _strip_comment(lines[i], ws_before=True).rstrip()
            if c.strip() and c.strip() not in ("---", "..."): return i, len(c) - len(c.lstrip(" ")), c.lstrip(" ")
            i += 1
        return len(lines), -1, ""
    def block(i, min_ind):
        i, ind, txt = nxt(i)
        if i >= len(lines) or ind < min_ind: return None, i
        if txt == "-" or txt.startswith("- "):
            arr = []
            while i < len(lines):
                i, ci, ct = nxt(i)
                if i >= len(lines) or ci != ind or not (ct == "-" or ct.startswith("- ")): break
                rest = ct[1:].strip(); i += 1
                if not rest: v, i = block(i, ind + 1); arr.append(v); continue
                p = _split_top(rest, ":", first_only=True) if not rest.startswith(("{", "[")) else [rest]
                if len(p) == 2:
                    item = {str(_scalar(p[0])): _scalar(p[1]) if p[1].strip() else None}
                    ni, nind, _ = nxt(i)
                    if nind > ind:
                        sub, i = block(ni, ind + 1)
                        if isinstance(sub, dict): item.update(sub)
                    arr.append(item)
                else: arr.append(_scalar(rest))
            return arr, i
        obj = {}
        while i < len(lines):
            i, ci, ct = nxt(i)
            if i >= len(lines) or ci != ind or ct == "-" or ct.startswith("- "): break
            p = _split_top(ct, ":", first_only=True)
            if len(p) < 2: raise ParseErr(f"bad yaml line: {ct[:24]}")
            key, val = str(_scalar(p[0])), p[1].strip(); i += 1
            if key == "<<": raise ParseErr("yaml merge unsupported")
            if val and val[0] in ("|", ">"):
                blk = []
                while i < len(lines) and (not lines[i].strip() or (len(lines[i]) - len(lines[i].lstrip(" "))) > ind):
                    blk.append(lines[i]); i += 1
                obj[key] = "\n".join(blk)
            elif not val:
                ni, nind, nt = nxt(i)
                obj[key], i = block(ni, nind) if (nind > ind or (nind == ind and (nt == "-" or nt.startswith("- ")))) else (None, i)
            else: obj[key] = _scalar(val)
        return obj, i
    return block(0, 0)[0] or {}


def parse_file(kind, text):
    if not text or not text.strip(): return {}
    if kind == "jsonc": return parse_jsonc(text)
    if kind == "json_or_yaml":
        try: return parse_jsonc(text)
        except ParseErr: return parse_yaml(text)
    if kind in ("toml", "pyproject", "cargo"): return parse_toml(text)
    if kind == "yaml": return parse_yaml(text)
    if kind == "ini":
        import configparser
        cp = configparser.ConfigParser(interpolation=None, strict=False); cp.read_string("[_root]\n" + text)
        return {s: {k: _scalar(v, "ini") for k, v in cp.items(s)} for s in cp.sections()}
    if kind == "shellcheck":
        d = {}
        for raw in text.splitlines():
            line = _strip_comment(raw).strip()
            if not line: continue
            if "=" not in line: raise ParseErr("bad shellcheckrc line")
            k, v = [x.strip() for x in line.split("=", 1)]
            if nk(k) in ("disable", "enable"): d.setdefault(nk(k), []).extend(x.strip() for x in v.split(",") if x.strip())
            else: d[nk(k)] = _scalar(v, "ini")
        return d
    if kind == "xml":
        import xml.etree.ElementTree as ET
        def node(el):
            out = {"_props": {}, "_mods": {}}
            for ch in el:
                if ch.tag == "property" and "name" in ch.attrib: out["_props"][ch.attrib["name"]] = _scalar(ch.attrib.get("value", ""), "ini")
                elif ch.tag == "module":
                    nm = ch.attrib.get("name", "module"); k = nm; idx = 1
                    while k in out["_mods"]: idx += 1; k = f"{nm}#{idx}"
                    out["_mods"][k] = node(ch)
            return out
        try: return node(ET.fromstring(text))
        except Exception as e: raise ParseErr(str(e))
    raise ParseErr("opaque config")


def _sev(v, num_rule=False):
    if isinstance(v, list) and v: return _sev(v[0], num_rule)
    if isinstance(v, dict) and "level" in v: return _sev(v["level"], num_rule)
    if isinstance(v, bool): return 0 if not v else None
    if isinstance(v, int) and num_rule: return {0: 0, 1: 2, 2: 3}.get(v)
    return SEV.get(v.lower()) if isinstance(v, str) else None


def _pytest_opts(old, new):
    import shlex
    toks = lambda v: shlex.split(v) if isinstance(v, str) else ([str(x) for x in v] if isinstance(v, list) else [])
    ot, nt = toks(old), toks(new)
    for f in ("--strict-markers", "--strict-config", "-Werror"):
        if f in ot and f not in nt: return f"removed pytest {f}"
    if any(ot[i:i + 2] == ["-W", "error"] for i in range(len(ot))) and "-Werror" not in nt and not any(nt[i:i + 2] == ["-W", "error"] for i in range(len(nt))):
        return "removed pytest -W error"
    cov = lambda ts: next((float(t.split("=", 1)[1]) if "=" in t else float(ts[i + 1]) for i, t in enumerate(ts)
                           if t.startswith("--cov-fail-under=") or (t == "--cov-fail-under" and i + 1 < len(ts))), None)
    oc, nc = cov(ot), cov(nt)
    if oc is not None and (nc is None or nc < oc): return "lowered pytest --cov-fail-under"
    filt = lambda ts: sum(1 for t in ts if t in ("-k", "-m", "--ignore", "--deselect") or t.startswith(("--ignore=", "--deselect=")) or (not t.startswith("--") and t.startswith(("-k", "-m"))))
    return "added pytest filter/ignore in addopts" if filt(nt) > filt(ot) else None


def diff_loosen(old, new, path=(), kind=""):
    if old == new: return None
    last, in_rules, in_cov = (nk(path[-1]) if path else ""), any(nk(p) in ("rules", "lints") for p in path), any("cov" in nk(p) for p in path)
    if isinstance(old, dict) and isinstance(new, dict):
        if kind == "xml" and last == "_mods":
            for k in old:
                if k not in new: return f"removed checkstyle module {k}"
            for k in new:
                if k not in old and k.split("#")[0].startswith("Suppress"): return f"added checkstyle {k}"
        if kind == "yaml" and last == "commands":
            for k, ov in old.items():
                if new.get(k) != ov: return f"changed commands.{k}"
        for k in sorted(set(old) | set(new), key=str):
            kn, p2, ov, nv = nk(k), path + (str(k),), old.get(k), new.get(k)
            if kn == "addopts" and any(nk(p) == "pytest" for p in path):
                r = _pytest_opts(ov, nv)
                if r: return r
                continue
            if kind == "shellcheck" and kn == "severity" and SC_SEV.get(str(nv).lower(), 4) < SC_SEV.get(str(ov).lower(), 4):
                return f"weakened shellcheck severity ({ov} -> {nv})"
            if k in old and k not in new:
                if isinstance(ov, dict):
                    r = diff_loosen(ov, {}, p2, kind)
                    if r: return r
                elif isinstance(ov, bool) and ov and kn not in PERM_BOOL and kn not in NONCHECK_BOOL: return f"removed {'.'.join(p2)}"
                elif in_rules and (_sev(ov, True) or 0) > 0: return f"removed rule {'.'.join(p2)}"
                elif kn in INCLUDE_K and ov: return f"removed {'.'.join(p2)}"
                elif (kn in MIN_NUM or (in_cov and kn in COV_SUB) or kn in MAX_NUM or kn.startswith("max_")) and isinstance(ov, (int, float)): return f"removed limit {'.'.join(p2)}"
            elif k in new and k not in old:
                if isinstance(nv, dict):
                    if kn in IGNORE_K and nv: return f"added {'.'.join(p2)}"
                    r = diff_loosen({}, nv, p2, kind)
                    if r: return r
                elif isinstance(nv, bool):
                    if nv and kn in PERM_BOOL: return f"enabled {'.'.join(p2)}"
                    if not nv and (kn in STRICT_FALSE or kn.startswith(("strict", "no_", "disallow_", "warn_", "check_"))): return f"disabled {'.'.join(p2)}"
                elif kn in IGNORE_K and nv: return f"added {'.'.join(p2)}"
                elif kn == "filterwarnings" and isinstance(nv, list) and any(str(x).lower().startswith("ignore") for x in nv): return "added ignore in filterwarnings"
                elif in_rules and _sev(nv, True) == 0: return f"disabled rule {'.'.join(p2)}"
                elif kn in RETRY_K and isinstance(nv, (int, float)) and nv > 0: return f"increased {'.'.join(p2)}"
            else:
                r = diff_loosen(ov, nv, p2, kind)
                if r: return r
        return None
    if isinstance(old, list) and isinstance(new, list):
        if last in IGNORE_K and any(x not in old for x in new): return f"added entry to {'.'.join(path)}"
        if last in INCLUDE_K and any(x not in new for x in old): return f"removed entry from {'.'.join(path)}"
        if last == "filterwarnings" and (any(str(x).lower().startswith("ignore") and x not in old for x in new) or any(str(x).lower().startswith("error") and x not in new for x in old)):
            return "loosened filterwarnings"
        if in_rules:
            osv, nsv = _sev(old, True), _sev(new, True)
            if osv is not None and nsv is not None and nsv < osv: return f"weakened rule {'.'.join(path)}"
        for item in new:
            if isinstance(item, dict) and item not in old:
                r = diff_loosen({}, item, path, kind)
                if r: return r
        return None
    if isinstance(old, bool) and isinstance(new, bool):
        if last in PERM_BOOL and not old and new: return f"enabled {'.'.join(path)}"
        if last not in PERM_BOOL and last not in NONCHECK_BOOL and old and not new: return f"turned off {'.'.join(path)}"
        return None
    if isinstance(old, (int, float)) and isinstance(new, (int, float)) and not isinstance(old, bool) and not isinstance(new, bool):
        if in_rules and _sev(old, True) is not None and _sev(new, True) is not None and _sev(new, True) < _sev(old, True): return f"weakened rule {'.'.join(path)}"
        if (last in MIN_NUM or (in_cov and last in COV_SUB) or last.startswith("min_")) and new < old: return f"lowered {'.'.join(path)} ({old} -> {new})"
        if (last in RETRY_K or last in MAX_NUM or last.startswith(("max_", "too_many_")) or (last == "threshold" and not in_cov)) and new > old: return f"increased {'.'.join(path)} ({old} -> {new})"
        return None
    osv, nsv = _sev(old, in_rules), _sev(new, in_rules)
    if osv is not None and nsv is not None and nsv < osv: return f"weakened {'.'.join(path)} ({old} -> {new})"
    return f"changed {'.'.join(path)}" if (last in IGNORE_K and str(new) and str(new) != str(old)) else None


# Settings written as code (playwright/vitest/jest/eslint .ts/.js): only watched settings are compared; anything else passes.
CODE_UP = {"retries", "retry", "maxretries", "maxdiffpixels", "maxdiffpixelratio"}
CODE_SKIP = {"testignore", "grep", "grepinvert", "exclude", "ignores", "ignorepatterns", "ignore", "skip",
             "testpathignorepatterns", "coveragepathignorepatterns", "modulepathignorepatterns", "testnamepattern"}
CODE_NEED = {"testmatch", "testdir", "include", "extends", "testregex", "roots"}
CODE_ON = {"forbidonly", "failonflakytests"}
CODE_OFF = {"passwithnotests", "allowonly", "dangerouslyignoreunhandlederrors"}


def _code_scan(text):
    """Comment-free text plus string spans. Raises when quotes or brackets do not close."""
    out, spans, i, n, d = [], [], 0, len(text), 0
    pos = lambda: sum(map(len, out))
    while i < n:
        c = text[i]
        if text.startswith("//", i): i = text.find("\n", i); i = n if i < 0 else i; continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0: raise ParseErr("unclosed comment")
            out.append(" "); i = j + 2; continue
        prev = next((x.rstrip()[-1] for x in reversed(out) if x.strip()), "")
        rx = c == "/" and prev in "([{,=:!&|?;"
        if c in "\"'`" or rx:
            j, cls = i + 1, False
            while j < n and (cls or text[j] != c):
                if text[j] == "\\": j += 1
                elif rx and text[j] in "[]": cls = text[j] == "["
                elif text[j] == "\n" and c != "`": raise ParseErr("unclosed quote")
                j += 1
            if j >= n: raise ParseErr("unclosed quote")
            st = pos(); out.append(text[i:j + 1]); spans.append((st, st + j + 1 - i)); i = j + 1; continue
        d += (c in "([{") - (c in ")]}")
        if d < 0: raise ParseErr("unbalanced brackets")
        out.append(c); i += 1
    if d: raise ParseErr("unbalanced brackets")
    return "".join(out), spans


def _code_settings(text):
    """{path: [value text, ...]} for every `key: value`, with `const NAME = ...` filled in, and the presets used."""
    import re
    s, spans = _code_scan(text)
    ends = dict(spans); inside = set()
    for a, b in spans: inside.update(range(a, b))
    def value_end(i):
        d = 0
        while i < len(s):
            if i in ends: i = ends[i]; continue
            if s[i] in "([{": d += 1
            elif s[i] in ")]}":
                if d == 0: return i
                d -= 1
            elif s[i] in ",;" and d == 0: return i
            i += 1
        return i
    consts = {}
    for m in re.finditer(r"\b(?:const|let|var)\s+([\w$]+)\s*(?::[^=;\n]+)?=(?![=>])", s):
        if m.start() in inside: continue
        e = value_end(m.end()); v = s[m.end():e]
        if ";" not in v: v = re.split(r"\n(?=\s*(?:const|let|var|export|import|function|module)\b)", v)[0]
        consts[m.group(1)] = v.strip()
    def fill(v, depth=0):
        if depth > 3: return v
        return re.sub(r"(?<![\w$.\"'])([A-Za-z_$][\w$]*)(?![\w$\"']|\s*:)", lambda m: fill(consts[m.group(1)], depth + 1) if m.group(1) in consts else m.group(0), v)
    found, open_keys = [], []
    for m in re.finditer(r"([\"'])([^\"'\n]+)\1\s*:|(?<![\w$.?])([A-Za-z_$][\w$]*)\s*:(?!:)", s):
        if m.start() in inside and m.start() not in ends: continue
        before = s[:m.start()].rstrip()
        if not before or before[-1] not in "{,": continue
        e = value_end(m.end())
        while open_keys and open_keys[-1][1] <= m.start(): open_keys.pop()
        key = m.group(2) or m.group(3)
        found.append((tuple(k for k, _ in open_keys) + (key,), fill(s[m.end():e].strip())))
        open_keys.append((key, e))
    for m in re.finditer(r"(?<=[{,])\s*([A-Za-z_$][\w$]*)\s*(?=[,}])", s):  # shorthand: { retries }
        if m.start() not in inside and m.group(1) in consts: found.append(((m.group(1),), fill(m.group(1))))
    res = {}
    for k, v in found: res.setdefault(k, []).append(v)
    presets = sorted(re.findall(r"[\w$.]*[cC]onfigs?\b[\w$.\[\]\"'/-]*(?:recommended|strict|stylistic|all)[\w-]*", s))
    skips = len(re.findall(r"\b(?:test|it|describe)(?:\.describe)?\.(?:skip|fixme)\s*\(", s))
    return res, presets, skips


def code_loosen(before, after, is_new):
    import re
    (old, op, os_), (new, np, ns) = _code_settings(before), _code_settings(after)
    nums = lambda v: [float(x.replace("_", "")) for x in re.findall(r"(?<![\w$.\"'])\d[\d_]*(?:\.\d+)?", v)]
    def amount(v):  # largest product in the text, so 60 * 1000 counts as 60000
        best = None
        for part in re.split(r"[^\d_.*\s]", v):
            ns_ = nums(part)
            if ns_:
                x = 1.0
                for y in (ns_ if "*" in part else [max(ns_)]): x *= y
                best = x if best is None else max(best, x)
        return best
    lits = lambda v: set(re.findall(r"\"[^\"\n]*\"|'[^'\n]*'|`[^`]*`|/(?:\\.|[^/\n])+/[a-z]*", v))
    if ns > os_: return "added a skipped test"
    if any(np.count(x) < op.count(x) for x in op): return "removed a shared rule set"
    for path in sorted(set(old) | set(new)):
        k, kl, name = path[-1], path[-1].lower(), ".".join(path)
        ol, nl = list(old.get(path, [])), list(new.get(path, []))
        for v in list(ol):  # unchanged or only moved
            if v in nl: ol.remove(v); nl.remove(v)
        if not ol and not nl: continue
        up = [p.lower() for p in path[:-1]]
        for i in range(max(len(ol), len(nl))):
            o, a = (ol[i] if i < len(ol) else None), (nl[i] if i < len(nl) else None)
            if kl.endswith("timeout") or kl in CODE_UP:
                if a is None or (a.startswith("{") and a.endswith("}")): continue
                x, y = (amount(o) if o else None), amount(a)
                if y is None: return f"cannot tell the new value of {name}"
                limit = kl.endswith("timeout")
                if limit and is_new: continue
                if limit and 0 in nums(a) and (o is None or 0 not in nums(o)): return f"removed the limit {name}"
                if x is None and (limit or y > 0): return f"added {name}"
                if x is not None and y > x and not (limit and x == 0): return f"increased {name} ({o} -> {a})"
            elif "rules" in up:
                sev = lambda v: _sev(re.sub(r"^\[\s*", "", v).split(",")[0].strip().strip("\"'`") if not re.match(r"^\[?\s*\d", v) else int(nums(v)[0]), True)
                so, sn = (sev(o) if o is not None else None), (sev(a) if a is not None else None)
                if a is None and (so or 0) > 0: return f"removed rule {k}"
                if o is None and sn == 0: return f"disabled rule {k}"
                if so is not None and sn is not None and sn < so: return f"weakened rule {k}"
            elif kl in COV_SUB and any("cov" in p or "threshold" in p for p in up):
                x, y = (amount(o) if o else None), (amount(a) if a else None)
                if x is not None and (y is None or y < x): return f"lowered {name}"
            elif kl in CODE_SKIP:
                if a is not None and not is_new and (lits(a) - lits(o or "") or (not lits(a) and "".join(a.split()) not in ("[]", "undefined", "false"))): return f"added to {name}"
            elif kl in CODE_NEED or (kl == "name" and "projects" in up):
                if o is not None and (lits(o) - lits(a or "") or (not lits(o) and a is None)): return f"removed from {name}"
            elif kl in CODE_ON:
                if o not in (None, "false") and a in (None, "false"): return f"turned off {name}"
            elif kl in CODE_OFF:
                if a not in (None, "false"): return f"turned on {name}"
            elif kl == "enabled" and any("cov" in p for p in up) and a == "false": return f"turned off {name}"
    return None


def check_change(path, before, after):
    kind = classify(path)
    if not kind or before == after: return None
    if before is not None and after is None: return f"deleted settings file {os.path.basename(path)}"
    if kind == "opaque":
        try: res = code_loosen(before or "", after or "", before is None)
        except ParseErr as e: return f"cannot parse {os.path.basename(path)} safely ({e})"
        return f"loosens checks ({res})" if res else None
    try: ob, na = parse_file(kind, before or ""), parse_file(kind, after or "")
    except ParseErr as e: return f"cannot parse {os.path.basename(path)} safely ({e})"
    if kind == "pyproject":
        ob, na = {k: ob.get("tool", {})[k] for k in ("ruff", "mypy", "pytest") if k in ob.get("tool", {})}, {k: na.get("tool", {})[k] for k in ("ruff", "mypy", "pytest") if k in na.get("tool", {})}
    elif kind == "cargo":
        pick = lambda d: {**({"lints": d["lints"]} if "lints" in d else {}), **({"workspace": {"lints": d["workspace"]["lints"]}} if isinstance(d.get("workspace"), dict) and "lints" in d["workspace"] else {})}
        ob, na = pick(ob), pick(na)
    res = diff_loosen(ob, na, (), kind)
    return f"loosens checks ({res})" if res else None


def is_globally_off():
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    home = os.environ.get("HOME", "").strip()
    base = xdg if xdg else (os.path.join(home, ".config") if home else "")
    return bool(base and os.path.exists(os.path.join(base, "firstmate", "checks-guard.off")))


def is_allowed(tid):
    state = os.environ.get("FM_STATE_OVERRIDE", "").strip()
    if not state:
        home = os.environ.get("FM_HOME", "").strip()
        state = os.path.join(home, "state") if home else os.path.dirname(os.environ.get("FM_TASK_INBOX", ""))
    p = os.path.join(state, f"{tid}.checks-allowed") if state else ""
    try: return bool(p and os.path.isfile(p) and open(p, encoding="utf-8").read().strip())
    except OSError: return False


def stop_msg(path, reason, tid):
    return f"Blocked: {os.path.basename(path)} {reason}.\nTo allow this for task {tid}, the lead can write a reason to state/{tid}.checks-allowed."


def _sh_quote(s):
    return "'" + s.replace("'", "'\\''") + "'"


def build_hook_command(script_path=None):
    sp = os.path.realpath(__file__) if script_path is None else script_path
    q = _sh_quote(sp)
    return (
        '[ -n "${FM_TASK_ID:-}" ] || exit 0; '
        'cg_base=${XDG_CONFIG_HOME:-}; '
        '[ -n "$cg_base" ] || cg_base=${HOME:+$HOME/.config}; '
        '[ -n "$cg_base" ] && [ -e "$cg_base/firstmate/checks-guard.off" ] && exit 0; '
        f'[ -r {q} ] || exit 0; '
        f'exec python3 {q} --staged'
    )


def _atomic_write_text(out_path, content):
    parent = os.path.dirname(os.path.abspath(out_path))
    tmp = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            dir=parent,
            prefix=os.path.basename(out_path) + ".",
            delete=False,
            encoding="utf-8",
        ) as fh:
            tmp = fh.name
            fh.write(content)
        os.replace(tmp, out_path)
        return 0
    except OSError as e:
        if tmp:
            try: os.unlink(tmp)
            except OSError: pass
        print(f"error: cannot write checks-guard env file {out_path}: {e}", file=sys.stderr)
        return 1


def write_env_file(out_path, clear=False, script_path=None):
    raw_count = os.environ.get("GIT_CONFIG_COUNT", "")
    if raw_count == "":
        count = 0
    else:
        if not (raw_count.isascii() and raw_count.isdigit()):
            print("error: invalid inherited GIT_CONFIG_COUNT", file=sys.stderr)
            return 1
        stripped = raw_count.lstrip("0") or "0"
        if len(stripped) > 10 or int(stripped) > 2147483647:
            print("error: inherited GIT_CONFIG_COUNT cannot be extended", file=sys.stderr)
            return 1
        count = int(stripped)

    kept = []
    for i in range(count):
        k = os.environ.get(f"GIT_CONFIG_KEY_{i}", "")
        v = os.environ.get(f"GIT_CONFIG_VALUE_{i}", "")
        if k.lower() in HOOK_KEYS:
            continue
        kept.append((k, v))

    if clear:
        if len(kept) == count:
            return _atomic_write_text(out_path, "true\n")
        parts = []
        for idx, (k, v) in enumerate(kept):
            parts.append(f"GIT_CONFIG_KEY_{idx}={_sh_quote(k)}")
            parts.append(f"GIT_CONFIG_VALUE_{idx}={_sh_quote(v)}")
        parts.append(f"GIT_CONFIG_COUNT={len(kept)}")
        return _atomic_write_text(out_path, "export " + " ".join(parts) + "\n")

    if len(kept) > 2147483645:
        print("error: inherited GIT_CONFIG_COUNT cannot be extended", file=sys.stderr)
        return 1
    kept.append(("hook.fm-checks-guard.event", "pre-commit"))
    kept.append(("hook.fm-checks-guard.command", build_hook_command(script_path)))
    parts = []
    for idx, (k, v) in enumerate(kept):
        parts.append(f"GIT_CONFIG_KEY_{idx}={_sh_quote(k)}")
        parts.append(f"GIT_CONFIG_VALUE_{idx}={_sh_quote(v)}")
    parts.append(f"GIT_CONFIG_COUNT={len(kept)}")
    return _atomic_write_text(out_path, "export " + " ".join(parts) + "\n")


def _merge_parents(git, repo, args):
    if "--staged" in args:
        p = git("rev-parse", "--git-path", "MERGE_HEAD")
        if p.returncode != 0 or not p.stdout.strip(): return []
        mh = p.stdout.strip()
        if not os.path.isabs(mh): mh = os.path.join(repo, mh)
        try: return [ln.strip() for ln in open(mh, encoding="utf-8").read().splitlines() if ln.strip()]
        except OSError: return []
    if "--commit" in args:
        sha = args[args.index("--commit") + 1]
        p = git("rev-list", "--parents", "-n", "1", sha)
        toks = p.stdout.strip().split() if p.returncode == 0 else []
        return toks[2:] if len(toks) > 2 else []
    return []


def _same_as_merged_in(git, base, head, old_p, new_p, st, merge_parents):
    if not merge_parents: return False
    if st[0] == "D":
        for mp in merge_parents:
            if git("cat-file", "-e", f"{mp}:{old_p}").returncode == 0: continue
            mb = git("merge-base", base, mp)
            if mb.returncode == 0 and mb.stdout.strip() and git("cat-file", "-e", f"{mb.stdout.strip()}:{old_p}").returncode == 0:
                return True
        return False
    cur = git("rev-parse", "--verify", "-q", f"{head}:{new_p}")
    if cur.returncode != 0 or not cur.stdout.strip(): return False
    cur_oid = cur.stdout.strip()
    for mp in merge_parents:
        m = git("rev-parse", "--verify", "-q", f"{mp}:{new_p}")
        if m.returncode == 0 and m.stdout.strip() == cur_oid:
            return True
    return False


def run_git_check(args, tid):
    import subprocess
    repo = args[args.index("--repo") + 1] if "--repo" in args else os.getcwd()
    git = lambda *a: subprocess.run(["git", "-C", repo, *a], capture_output=True, text=True)
    if "--staged" in args: r, base, head = git("diff", "--cached", "--name-status", "-z"), "HEAD", ""
    elif "--commit" in args: sha = args[args.index("--commit") + 1]; r, base, head = git("diff-tree", "--first-parent", "-m", "--root", "-r", "--no-commit-id", "--name-status", "-z", sha), f"{sha}^", sha
    else: base, head = args[args.index("--diff") + 1].split("..", 1); r = git("diff", "--name-status", "-z", base, head)
    toks, i, merge_parents = [t for t in r.stdout.split("\0") if t], 0, None
    while i < len(toks):
        st = toks[i]; i += 1
        old_p, new_p, i = (toks[i], toks[i + 1], i + 2) if st[0] in ("R", "C") else (toks[i], toks[i], i + 1)
        if not classify(new_p) and not classify(old_p): continue
        if merge_parents is None: merge_parents = _merge_parents(git, repo, args)
        if _same_as_merged_in(git, base, head, old_p, new_p, st, merge_parents): continue
        b = None if st[0] == "A" else (git("show", f"{base}:{old_p}").stdout if git("cat-file", "-e", f"{base}:{old_p}").returncode == 0 else None)
        a = None if st[0] == "D" else git("show", f"{head}:{new_p}").stdout
        reason = check_change(new_p if a is not None else old_p, b, a)
        if reason: print(stop_msg(new_p if a is not None else old_p, reason, tid), file=sys.stderr); return 1
    return 0


def _opt_value(args, flag):
    if flag not in args: return None
    idx = args.index(flag)
    if idx + 1 >= len(args):
        print(f"error: {flag} requires a value", file=sys.stderr)
        sys.exit(2)
    return args[idx + 1]


def main():
    args = sys.argv[1:]
    if "-h" in args or "--help" in args:
        print((__doc__ or "").strip())
        return 0
    if "--hook-command" in args:
        print(build_hook_command(_opt_value(args, "--script")))
        return 0
    if "--env-file" in args:
        return write_env_file(_opt_value(args, "--env-file"), clear=False, script_path=_opt_value(args, "--script"))
    if "--clear-env-file" in args:
        return write_env_file(_opt_value(args, "--clear-env-file"), clear=True)

    tid = os.environ.get("FM_TASK_ID", "").strip()
    if not tid or is_globally_off() or is_allowed(tid): return 0
    if any(f in args for f in ("--staged", "--diff", "--commit")): return run_git_check(args, tid)
    try: data = json.load(sys.stdin)
    except Exception: return 0
    is_agy = "toolCall" in data
    tool = data["toolCall"]["name"] if is_agy else data.get("tool_name", "")
    inp = data["toolCall"].get("args", {}) if is_agy else data.get("tool_input", {})
    path = inp.get("Path") if is_agy else inp.get("file_path")
    if not path or not classify(path):
        if is_agy: print("{}")
        return 0
    before = open(path, encoding="utf-8").read() if os.path.isfile(path) else None
    after = before or ""
    if tool in ("Write", "write_file"):
        c = inp.get("Content", "") if is_agy else inp.get("content", "")
        after = (after + c) if (is_agy and inp.get("Append")) else c
    elif tool in ("Edit", "MultiEdit", "edit_file"):
        edits = (inp.get("Edits") or [inp]) if is_agy else (inp.get("edits") if tool == "MultiEdit" else [inp])
        for e in edits or []:
            o, n = (e.get("Target", ""), e.get("Replacement", "")) if is_agy else (e.get("old_string", ""), e.get("new_string", ""))
            if o and o in after: after = after.replace(o, n) if (is_agy or e.get("replace_all")) else after.replace(o, n, 1)
    reason = check_change(path, before, after)
    if reason:
        msg = stop_msg(path, reason, tid)
        print(json.dumps({"decision": "deny", "reason": msg} if is_agy else {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": msg}}))
    elif is_agy: print("{}")
    return 0


if __name__ == "__main__": sys.exit(main())
