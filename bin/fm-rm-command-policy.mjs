#!/usr/bin/env node
// Semantic policy for the rm-guard: does a shell command remove a path that
// becomes a removal from the filesystem root when one of its variables is empty?
//
// Claude Code stops at a permission prompt for that shape even in bypass
// permissions mode, and an unattended session then waits at it. This policy
// names the same shape before the prompt and returns the rewrite that runs
// without one. docs/rm-guard.md owns the contract and the recorded evidence.
//
// Denied: an `rm` or `rmdir` operand that starts with a variable nothing in the
// command proves nonempty and that, with every such variable empty, is
//   - the root itself                      "$S/"   "$S/$T"
//   - a glob directly under the root       $S/*    "$S"/[12].md    $S/{a,b}
//   - a top-level system directory         "$S/usr"  (only when the command
//     never assigns the variable and this process has no value for it)
// A variable is proven nonempty by a `${NAME:?}` guard, a nonempty literal
// default, or an earlier `NAME=<nonempty literal>` or `export NAME=<literal>` in
// the same command. $HOME and $PWD are normally set, so a guard would not
// change Claude Code's answer about them, and they are left alone.
//
// The shell tokenizer and command-position analysis come from
// bin/fm-arm-command-policy.mjs, the sole owner of firstmate's shell
// classification. Nothing here evaluates, expands, sources, or runs any byte of
// the submitted command, and syntax the tokenizer cannot read is allowed: the
// prompt this guard gets ahead of is still there behind it.

import { Lexer, splitProgram, commandPosition, shellInvocation } from "./fm-arm-command-policy.mjs";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

const REMOVERS = new Set(["rm", "rmdir"]);
// Programs that run a later word of their own as the command.
const RUNNERS = new Set(["xargs", "find", "nice", "ionice", "stdbuf", "setsid", "time", "builtin", "doas"]);
const KEYWORDS = new Set(["if", "then", "elif", "else", "while", "until", "do", "!", "time"]);
const NORMALLY_SET = new Set(["HOME", "PWD"]);
const SYSTEM_DIRECTORIES = new Set([
  "bin", "boot", "dev", "etc", "home", "lib", "lib64", "mnt", "opt", "proc", "root", "run", "sbin", "srv", "sys",
  "tmp", "usr", "var", "Applications", "Library", "System", "Users", "Volumes",
]);
const MAX_DEPTH = 8;

const basename = (value) => value.split("/").filter(Boolean).at(-1) || value;

// One ${...} body or bare $NAME: the variable it reads, whether its value may be
// empty, and whether replacing it with ${NAME:?} keeps its meaning.
function describeExpansion(body) {
  const match = body.match(/^([A-Za-z_][A-Za-z0-9_]*|[0-9]+)([\s\S]*)$/);
  if (!match) return { mayBeEmpty: false };
  const [, name, operator] = match;
  if (operator.startsWith("[")) return { mayBeEmpty: false };
  if (operator === "") return { name, mayBeEmpty: true, guardable: true };
  if (operator.startsWith(":?")) return { mayBeEmpty: false };
  if (operator.startsWith("?")) return { name, mayBeEmpty: true, guardable: true };
  const fallback = operator.match(/^:?[-=]([\s\S]*)$/);
  if (fallback) return fallback[1] === "" ? { name, mayBeEmpty: true, guardable: true } : { mayBeEmpty: false };
  return { name, mayBeEmpty: true, guardable: false };
}

// Split one raw shell word into literal text and expansions, keeping the raw
// spelling of each so the word can be shown back with only its guards added.
function parseOperand(raw) {
  const parts = [];
  let quoted = false;
  let index = 0;
  const literal = (text, value) => {
    const last = parts.at(-1);
    if (last?.kind === "literal") {
      last.raw += text;
      last.value += value;
    } else {
      parts.push({ kind: "literal", raw: text, value });
    }
  };
  while (index < raw.length) {
    const char = raw[index];
    if (!quoted && char === "'") {
      const end = raw.indexOf("'", index + 1);
      if (end === -1) return null;
      literal(raw.slice(index, end + 1), raw.slice(index + 1, end));
      index = end + 1;
      continue;
    }
    if (char === '"') {
      quoted = !quoted;
      literal(char, "");
      index += 1;
      continue;
    }
    if (char === "\\") {
      const pair = raw.slice(index, index + 2);
      literal(pair, pair[1] === "\n" ? "" : pair.slice(1));
      index += 2;
      continue;
    }
    // A substitution or ANSI-C quote has a value this policy cannot know.
    if (char === "`" || raw.startsWith("$(", index) || (!quoted && raw.startsWith("$'", index))) return null;
    if (char === "$") {
      const rest = raw.slice(index);
      const braced = rest.match(/^\$\{([^{}]*(?:\$\{[^{}]*\}[^{}]*)*)\}/);
      const bare = rest.match(/^\$([A-Za-z_][A-Za-z0-9_]*|[0-9])/);
      if (rest.startsWith("${") && !braced) return null;
      const match = braced || bare;
      if (match) {
        parts.push({ kind: "expansion", raw: match[0], quoted, ...describeExpansion(match[1]) });
        index += match[0].length;
        continue;
      }
    }
    literal(char, char);
    index += 1;
  }
  return quoted ? null : parts;
}

// `scope.values` maps a variable to its literal value, or to null once the
// command gives it a value this policy cannot know.
function possiblyEmpty(part, scope) {
  if (part.kind !== "expansion" || !part.mayBeEmpty) return false;
  if (NORMALLY_SET.has(part.name)) return false;
  if (/^[0-9]/.test(part.name)) return !scope.positional;
  const value = scope.values.get(part.name);
  return typeof value !== "string" || value === "";
}

function unsetEverywhere(part, scope, environment) {
  return !scope.values.has(part.name) && !environment[part.name];
}

// The finding for one operand, or null when it is not the refused shape.
function inspectOperand(raw, scope, environment) {
  const parts = parseOperand(raw);
  if (!parts) return null;
  const leading = parts.find((part) => part.kind === "expansion" || part.value !== "");
  if (!leading || !possiblyEmpty(leading, scope)) return null;

  let whenEmpty = "";
  for (const part of parts) {
    if (part.kind === "literal") whenEmpty += part.value;
    else if (!possiblyEmpty(part, scope)) whenEmpty += "x";
  }
  if (!whenEmpty.startsWith("/")) return null;
  const below = whenEmpty.replace(/^\/+/, "");
  const [, first, rest] = below.match(/^([^/]*)\/*([\s\S]*)$/);
  const atRoot = below === "" || /^[*?[{]/.test(below);
  const systemDirectory = SYSTEM_DIRECTORIES.has(first) && (rest === "" || rest === "*") && unsetEverywhere(leading, scope, environment);
  if (!atRoot && !systemDirectory) return null;

  const emptied = parts.filter((part) => possiblyEmpty(part, scope));
  if (scope.reparsed || emptied.some((part) => !part.guardable)) return { operand: raw, rewrite: "" };
  const rewrite = parts.map((part) => {
    if (!emptied.includes(part)) return part.raw;
    const guarded = `\${${part.name}:?}`;
    return part.quoted ? guarded : `"${guarded}"`;
  }).join("");
  return { operand: raw, rewrite };
}

function recordAssignments(words, count, scope) {
  for (const word of words.slice(0, count)) {
    const equals = word.value.indexOf("=");
    const known = word.literal && word.subs.length === 0;
    scope.values.set(word.value.slice(0, equals), known ? word.value.slice(equals + 1) : null);
  }
}

function removerIndex(position) {
  const { words, index, command } = position;
  if (!command) return -1;
  const name = basename(command.value);
  if (REMOVERS.has(name)) return index;
  if (!RUNNERS.has(name)) return -1;
  return words.findIndex((word, at) => at > index && REMOVERS.has(basename(word.value)));
}

function inspectNode(source, tokens, scope, environment, depth) {
  let start = 0;
  while (tokens[start]?.type === "word" && KEYWORDS.has(tokens[start].value)) start += 1;
  const position = commandPosition(tokens.slice(start));

  // The operands run with the values from before this node's own prefix.
  const at = removerIndex(position);
  if (at !== -1) {
    let options = true;
    for (const word of position.words.slice(at + 1)) {
      if (options && word.value === "--") {
        options = false;
        continue;
      }
      if (options && word.value.startsWith("-")) continue;
      const finding = inspectOperand(source.slice(word.start, word.end), scope, environment);
      if (finding) return finding;
    }
  }

  for (const token of tokens) {
    for (const sub of token.subs || []) {
      const finding = inspectProgram(sub.content, { ...scope, values: new Map(scope.values) }, environment, depth + 1);
      if (finding) return finding;
    }
    if (token.type !== "group") continue;
    // A brace group shares the shell's variables; a function body, which looks
    // the same here, also has positional parameters its caller supplies.
    const inner = token.kind === "brace"
      ? { ...scope, positional: true }
      : { ...scope, values: new Map(scope.values) };
    const finding = inspectProgram(token.content, inner, environment, depth + 1);
    if (finding) return finding;
  }

  const payload = shellInvocation(position)?.kind === "command" ? shellInvocation(position).payload : null;
  if (payload && payload.subs.length === 0) {
    const inner = { values: new Map(scope.values), positional: true, reparsed: !payload.literal && source[payload.start] !== "'" };
    const finding = inspectProgram(payload.value, inner, environment, depth + 1);
    if (finding) return finding;
  }

  if (!position.command) recordAssignments(position.words, position.prefixAssignments, scope);
  else if (position.command.value === "export") {
    const exported = position.words.slice(position.index + 1).filter((word) => /^[A-Za-z_][A-Za-z0-9_]*=/.test(word.value));
    recordAssignments(exported, exported.length, scope);
  } else if (position.command.value === "for" || position.command.value === "read") {
    for (const word of position.words.slice(position.index + 1)) {
      if (word.value === "in") break;
      if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(word.value)) scope.values.set(word.value, null);
    }
  } else if (position.command.value === "set") scope.positional = true;
  return null;
}

function inspectProgram(source, scope, environment, depth) {
  if (depth > MAX_DEPTH) return null;
  const lexed = new Lexer(source).tokenize();
  if (lexed.error) return null;
  for (const node of splitProgram(lexed.tokens).nodes) {
    const finding = inspectNode(source, node, scope, environment, depth);
    if (finding) return finding;
  }
  return null;
}

export function decision(command, environment = process.env) {
  const finding = inspectProgram(command, { values: new Map(), positional: false, reparsed: false }, environment, 0);
  if (!finding) return { decision: "allow" };
  const { operand, rewrite } = finding;
  const problem = `this removal names ${operand}, which is a path under the filesystem root if the variable is empty, so Claude Code would stop at a permission prompt`;
  const remedy = rewrite
    ? `Run the same command with ${rewrite} instead, or with the literal path.`
    : "Run it with the literal path, or put the value in a variable of its own and write it as \"${NAME:?}\" in a command of its own.";
  return { decision: "deny", code: "possibly-empty-variable-path", reason: `${problem}. ${remedy}`, rewrite };
}

function invokedDirectly() {
  const entry = process.argv[1];
  if (!entry) return false;
  const self = fileURLToPath(import.meta.url);
  try {
    return realpathSync(entry) === realpathSync(self);
  } catch {
    return entry === self;
  }
}

if (invokedDirectly()) {
  if (process.argv.length !== 4 || process.argv[2] !== "--command") {
    process.stderr.write("usage: fm-rm-command-policy.mjs --command <cmd>\n");
    process.exitCode = 1;
  } else {
    const result = decision(process.argv[3]);
    process.stdout.write(result.decision === "allow" ? "allow\n" : `deny\t${result.code}\t${result.reason}\n`);
  }
}
