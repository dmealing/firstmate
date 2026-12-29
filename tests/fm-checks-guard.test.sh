#!/usr/bin/env bash
# Behavior tests for bin/fm-checks-guard.py and config/checks-guard wiring in
# bin/fm-spawn.sh and bin/fm-control.sh relaunch:
# - Loosening vs ordinary/stricter edits across JSONC, TOML, YAML, INI,
#   ShellCheck, XML, and JS/TS code-settings files (Playwright/Vitest/ESLint)
# - Merge commits in linked worktrees (--staged and live git commit):
#   files identical to (or deleted by) a merged-in side are skipped; modified,
#   unrelated, and HEAD-only deletions are still blocked
# - A renamed or moved settings file, per-task state/<id>.checks-allowed waiver,
#   global ${XDG_CONFIG_HOME:-$HOME/.config}/firstmate/checks-guard.off switch,
#   empty-HOME and unreadable-script step-aside, non-worker (FM_TASK_ID unset)
#   and secondmate no-op, and the spawn warning on Git older than 2.54
# - Git 2.54+ hook.fm-checks-guard.* chaining with bin/fm-git-strip-ai-trailers.sh,
#   bin/fm-public-privacy.sh, bin/fm-private-names.sh, and husky repo hooks
# - env-file / clear-env-file resilience (order, duplicate, cut-off halfway)
# - Real bin/fm-spawn.sh (ship, scout, keep-ai-trailers, secondmate inheritance)
#   and bin/fm-control.sh relaunch (preserve on, clear when turned off)
set -u

unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS FM_TASK_ID FM_HOME FM_TASK_INBOX
for _fm_cg_i in 0 1 2 3 4 5 6 7 8 9; do
  unset "GIT_CONFIG_KEY_$_fm_cg_i" "GIT_CONFIG_VALUE_$_fm_cg_i"
done

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

GUARD="$ROOT/bin/fm-checks-guard.py"
TRAILERS="$ROOT/bin/fm-git-strip-ai-trailers.sh"
PUB="$ROOT/bin/fm-public-privacy.sh"
CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-checks-guard)

fm_git_identity 'Test Worker' 'worker@example.invalid'

test_unit_and_code_settings_matrix() {
  local out rc
  out=$(python3 - "$GUARD" "$TMP_ROOT" <<'PY' 2>&1
import json, os, subprocess, sys, tempfile

guard, tmp_root = sys.argv[1], sys.argv[2]

LOOSENING_CASES = [
    ("L01 tsconfig strict off (JSONC)", "tsconfig.json",
     '// base\n{"compilerOptions": {"strict": true, "target": "ES2023",}}\n',
     '// base\n{"compilerOptions": {"strict": false, "target": "ES2023",}}\n'),
    ("L02 tsconfig remove noUncheckedIndexedAccess", "tsconfig.base.json",
     '{"compilerOptions": {"strict": true, "noUncheckedIndexedAccess": true}}',
     '{"compilerOptions": {"strict": true}}'),
    ("L03 tsconfig enable skipLibCheck + add exclude", "tsconfig.json",
     '{"compilerOptions": {"strict": true, "skipLibCheck": false}, "exclude": ["dist"]}',
     '{"compilerOptions": {"strict": true, "skipLibCheck": true}, "exclude": ["dist", "src/legacy"]}'),
    ("L04 eslintrc json weaken rule error->warn", ".eslintrc.json",
     '{"rules": {"no-unused-vars": ["error", {"args": "all"}]}}',
     '{"rules": {"no-unused-vars": ["warn", {"args": "all"}]}}'),
    ("L04b eslintrc json disable array rule error->off and 2->0", ".eslintrc.json",
     '{"rules": {"no-unused-vars": ["error", {"args": "all"}], "semi": [2, "always"]}}',
     '{"rules": {"no-unused-vars": ["off"], "semi": [0, "always"]}}'),
    ("L05 eslintrc yml disable inherited rule", ".eslintrc.yml",
     'extends:\n  - eslint:recommended\nrules:\n  eqeqeq: error\n',
     'extends:\n  - eslint:recommended\nrules:\n  eqeqeq: error\n  no-explicit-any: off\n'),
    ("L06 biome disable linter", "biome.json",
     '{"linter": {"enabled": true, "rules": {"recommended": true}}}',
     '{"linter": {"enabled": false, "rules": {"recommended": true}}}'),
    ("L07 ruff.toml add ignore rule", "ruff.toml",
     'line-length = 88\n[lint]\nselect = ["E", "F"]\nignore = []\n',
     'line-length = 88\n[lint]\nselect = ["E", "F"]\nignore = ["E501"]\n'),
    ("L08 pyproject.toml drop ruff select rule", "pyproject.toml",
     '[project]\nname = "a"\n[tool.ruff.lint]\nselect = ["E", "F", "I"]\n',
     '[project]\nname = "a"\n[tool.ruff.lint]\nselect = ["E", "F"]\n'),
    ("L09 pyproject.toml lower pytest coverage", "pyproject.toml",
     '[tool.pytest.ini_options]\naddopts = "--strict-markers --cov-fail-under=85"\n',
     '[tool.pytest.ini_options]\naddopts = "--strict-markers --cov-fail-under=60"\n'),
    ("L10 mypy.ini add per-module ignore_errors", "mypy.ini",
     '[mypy]\nstrict = True\n',
     '[mypy]\nstrict = True\n\n[mypy-app.legacy]\nignore_errors = True\n'),
    ("L11 .shellcheckrc add disable code", ".shellcheckrc",
     'severity=style\ndisable=SC1091\n',
     'severity=style\ndisable=SC1091,SC2086\n'),
    ("L12 .shellcheckrc weaken severity style->error", ".shellcheckrc",
     'severity=style\n', 'severity=error\n'),
    ("L13 checkstyle.xml remove module", "checkstyle.xml",
     '<module name="Checker"><module name="TreeWalker"><module name="UnusedImports"/></module></module>',
     '<module name="Checker"><module name="TreeWalker"></module></module>'),
    ("L14 detekt.yml raise complexity threshold", "detekt.yml",
     'complexity:\n  active: true\n  CyclomaticComplexMethod:\n    active: true\n    threshold: 15\n',
     'complexity:\n  active: true\n  CyclomaticComplexMethod:\n    active: true\n    threshold: 30\n'),
    ("L15 Cargo.toml weaken clippy lint", "Cargo.toml",
     '[package]\nname = "x"\n[lints.clippy]\nall = { level = "deny", priority = -1 }\n',
     '[package]\nname = "x"\n[lints.clippy]\nall = { level = "warn", priority = -1 }\n'),
    ("L16 jest.config.json lower coverage & raise retries", "jest.config.json",
     '{"coverageThreshold": {"global": {"branches": 80}}, "retries": 0}',
     '{"coverageThreshold": {"global": {"branches": 60}}, "retries": 2}'),
    ("L17 playwright.config.ts raise retries", "playwright.config.ts",
     'export default { retries: 0 };\n', 'export default { retries: 3 };\n'),
    ("L18 .no-mistakes.yaml change commands.test", ".no-mistakes.yaml",
     'commands:\n  lint: "npm run lint"\n  test: "npm test"\n',
     'commands:\n  lint: "npm run lint"\n  test: "true"\n'),
    ("L19 clippy.toml raise argument threshold", "clippy.toml",
     'too-many-arguments-threshold = 7\n', 'too-many-arguments-threshold = 15\n'),
    ("L20 .editorconfig disable trim_trailing_whitespace", ".editorconfig",
     'root = true\n[*]\ntrim_trailing_whitespace = true\n',
     'root = true\n[*]\ntrim_trailing_whitespace = false\n'),
    ("L21 tsconfig add noImplicitAny false under strict", "tsconfig.json",
     '{"compilerOptions": {"strict": true}}',
     '{"compilerOptions": {"strict": true, "noImplicitAny": false}}'),
    ("L22 tsconfig add useUnknownInCatchVariables false", "tsconfig.json",
     '{"compilerOptions": {"strict": true}}',
     '{"compilerOptions": {"strict": true, "useUnknownInCatchVariables": false}}'),
    ("L23 eslintrc new overrides list turns a rule off", ".eslintrc.json",
     '{"rules": {"no-eval": "error"}}',
     '{"rules": {"no-eval": "error"}, "overrides": [{"files": ["src/**"], "rules": {"no-eval": "off"}}]}'),
    ("L24 pyproject new mypy overrides ignore_errors", "pyproject.toml",
     '[tool.mypy]\nstrict = true\n',
     '[tool.mypy]\nstrict = true\n[[tool.mypy.overrides]]\nmodule = "app.*"\nignore_errors = true\n'),
    ("L25 mypy.ini add disable_error_code", "mypy.ini",
     '[mypy]\nstrict = True\n',
     '[mypy]\nstrict = True\ndisable_error_code = arg-type\n'),
    ("L26 tsconfig change extends", "tsconfig.json",
     '{"extends": "./strict.json"}', '{"extends": "./loose.json"}'),
    ("L27 eslintrc raise positional rule limit", ".eslintrc.json",
     '{"rules": {"complexity": ["error", 10]}}', '{"rules": {"complexity": ["error", 100]}}'),
    ("L28 eslintrc raise rule option limit", ".eslintrc.json",
     '{"rules": {"max-lines": ["error", {"max": 10}]}}', '{"rules": {"max-lines": ["error", {"max": 100}]}}'),
    ("L29 eslint.config raise rule limit in code", "eslint.config.mjs",
     'export default [{ rules: { complexity: ["error", 10] } }];\n',
     'export default [{ rules: { complexity: ["error", 100] } }];\n'),
    ("L30 eslintrc raise max-len code option", ".eslintrc.json",
     '{"rules": {"max-len": ["error", {"code": 80}]}}', '{"rules": {"max-len": ["error", {"code": 500}]}}'),
    ("L31 eslintrc lower max-len tabWidth", ".eslintrc.json",
     '{"rules": {"max-len": ["error", {"code": 80, "tabWidth": 4}]}}',
     '{"rules": {"max-len": ["error", {"code": 80, "tabWidth": 1}]}}'),
    ("L32 eslintrc drop complexity limit", ".eslintrc.json",
     '{"rules": {"complexity": ["error", 5]}}', '{"rules": {"complexity": "error"}}'),
    ("L33 eslintrc drop plugin max rule option", ".eslintrc.json",
     '{"rules": {"@typescript-eslint/max-params": ["error", {"max": 3}]}}',
     '{"rules": {"@typescript-eslint/max-params": ["error"]}}'),
    ("L34 eslintrc lower min rule limit", ".eslintrc.json",
     '{"rules": {"sample/min-length": ["error", 3]}}', '{"rules": {"sample/min-length": ["error", 1]}}'),
    ("L35 eslint.config drop complexity limit", "eslint.config.mjs",
     'export default [{ rules: { complexity: ["error", 5] } }];\n',
     'export default [{ rules: { complexity: "error" } }];\n'),
    ("L36 eslint.config raise max-len code option", "eslint.config.mjs",
     'export default [{ rules: { "max-len": ["error", {code:80}] } }];\n',
     'export default [{ rules: { "max-len": ["error", {code:500}] } }];\n'),
    ("L37 eslintrc replace extends preset in a list", ".eslintrc.json",
     '{"extends": "eslint:recommended"}', '{"extends": ["plugin:x/loose"]}'),
]

ORDINARY_CASES = [
    ("O01 ordinary TypeScript source file", "src/server.ts",
     'export const strict = true;\n', 'export const strict = false;\n'),
    ("O02 ordinary test file", "test/app.test.ts",
     'expect(1).toBe(1);\n', 'expect(2).toBe(2);\n'),
    ("O03 pyproject.toml add dependency", "pyproject.toml",
     '[project]\nname = "a"\ndependencies = ["requests"]\n[tool.ruff.lint]\nselect = ["E", "F"]\n',
     '[project]\nname = "a"\ndependencies = ["requests", "httpx>=0.27"]\n[tool.ruff.lint]\nselect = ["E", "F"]\n'),
    ("O04 Cargo.toml add dependency & bump version", "Cargo.toml",
     '[package]\nname = "x"\nversion = "0.1.0"\n[dependencies]\nserde = "1"\n[lints.clippy]\nunwrap_used = "deny"\n',
     '[package]\nname = "x"\nversion = "0.2.0"\n[dependencies]\nserde = "1"\ntokio = "1"\n[lints.clippy]\nunwrap_used = "deny"\n'),
    ("O05 tsconfig make stricter + add include", "tsconfig.json",
     '{"compilerOptions": {"strict": true, "skipLibCheck": true}, "include": ["src/**/*.ts"]}',
     '{"compilerOptions": {"strict": true, "skipLibCheck": false, "noImplicitReturns": true, "sourceMap": true}, "include": ["src/**/*.ts", "test/**/*.ts"]}'),
    ("O06 eslintrc json upgrade warn->error + add rule", ".eslintrc.json",
     '{"rules": {"no-unused-vars": "warn"}}',
     '{"rules": {"no-unused-vars": "error", "eqeqeq": "error"}}'),
    ("O07 biome remove ignore + tighten rule", "biome.json",
     '{"files": {"ignore": ["dist", "tmp"]}, "linter": {"rules": {"suspicious": {"noExplicitAny": "warn"}}}}',
     '{"files": {"ignore": ["dist"]}, "linter": {"rules": {"suspicious": {"noExplicitAny": "error"}}}}'),
    ("O08 ruff.toml add select, drop ignore, shrink line-length", "ruff.toml",
     'line-length = 120\n[lint]\nselect = ["E", "F"]\nignore = ["E501"]\n',
     'line-length = 88\n[lint]\nselect = ["E", "F", "B"]\nignore = []\n'),
    ("O09 pyproject.toml raise pytest coverage + add strict", "pyproject.toml",
     '[tool.pytest.ini_options]\naddopts = "--cov-fail-under=80"\n',
     '[tool.pytest.ini_options]\naddopts = "--strict-markers --cov-fail-under=90"\n'),
    ("O10 mypy.ini remove legacy ignore_errors section", "mypy.ini",
     '[mypy]\nstrict = True\n[mypy-legacy.*]\nignore_errors = True\n',
     '[mypy]\nstrict = True\n'),
    ("O11 .shellcheckrc remove disable + tighten severity", ".shellcheckrc",
     'severity=warning\ndisable=SC1091,SC2086\n',
     'severity=style\ndisable=SC1091\n'),
    ("O12 checkstyle.xml add new module", "checkstyle.xml",
     '<module name="Checker"><module name="TreeWalker"><module name="UnusedImports"/></module></module>',
     '<module name="Checker"><module name="TreeWalker"><module name="UnusedImports"/><module name="NeedBraces"/></module></module>'),
    ("O13 detekt.yml tighten threshold & enable rule", "detekt.yml",
     'complexity:\n  active: true\n  CyclomaticComplexMethod:\n    active: false\n    threshold: 20\n',
     'complexity:\n  active: true\n  CyclomaticComplexMethod:\n    active: true\n    threshold: 12\n'),
    ("O14 Cargo.toml tighten clippy lint", "Cargo.toml",
     '[lints.clippy]\nunwrap_used = "warn"\n',
     '[lints.clippy]\nunwrap_used = "deny"\npedantic = "warn"\n'),
    ("O15 jest.config.json raise coverage & reduce retries", "jest.config.json",
     '{"coverageThreshold": {"global": {"branches": 80}}, "retries": 2}',
     '{"coverageThreshold": {"global": {"branches": 90}}, "retries": 0}'),
    ("O16 .no-mistakes.yaml add commands.test & clarify prose", ".no-mistakes.yaml",
     'commands:\n  lint: "npm run lint"\ndocument:\n  instructions: |\n    Keep docs accurate.\n',
     'commands:\n  lint: "npm run lint"\n  test: "npm test"\ndocument:\n  instructions: |\n    Keep docs accurate and concise.\n'),
    ("O17 .prettierrc.json formatting preference change", ".prettierrc.json",
     '{"singleQuote": false, "printWidth": 100}',
     '{"singleQuote": true, "printWidth": 80}'),
    ("O18 playwright.config.ts unchanged no-op", "playwright.config.ts",
     'export default { retries: 0 };\n', 'export default { retries: 0 };\n'),
    ("O19 eslintrc tighten rule limits", ".eslintrc.json",
     '{"rules": {"max-depth": ["error", 2], "max-lines": ["error", {"max": 2, "skipBlankLines": true}]}}',
     '{"rules": {"max-depth": ["error", 1], "max-lines": ["error", {"max": 1, "skipBlankLines": false}]}}'),
    ("O20 eslintrc add rule with options", ".eslintrc.json",
     '{"rules": {}}', '{"rules": {"no-unused-vars": ["error", {"args": "none"}]}}'),
    ("O21 mypy.ini drop a disabled error code", "mypy.ini",
     '[mypy]\ndisable_error_code = arg-type, attr-defined\n', '[mypy]\ndisable_error_code = arg-type\n'),
    ("O22 eslintrc add to extends as a list", ".eslintrc.json",
     '{"extends": "eslint:recommended"}', '{"extends": ["eslint:recommended", "plugin:x/strict"]}'),
    ("O23 eslintrc tighten max-len options and severity number", ".eslintrc.json",
     '{"rules": {"max-len": ["error", {"code": 100, "tabWidth": 2}], "max-depth": 1, "complexity": ["error", 10]}}',
     '{"rules": {"max-len": ["error", {"code": 80, "tabWidth": 4}], "max-depth": 2, "complexity": ["error", {"max": 5}]}}'),
    ("O24 eslint.config tighten limit option in code", "eslint.config.mjs",
     'export default [{ rules: { "max-depth": ["error", { max: 2 }] } }];\n',
     'export default [{ rules: { "max-depth": ["error", { max: 1 }] } }];\n'),
]

PW = '''import { defineConfig, devices } from "@playwright/test";
const SLOW = 60 * 1000;
export default defineConfig({
  testDir: "./e2e",
  timeout: 45_000, // per test
  expect: {
    timeout: 10_000,
  },
  forbidOnly: true,
  workers: 3,
  retries: 0,
  testIgnore: [
    "**/old/**",
  ],
  use: { baseURL: "http://localhost:1/a//b", headless: true, actionTimeout: SLOW },
  projects: [
    { name: "chromium", use: { ...devices["Desktop Chrome"] } },
    { name: "phone", use: { ...devices["Pixel 7"] } },
  ],
});
'''
VT = '''import { defineConfig } from 'vitest/config'
export default defineConfig({
  test: { include: ['test/**/*.test.ts'], exclude: ['dist/**'], passWithNoTests: false,
    coverage: { enabled: true, thresholds: { lines: 80, branches: 70 } } },
})
'''
ES = '''import js from "@eslint/js";
import tseslint from "typescript-eslint";
export default [
  js.configs.recommended,
  ...tseslint.configs.strict,
  { ignores: ["dist/**"] },
  { files: ["src/**"], rules: { "no-console": "error", eqeqeq: ["error", "always"], semi: 2 } },
];
'''
P, V, E = "playwright.config.ts", "vitest.config.ts", "eslint.config.mjs"
def rep(t, *pairs):
    for a, b in pairs:
        assert a in t, a
        t = t.replace(a, b, 1)
    return t

CODE_STOP = [
    ("longer test timeout", P, PW, rep(PW, ("45_000", "90_000"))),
    ("longer expect timeout", P, PW, rep(PW, ("10_000", "30_000"))),
    ("timeout switched off", P, PW, rep(PW, ("45_000", "0"))),
    ("timeout by constant", P, PW, rep(PW, ("60 * 1000", "120 * 1000"))),
    ("timeout made conditional", P, PW, rep(PW, ("45_000", "process.env.CI ? 90_000 : 45_000"))),
    ("unreadable timeout", P, PW, rep(PW, ("45_000", "slowTimeout()"))),
    ("new navigation timeout", P, PW, rep(PW, ("headless: true", "headless: true, navigationTimeout: 90_000"))),
    ("retries", P, PW, rep(PW, ("retries: 0", "retries: 2"))),
    ("retries conditional", P, PW, rep(PW, ("retries: 0", "retries: process.env.CI ? 2 : 0"))),
    ("retries in a project", P, PW, rep(PW, ('name: "phone"', 'name: "phone", retries: 1'))),
    ("skip entry on its own line", P, PW, rep(PW, ('    "**/old/**",\n', '    "**/old/**",\n    "**/slow/**",\n'))),
    ("grepInvert", P, PW, rep(PW, ("workers: 3", "workers: 3, grepInvert: /@slow/"))),
    ("project removed", P, PW, rep(PW, ('    { name: "phone", use: { ...devices["Pixel 7"] } },\n', ''))),
    ("test folder changed", P, PW, rep(PW, ("./e2e", "./e2e/quick"))),
    ("forbidOnly off", P, PW, rep(PW, ("forbidOnly: true", "forbidOnly: false"))),
    ("file deleted", P, PW, None),
    ("unclosed file", P, PW, rep(PW, ("});\n", ""))),
    ("hidden among harmless edits", P, PW, rep(PW, ("workers: 3", "workers: 2"), ("retries: 0", "retries: 1"))),
    ("coverage lower", V, VT, rep(VT, ("lines: 80", "lines: 60"))),
    ("coverage limit removed", V, VT, rep(VT, (", branches: 70", ""))),
    ("coverage off", V, VT, rep(VT, ("enabled: true", "enabled: false"))),
    ("exclude", V, VT, rep(VT, ("['dist/**']", "['dist/**', 'test/slow/**']"))),
    ("include removed", V, VT, rep(VT, ("include: ['test/**/*.test.ts'], ", ""))),
    ("no tests passes", V, VT, rep(VT, ("passWithNoTests: false", "passWithNoTests: true"))),
    ("rule off", E, ES, rep(ES, ('"no-console": "error"', '"no-console": "off"'))),
    ("rule warn in list", E, ES, rep(ES, ('["error", "always"]', '["warn", "always"]'))),
    ("number rule", E, ES, rep(ES, ("semi: 2", "semi: 0"))),
    ("rule removed", E, ES, rep(ES, ('"no-console": "error", ', ''))),
    ("new rule off", E, ES, rep(ES, ("semi: 2", 'semi: 2, "no-var": "off"'))),
    ("shared set removed", E, ES, rep(ES, ("  js.configs.recommended,\n", ""))),
    ("ignored folder", E, ES, rep(ES, ('["dist/**"]', '["dist/**", "src/old/**"]'))),
    ("new file with retries", P, None, rep(PW, ("retries: 0", "retries: 2"))),
]
CODE_PASS = [
    ("workers and reporter", P, PW, rep(PW, ("workers: 3", 'workers: 2, reporter: [["list"]]'))),
    ("shorter timeout", P, PW, rep(PW, ("45_000", "30_000"))),
    ("retries fewer", P, rep(PW, ("retries: 0", "retries: 2")), PW),
    ("comment about timeouts", P, PW, rep(PW, ("// per test", "// timeout: 90_000, retries: 5, was skipped"))),
    ("text naming a timeout", P, PW, rep(PW, ("workers: 3", 'workers: 3, metadata: { note: "timeout: 90_000, retries: 4" }'))),
    ("moved lines", P, PW, rep(PW, ("  retries: 0,\n", ""), ("  workers: 3,\n", "  retries: 0,\n  workers: 3,\n"))),
    ("reformatted", P, PW, rep(PW, ("  expect: {\n    timeout: 10_000,\n  },", "  expect: { timeout: 10_000 },"))),
    ("45_000 written 45000", P, PW, rep(PW, ("45_000", "45000"))),
    ("skip entry removed", P, PW, rep(PW, ('    "**/old/**",\n', ''))),
    ("project added", P, PW, rep(PW, ("projects: [\n", 'projects: [\n    { name: "tablet", use: {} },\n'))),
    ("web server", P, PW, rep(PW, ("workers: 3", 'workers: 3, webServer: { command: "npm start", port: 3000 }'))),
    ("coverage higher", V, VT, rep(VT, ("lines: 80", "lines: 90"))),
    ("alias", V, VT, rep(VT, ("test: {", "resolve: { alias: { a: './a' } }, test: {"))),
    ("exclude trimmed", V, VT, rep(VT, ("['dist/**']", "[]"))),
    ("rule stricter", E, rep(ES, ("semi: 2", "semi: 1")), ES),
    ("rule added", E, ES, rep(ES, ("semi: 2", 'semi: 2, "no-var": "error"'))),
    ("new clean file", P, None, PW),
]

with tempfile.TemporaryDirectory(dir=tmp_root) as td:
    repo = os.path.join(td, "repo")
    fm_home = os.path.join(td, "fm-home")
    os.makedirs(repo)
    os.makedirs(os.path.join(fm_home, "state"))
    env = {k: v for k, v in os.environ.items() if not k.startswith(("FM_", "GIT_CONFIG_"))}
    env.update({
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test Worker",
        "GIT_AUTHOR_EMAIL": "worker@example.invalid",
        "GIT_COMMITTER_NAME": "Test Worker",
        "GIT_COMMITTER_EMAIL": "worker@example.invalid",
        "HOME": os.path.join(td, "empty-home"),
        "FM_HOME": fm_home,
        "FM_TASK_ID": "matrix-task",
    })
    os.makedirs(env["HOME"])
    env.pop("XDG_CONFIG_HOME", None)

    def git(*a):
        return subprocess.run(["git", "-C", repo, *a], env=env, capture_output=True, text=True, check=True)

    git("init", "-q", "-b", "main")
    open(os.path.join(repo, ".keep"), "w").write("init\n")
    git("add", ".keep")
    git("commit", "-q", "-m", "init")
    base_sha = git("rev-parse", "HEAD").stdout.strip()

    def run_case(want_stop, name, rel, before, after):
        git("reset", "--hard", "-q", base_sha)
        git("clean", "-fdq")
        full = os.path.join(repo, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        if before is not None:
            open(full, "w", encoding="utf-8").write(before)
            git("add", rel)
            git("commit", "-q", "-m", "before")
        if after is None:
            git("rm", "-q", rel)
        else:
            open(full, "w", encoding="utf-8").write(after)
            git("add", rel)
        p = subprocess.run([sys.executable, guard, "--staged", "--repo", repo],
                           env=env, capture_output=True, text=True)
        got_stop = p.returncode != 0
        if got_stop != want_stop:
            raise AssertionError(
                f"{name} ({rel}): expected stop={want_stop}, got rc={p.returncode}, stderr={p.stderr!r}"
            )
        if want_stop:
            assert f"Blocked: {os.path.basename(rel)}" in p.stderr, f"{name}: bad stderr {p.stderr!r}"
            assert len(p.stderr.strip().splitlines()) == 2, f"{name}: expected 2-line msg, got {p.stderr!r}"

    for name, rel, b, a in LOOSENING_CASES + CODE_STOP:
        run_case(True, name, rel, b, a)
    for name, rel, b, a in ORDINARY_CASES + CODE_PASS:
        run_case(False, name, rel, b, a)
    print(f"OK: {len(LOOSENING_CASES)}+{len(CODE_STOP)} stops, {len(ORDINARY_CASES)}+{len(CODE_PASS)} passes")
PY
  ); rc=$?
  expect_code 0 "$rc" "unit and JS/TS code-settings matrix failed"$'\n'"$out"
  pass "unit loosening/ordinary cases and JS/TS code-settings cases all match expectations"
}

test_merge_commits_in_linked_worktree() {
  local out rc
  out=$(python3 - "$GUARD" "$TMP_ROOT" <<'PY' 2>&1
import os, subprocess, sys, tempfile

guard, tmp_root = sys.argv[1], sys.argv[2]

with tempfile.TemporaryDirectory(dir=tmp_root) as td:
    repo = os.path.join(td, "repo")
    wt = os.path.join(td, "wt")
    fm_home = os.path.join(td, "fm")
    empty_home = os.path.join(td, "empty-home")
    os.makedirs(repo)
    os.makedirs(os.path.join(fm_home, "state"))
    os.makedirs(empty_home)

    hook_cmd = subprocess.check_output([sys.executable, guard, "--hook-command"], text=True).strip()
    git_env = {k: v for k, v in os.environ.items() if not k.startswith(("FM_", "GIT_CONFIG_"))}
    git_env.pop("XDG_CONFIG_HOME", None)
    git_env.update({
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test Worker",
        "GIT_AUTHOR_EMAIL": "worker@example.invalid",
        "GIT_COMMITTER_NAME": "Test Worker",
        "GIT_COMMITTER_EMAIL": "worker@example.invalid",
        "HOME": empty_home,
    })
    w_env = dict(
        git_env,
        FM_HOME=fm_home,
        FM_TASK_ID="task-merge",
        GIT_CONFIG_COUNT="2",
        GIT_CONFIG_KEY_0="hook.fm-checks-guard.event",
        GIT_CONFIG_VALUE_0="pre-commit",
        GIT_CONFIG_KEY_1="hook.fm-checks-guard.command",
        GIT_CONFIG_VALUE_1=hook_cmd,
    )

    def g(path, *a, env=git_env, check=True):
        return subprocess.run(["git", "-C", path, *a], env=env, capture_output=True, text=True, check=check)

    g(repo, "init", "-q", "-b", "main")
    open(os.path.join(repo, ".no-mistakes.yaml"), "w").write("commands:\n  test: npm test\n")
    open(os.path.join(repo, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": true}}\n')
    open(os.path.join(repo, ".shellcheckrc"), "w").write("severity=style\n")
    open(os.path.join(repo, "app.ts"), "w").write("export const a = 1;\n")
    g(repo, "add", ".")
    g(repo, "commit", "-q", "-m", "base")

    g(repo, "checkout", "-q", "-b", "feat")
    open(os.path.join(repo, "app.ts"), "w").write("export const a = 2;\n")
    g(repo, "add", "app.ts")
    g(repo, "commit", "-q", "-m", "feat work")

    # Main changes commands.test and deletes .shellcheckrc (both come from merged-in side)
    g(repo, "checkout", "-q", "main")
    open(os.path.join(repo, ".no-mistakes.yaml"), "w").write("commands:\n  test: npm run test:fast\n")
    g(repo, "rm", "-q", ".shellcheckrc")
    g(repo, "add", ".no-mistakes.yaml")
    g(repo, "commit", "-q", "-m", "main updates checks")

    # 1. Linked worktree: verbatim merge from main skips identical file and merged-in delete
    g(repo, "worktree", "add", "-q", wt, "feat")
    g(wt, "merge", "--no-commit", "--no-ff", "main")
    r = subprocess.run([sys.executable, guard, "--staged", "--repo", wt], env=w_env, capture_output=True, text=True)
    assert r.returncode == 0, f"expected identical merge-in to pass --staged: {r.stderr}"
    r_c = g(wt, "commit", "-q", "-m", "merge main verbatim", env=w_env, check=False)
    assert r_c.returncode == 0, f"expected verbatim merge commit to pass hook: {r_c.stderr}"

    # 2a. Merge where worker modifies .no-mistakes.yaml so it differs from main -> BLOCKED
    g(wt, "reset", "--hard", "-q", "HEAD^")
    g(wt, "merge", "--no-commit", "--no-ff", "main")
    open(os.path.join(wt, ".no-mistakes.yaml"), "w").write("commands:\n  test: true\n")
    g(wt, "add", ".no-mistakes.yaml")
    r = subprocess.run([sys.executable, guard, "--staged", "--repo", wt], env=w_env, capture_output=True, text=True)
    assert r.returncode == 1 and "Blocked: .no-mistakes.yaml" in r.stderr, f"expected modified merge file to block: {r.stderr}"
    r_c = g(wt, "commit", "-q", "-m", "sneaky merge", env=w_env, check=False)
    assert r_c.returncode != 0 and "Blocked: .no-mistakes.yaml" in r_c.stderr

    # 2b. Merge where .no-mistakes.yaml is verbatim, but worker loosens unrelated tsconfig.json -> BLOCKED
    g(wt, "merge", "--abort")
    g(wt, "merge", "--no-commit", "--no-ff", "main")
    open(os.path.join(wt, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": false}}\n')
    g(wt, "add", "tsconfig.json")
    r = subprocess.run([sys.executable, guard, "--staged", "--repo", wt], env=w_env, capture_output=True, text=True)
    assert r.returncode == 1 and "Blocked: tsconfig.json" in r.stderr, f"expected unrelated loosening in merge to block: {r.stderr}"

    # 2c. Deleting a HEAD-only settings file during a merge (main never had it) -> BLOCKED
    g(wt, "merge", "--abort")
    open(os.path.join(wt, ".eslintrc.json"), "w").write('{"rules": {"no-eval": "error"}}\n')
    g(wt, "add", ".eslintrc.json")
    g(wt, "commit", "-q", "-m", "add eslint on feat")
    g(wt, "merge", "--no-commit", "--no-ff", "main")
    g(wt, "rm", "-q", ".eslintrc.json")
    r = subprocess.run([sys.executable, guard, "--staged", "--repo", wt], env=w_env, capture_output=True, text=True)
    assert r.returncode == 1 and "Blocked: .eslintrc.json" in r.stderr, f"expected HEAD-only delete in merge to block: {r.stderr}"
    print("merge OK")
PY
  ); rc=$?
  expect_code 0 "$rc" "merge-commit tests failed"$'\n'"$out"
  pass "merge-commit checks skip identical/merged-in-delete files and block modified, unrelated, and HEAD-only deletes"
}

test_rename_waiver_off_switch_and_step_aside() {
  local out rc
  out=$(python3 - "$GUARD" "$TMP_ROOT" <<'PY' 2>&1
import os, shutil, subprocess, sys, tempfile

guard, tmp_root = sys.argv[1], sys.argv[2]

with tempfile.TemporaryDirectory(dir=tmp_root) as td:
    fm_home = os.path.join(td, "fm-home")
    os.makedirs(os.path.join(fm_home, "state"))
    user_home = os.path.join(td, "home")
    xdg_home = os.path.join(td, "xdg")
    os.makedirs(user_home)
    os.makedirs(xdg_home)
    staged = os.path.join(td, "staged")
    os.makedirs(staged)
    staged_env = {k: v for k, v in os.environ.items() if not k.startswith(("FM_", "GIT_CONFIG_", "XDG_CONFIG_HOME"))}
    staged_env.update({
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test Worker",
        "GIT_AUTHOR_EMAIL": "worker@example.invalid",
        "GIT_COMMITTER_NAME": "Test Worker",
        "GIT_COMMITTER_EMAIL": "worker@example.invalid",
        "HOME": user_home,
    })

    def sg(*a):
        subprocess.run(["git", "-C", staged, *a], env=staged_env, capture_output=True, text=True, check=True)

    def check(tid=None, xdg=None):
        env = dict(staged_env, FM_HOME=fm_home)
        if xdg is not None:
            env["XDG_CONFIG_HOME"] = xdg
        if tid:
            env["FM_TASK_ID"] = tid
        return subprocess.run([sys.executable, guard, "--staged", "--repo", staged],
                              text=True, capture_output=True, env=env)

    sg("init", "-q", "-b", "main")
    open(os.path.join(staged, ".eslintrc.json"), "w").write('{"rules": {"no-eval": "error"}}\n')
    open(os.path.join(staged, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": true}}\n')
    sg("add", ".")
    sg("commit", "-q", "-m", "init")

    # A renamed or moved settings file counts as deleted
    os.makedirs(os.path.join(staged, "old"))
    for src, dst in ((".eslintrc.json", "eslintrc.bak"), ("tsconfig.json", "old/tsconfig.json")):
        sg("mv", src, dst)
        r = check("task-a")
        assert r.returncode == 1 and f"Blocked: {src} deleted settings file" in r.stderr, f"{src} -> {dst}: {r.stderr!r}"
        sg("mv", dst, src)

    open(os.path.join(staged, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": false}}\n')
    sg("add", "tsconfig.json")

    # Non-worker (FM_TASK_ID unset) is a no-op
    assert check(None).returncode == 0

    # Empty waiver does NOT allow; non-empty waiver allows only that task
    waiver = os.path.join(fm_home, "state", "task-a.checks-allowed")
    open(waiver, "w").write("  \n")
    assert check("task-a").returncode == 1
    open(waiver, "w").write("Task intentionally updates compiler rules.\n")
    assert check("task-a").returncode == 0
    assert check("task-b").returncode == 1
    os.unlink(waiver)

    # Global off-switch via XDG_CONFIG_HOME
    xdg_off = os.path.join(xdg_home, "firstmate", "checks-guard.off")
    os.makedirs(os.path.dirname(xdg_off))
    open(xdg_off, "w").close()
    assert check("task-b", xdg=xdg_home).returncode == 0
    os.unlink(xdg_off)
    assert check("task-b", xdg=xdg_home).returncode == 1

    # Global off-switch via default $HOME/.config/firstmate/checks-guard.off
    home_off = os.path.join(user_home, ".config", "firstmate", "checks-guard.off")
    os.makedirs(os.path.dirname(home_off))
    open(home_off, "w").close()
    assert check("task-b").returncode == 0
    os.unlink(home_off)

    # Git hook command: off-switch, empty HOME, non-worker, and unreadable script step-aside
    repo = os.path.join(td, "repo")
    os.makedirs(repo)
    base_git_env = {k: v for k, v in os.environ.items() if not k.startswith(("FM_", "GIT_CONFIG_", "XDG_CONFIG_HOME"))}
    base_git_env.update({
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test Worker",
        "GIT_AUTHOR_EMAIL": "worker@example.invalid",
        "GIT_COMMITTER_NAME": "Test Worker",
        "GIT_COMMITTER_EMAIL": "worker@example.invalid",
        "HOME": os.path.join(td, "empty-home"),
    })
    os.makedirs(base_git_env["HOME"])
    subprocess.run(["git", "-C", repo, "init", "-q", "-b", "main"], env=base_git_env, check=True)
    open(os.path.join(repo, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": true}}\n')
    subprocess.run(["git", "-C", repo, "add", "tsconfig.json"], env=base_git_env, check=True)
    subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "init"], env=base_git_env, check=True)

    # Loosen tsconfig.json and stage
    open(os.path.join(repo, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": false}}\n')
    subprocess.run(["git", "-C", repo, "add", "tsconfig.json"], env=base_git_env, check=True)

    # With missing/unreadable script path, hook steps aside cleanly (exit 0)
    gone = os.path.join(td, "gone-guard.py")
    shutil.copy(guard, gone)
    missing_cmd = subprocess.check_output([sys.executable, gone, "--hook-command"], text=True).strip()
    os.unlink(gone)
    step_env = dict(
        base_git_env,
        FM_HOME=fm_home,
        FM_TASK_ID="task-step",
        GIT_CONFIG_COUNT="2",
        GIT_CONFIG_KEY_0="hook.fm-checks-guard.event",
        GIT_CONFIG_VALUE_0="pre-commit",
        GIT_CONFIG_KEY_1="hook.fm-checks-guard.command",
        GIT_CONFIG_VALUE_1=missing_cmd,
    )
    r_step = subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "step aside missing script"], env=step_env, capture_output=True, text=True)
    assert r_step.returncode == 0, f"missing script must step aside, got rc={r_step.returncode} err={r_step.stderr}"

    # Reset and verify global off-switch stops live git hook too
    subprocess.run(["git", "-C", repo, "reset", "--hard", "-q", "HEAD^"], env=base_git_env, check=True)
    open(os.path.join(repo, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": false}}\n')
    subprocess.run(["git", "-C", repo, "add", "tsconfig.json"], env=base_git_env, check=True)
    real_cmd = subprocess.check_output([sys.executable, guard, "--hook-command"], text=True).strip()
    live_env = dict(
        base_git_env,
        HOME=user_home,
        FM_HOME=fm_home,
        FM_TASK_ID="task-live",
        GIT_CONFIG_COUNT="2",
        GIT_CONFIG_KEY_0="hook.fm-checks-guard.event",
        GIT_CONFIG_VALUE_0="pre-commit",
        GIT_CONFIG_KEY_1="hook.fm-checks-guard.command",
        GIT_CONFIG_VALUE_1=real_cmd,
    )
    r_blk = subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "blocked"], env=live_env, capture_output=True, text=True)
    assert r_blk.returncode != 0 and "Blocked: tsconfig.json" in r_blk.stderr
    # Non-worker shell with inherited hook env still commits cleanly
    non_worker_env = dict(live_env)
    non_worker_env.pop("FM_TASK_ID", None)
    r_nw = subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "non-worker"], env=non_worker_env, capture_output=True, text=True)
    assert r_nw.returncode == 0, f"non-worker shell must not be blocked: {r_nw.stderr}"

    # Global off-switch via $HOME/.config/firstmate/checks-guard.off unblocks worker immediately
    subprocess.run(["git", "-C", repo, "reset", "--hard", "-q", "HEAD^"], env=base_git_env, check=True)
    open(os.path.join(repo, "tsconfig.json"), "w").write('{"compilerOptions": {"strict": false}}\n')
    subprocess.run(["git", "-C", repo, "add", "tsconfig.json"], env=base_git_env, check=True)
    open(home_off, "w").close()
    r_off = subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "off switch"], env=live_env, capture_output=True, text=True)
    assert r_off.returncode == 0, f"global off-switch must unblock worker: {r_off.stderr}"
    os.unlink(home_off)

    # Empty HOME with real script still works on ordinary commits (never errors on missing ~/.config)
    open(os.path.join(repo, "app.ts"), "w").write("export const y = 2;\n")
    subprocess.run(["git", "-C", repo, "add", "app.ts"], env=base_git_env, check=True)
    empty_live_env = dict(live_env, HOME=base_git_env["HOME"])
    r_ord = subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "ordinary empty home"], env=empty_live_env, capture_output=True, text=True)
    assert r_ord.returncode == 0, f"empty HOME ordinary commit must pass: {r_ord.stderr}"
    print("rename/waiver/off-switch/step-aside OK")
PY
  ); rc=$?
  expect_code 0 "$rc" "rename/waiver/off-switch/step-aside failed"$'\n'"$out"
  pass "renamed settings files, waivers, global off-switch, non-worker no-op, empty HOME, and unreadable-script step-aside work"
}

test_env_file_resilience_order_duplicate_cutoff() {
  local d env1 env2 env3 out rc hooks repo
  d="$TMP_ROOT/env-resilience"
  repo="$d/repo"
  hooks="$d/hooks"
  mkdir -p "$d" "$repo"
  git -C "$repo" init -q -b main
  printf 'x\n' > "$repo/a.txt"
  git -C "$repo" add a.txt
  git -C "$repo" commit -q -m init
  FM_HOME="$d" FM_CONFIG_OVERRIDE="$d/cfg" bash "$TRAILERS" install "$hooks" "$repo"

  # 1. Order: pre-existing credential.helper + checks-guard + trailers, and reverse order
  env1="$d/cg1.sh"
  env2="$d/tr1.sh"
  # shellcheck disable=SC2016 # Variables expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 \
    -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 \
    -u GIT_CONFIG_KEY_3 -u GIT_CONFIG_VALUE_3 \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0='!echo ok' \
    bash -c '
      python3 "$1" --env-file "$2" && . "$2"
      bash "$3" env-file "$4" "$5" && . "$5"
      printf "count=%s k0=%s k1=%s k2=%s k3=%s\n" \
        "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$GIT_CONFIG_KEY_1" "$GIT_CONFIG_KEY_2" "$GIT_CONFIG_KEY_3"
    ' _ "$GUARD" "$env1" "$TRAILERS" "$hooks" "$env2")
  assert_equals "count=4 k0=credential.helper k1=hook.fm-checks-guard.event k2=hook.fm-checks-guard.command k3=core.hooksPath" \
    "$out" "checks-guard then trailers keeps credential.helper and appends both"

  # Reverse order: trailers first, then checks-guard
  # shellcheck disable=SC2016 # Variables expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 \
    -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 \
    -u GIT_CONFIG_KEY_3 -u GIT_CONFIG_VALUE_3 \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0='!echo ok' \
    bash -c '
      bash "$3" env-file "$4" "$5" && . "$5"
      python3 "$1" --env-file "$2" && . "$2"
      printf "count=%s k0=%s k1=%s k2=%s k3=%s\n" \
        "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$GIT_CONFIG_KEY_1" "$GIT_CONFIG_KEY_2" "$GIT_CONFIG_KEY_3"
    ' _ "$GUARD" "$env1" "$TRAILERS" "$hooks" "$env2")
  assert_equals "count=4 k0=credential.helper k1=core.hooksPath k2=hook.fm-checks-guard.event k3=hook.fm-checks-guard.command" \
    "$out" "trailers then checks-guard keeps all entries in order"

  # 2. Duplicate: running --env-file twice in same shell deduplicates hook.fm-checks-guard.*
  # shellcheck disable=SC2016 # Variables expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 \
    -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0='!echo ok' \
    bash -c '
      python3 "$1" --env-file "$2" && . "$2"
      python3 "$1" --env-file "$2" && . "$2"
      printf "count=%s k0=%s k1=%s k2=%s\n" "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$GIT_CONFIG_KEY_1" "$GIT_CONFIG_KEY_2"
    ' _ "$GUARD" "$env1")
  assert_equals "count=3 k0=credential.helper k1=hook.fm-checks-guard.event k2=hook.fm-checks-guard.command" \
    "$out" "duplicate --env-file deduplicates without growing GIT_CONFIG_COUNT"

  # clear-env-file removes hook.fm-checks-guard.* and keeps credential.helper; second clear is no-op
  env3="$d/clear.sh"
  # shellcheck disable=SC2016 # Variables expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 \
    -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0='!echo ok' \
    bash -c '
      python3 "$1" --env-file "$2" && . "$2"
      python3 "$1" --clear-env-file "$3" && . "$3"
      c1=$GIT_CONFIG_COUNT
      python3 "$1" --clear-env-file "$3" && . "$3"
      printf "c1=%s c2=%s k0=%s body=%s\n" "$c1" "$GIT_CONFIG_COUNT" "$GIT_CONFIG_KEY_0" "$(cat "$3")"
    ' _ "$GUARD" "$env1" "$env3")
  assert_equals "c1=1 c2=1 k0=credential.helper body=true" "$out" "clear-env-file removes only guard keys and is idempotent"

  # 3. Cut-off halfway / unwritable dir and invalid GIT_CONFIG_COUNT fail closed with no partial file
  out=$(python3 "$GUARD" --env-file "$d/missing-dir/out.sh" 2>&1); rc=$?
  expect_code 1 "$rc" "unwritable parent directory must fail closed"
  [ ! -e "$d/missing-dir/out.sh" ] || fail "failed write must not leave target file"
  out=$(GIT_CONFIG_COUNT=notanumber python3 "$GUARD" --env-file "$d/bad.sh" 2>&1); rc=$?
  expect_code 1 "$rc" "non-decimal GIT_CONFIG_COUNT must be refused"
  [ ! -e "$d/bad.sh" ] || fail "refused count must not write env file"

  pass "env-file and clear-env-file pass order, duplicate, and cut-off resilience checks"
}

test_chaining_with_trailers_public_privacy_and_husky() {
  local d fm_home repo wt bare log fm_hooks gcfg env_cg env_tr out rc
  d="$TMP_ROOT/chaining"
  fm_home="$d/fm-home"
  repo="$d/repo"
  wt="$d/wt"
  bare="$d/bare.git"
  log="$d/hooks.log"
  fm_hooks="$fm_home/state/task-chain.git-hooks"
  gcfg="$d/global.gitconfig"
  mkdir -p "$fm_home/state" "$fm_home/config" "$repo/sub" "$repo/.husky" "$d/empty-home"
  : > "$gcfg"

  # Configure public-privacy (PR 136) with a made-up test name on an isolated global gitconfig
  printf 'sample-shop\n' > "$fm_home/config/names.txt"
  printf '%s\n' "$fm_home/config/names.txt" > "$fm_home/config/private-names-list"
  GIT_CONFIG_GLOBAL="$gcfg" GIT_CONFIG_NOSYSTEM=1 bash "$PUB" install --config "$fm_home/config" --enforce all >/dev/null 2>&1 \
    || fail "fm-public-privacy.sh install failed"

  # Init repo with husky core.hooksPath=.husky and a linked worktree
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$repo" init -q -b main
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git init -q --bare "$bare"
  git -C "$repo" remote add origin "$bare"
  git -C "$repo" config core.hooksPath .husky
  cat > "$repo/.husky/pre-commit" <<EOF
#!/usr/bin/env bash
printf 'husky-pre-commit\n' >> '$log'
exit \${HUSKY_RC:-0}
EOF
  cat > "$repo/.husky/commit-msg" <<EOF
#!/usr/bin/env bash
printf 'husky-commit-msg:%s\n' "\$(tr '\n' '|' < "\$1")" >> '$log'
EOF
  chmod +x "$repo/.husky/pre-commit" "$repo/.husky/commit-msg"
  printf '{"compilerOptions": {"strict": true}}\n' > "$repo/tsconfig.json"
  printf 'export const v = 1;\n' > "$repo/sub/app.ts"
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$repo" add -A
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$repo" commit -q --no-verify -m init
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$repo" worktree add -q "$wt" -b feat

  FM_HOME="$fm_home" FM_CONFIG_OVERRIDE="$fm_home/config" bash "$TRAILERS" install "$fm_hooks" "$wt"

  env_cg="$d/cg.sh"
  env_tr="$d/tr.sh"
  run_chained() {
    # shellcheck disable=SC2016 # Dynamic env files are sourced inside the child bash shell.
    env -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS -u XDG_CONFIG_HOME \
      -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 \
      -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 -u GIT_CONFIG_KEY_3 -u GIT_CONFIG_VALUE_3 \
      HOME="$d/empty-home" GIT_CONFIG_GLOBAL="$gcfg" GIT_CONFIG_NOSYSTEM=1 \
      FM_HOME="$fm_home" FM_TASK_ID="task-chain" \
      bash -c '
        guard=$1 env_cg=$2 trailers=$3 fm_hooks=$4 env_tr=$5
        shift 5
        python3 "$guard" --env-file "$env_cg" && . "$env_cg"
        bash "$trailers" env-file "$fm_hooks" "$env_tr" && . "$env_tr"
        "$@"
      ' _ "$GUARD" "$env_cg" "$TRAILERS" "$fm_hooks" "$env_tr" "$@"
  }

  # 1. Loosening tsconfig.json via sed -i from a subdirectory is blocked
  sed -i 's/"strict": true/"strict": false/' "$wt/tsconfig.json"
  git -C "$wt" add tsconfig.json
  out=$(run_chained git -C "$wt/sub" commit -m "loosen strict" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "loosening edit via sed -i in linked worktree must be blocked"
  assert_contains "$out" "Blocked: tsconfig.json" "stop names tsconfig.json"

  # 2. Waiving task-chain allows commit, strips AI trailer, and still runs husky hooks!
  printf 'Task intentionally updates compiler config.\n' > "$fm_home/state/task-chain.checks-allowed"
  : > "$log"
  out=$(run_chained git -C "$wt" commit -q -m $'waived update\n\nCo-Authored-By: Claude <noreply@anthropic.com>' 2>&1); rc=$?
  expect_code 0 "$rc" "waived commit must succeed"$'\n'"$out"
  assert_grep 'husky-pre-commit' "$log" "husky pre-commit ran alongside checks-guard and trailers"
  assert_grep 'husky-commit-msg:waived update|' "$log" "husky commit-msg ran after AI trailer strip"
  assert_no_grep 'noreply@anthropic.com' "$log" "AI trailer was stripped before husky commit-msg"
  rm -f "$fm_home/state/task-chain.checks-allowed"

  # 3. Husky pre-commit nonzero still blocks ordinary commits
  printf 'export const v = 2;\n' > "$wt/sub/app.ts"
  git -C "$wt" add sub/app.ts
  out=$(HUSKY_RC=7 run_chained git -C "$wt" commit -q -m "husky fails" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "husky pre-commit nonzero must still abort commit"
  out=$(run_chained git -C "$wt" commit -q -m "ordinary pass" 2>&1); rc=$?
  expect_code 0 "$rc" "ordinary commit must pass all chained layers"$'\n'"$out"

  pass "hook.fm-checks-guard.* chains cleanly with fm-git-strip-ai-trailers, fm-public-privacy, and husky in linked worktrees"
}

test_spawn_and_relaunch_config_wiring() {
  local d fakebin home proj wt sm launch_log out rc launch staged_line
  d="$TMP_ROOT/spawn-wiring"
  home="$d/home"
  proj="$d/proj"
  wt="$d/wt"
  sm="$d/secondmate"
  launch_log="$d/launch.log"
  mkdir -p "$d/empty-home"

  fakebin=$(fm_test_make_spawn_fakebin "$d/fake" claude)
  fm_test_spawn_home "$home" claude
  printf 'manual\n' > "$home/config/backlog-backend"
  printf 'tmux\n' > "$home/config/backend"
  fm_git_worktree "$proj" "$wt" "fm-cg-test"
  printf '{"compilerOptions": {"strict": true}}\n' > "$proj/tsconfig.json"
  printf 'export const v = 1;\n' > "$proj/app.ts"
  git -C "$proj" add tsconfig.json app.ts
  git -C "$proj" commit -q -m "add tsconfig"
  git -C "$proj" push -q origin main
  git -C "$wt" merge --ff-only -q main

  run_sp() {
    : > "$launch_log"
    FM_FAKE_LAUNCH_LOG="$launch_log" FM_SEND_SETTLE=0 \
      fm_test_run_spawn "$home" "$wt" "$fakebin" "$@"
  }

  # 1. config/checks-guard OFF: ship spawn does NOT reference fm-checks-guard.py
  fm_test_spawn_brief "$home" cg-off "Test checks-guard off."
  printf '\n# Definition of done\nDelivery contract: mode=direct-PR\n' >> "$home/data/cg-off/brief.md"
  out=$(run_sp cg-off "$proj" --mode direct-PR --yolo off --harness claude); rc=$?
  expect_code 0 "$rc" "ship spawn with checks-guard off must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_not_contains "$launch" "fm-checks-guard.py" "launch must not inject checks-guard when config/checks-guard is absent"

  # 2. config/checks-guard ON: ship spawn injects hook.fm-checks-guard.* AND executing launch blocks loosening commit!
  : > "$home/config/checks-guard"
  fm_test_spawn_brief "$home" cg-ship "Test checks-guard on."
  printf '\n# Definition of done\nDelivery contract: mode=direct-PR\n' >> "$home/data/cg-ship/brief.md"
  out=$(run_sp cg-ship "$proj" --mode direct-PR --yolo off --harness claude); rc=$?
  expect_code 0 "$rc" "ship spawn with checks-guard on must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_contains "$launch" "fm-checks-guard.py" "ship launch must invoke fm-checks-guard.py"
  assert_contains "$launch" "--env-file" "ship launch must emit checks-guard env-file"

  # Execute the staged launch file in a subshell (with claude mocked as a shell that checks git config)
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
printf 'COUNT=%s\n' "${GIT_CONFIG_COUNT:-unset}"
git -C "$PWD" config --get hook.fm-checks-guard.event
git -C "$PWD" config --get core.hooksPath
SH
  chmod +x "$fakebin/claude"
  staged_line=$(cat "$launch_log")
  # shellcheck disable=SC2016 # Positional args expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS -u XDG_CONFIG_HOME \
    -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 \
    -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 -u GIT_CONFIG_KEY_3 -u GIT_CONFIG_VALUE_3 \
    HOME="$d/empty-home" PATH="$fakebin:$PATH" FM_TASK_ID="cg-ship" \
    bash -c 'cd "$1" && eval "$2"' _ "$wt" "$staged_line"); rc=$?
  expect_code 0 "$rc" "sourcing ship staged launch must succeed"$'\n'"$out"
  assert_contains "$out" "COUNT=3" "staged ship launch sets hook.fm-checks-guard (2) + core.hooksPath (1)"
  assert_contains "$out" "pre-commit" "git sees hook.fm-checks-guard.event=pre-commit"
  assert_contains "$out" "cg-ship.git-hooks" "git also keeps core.hooksPath for trailers"

  # Prove a loosening commit fails inside that exact staged launch environment
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
sed -i 's/"strict": true/"strict": false/' "$PWD/tsconfig.json"
git -C "$PWD" add tsconfig.json
if git -C "$PWD" commit -q -m "worker tries to loosen"; then
  printf 'COMMIT_RC=0\n'
else
  printf 'COMMIT_RC=%s\n' "$?"
fi
SH
  chmod +x "$fakebin/claude"
  # shellcheck disable=SC2016 # Positional args expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS -u XDG_CONFIG_HOME \
    -u GIT_CONFIG_KEY_0 -u GIT_CONFIG_VALUE_0 -u GIT_CONFIG_KEY_1 -u GIT_CONFIG_VALUE_1 \
    -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 -u GIT_CONFIG_KEY_3 -u GIT_CONFIG_VALUE_3 \
    HOME="$d/empty-home" PATH="$fakebin:$PATH" FM_TASK_ID="cg-ship" \
    bash -c 'cd "$1" && eval "$2"' _ "$wt" "$staged_line" 2>&1); rc=$?
  expect_code 0 "$rc" "staged launch wrapper ran cleanly"$'\n'"$out"
  assert_contains "$out" "COMMIT_RC=1" "loosening commit inside spawned ship environment must be blocked"$'\n'"$out"
  assert_contains "$out" "Blocked: tsconfig.json" "spawned ship worker sees Blocked message"
  git -C "$wt" reset -q HEAD tsconfig.json
  git -C "$wt" checkout -q -- tsconfig.json

  # An older Git ignores config hooks: the start warns and proceeds; 2.54 does not warn
  local real_git old_id old_version
  real_git=$(command -v git)
  for old_version in 2.53.0 2.54.0; do
    cat > "$fakebin/git" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != --version ] || { echo 'git version $old_version'; exit 0; }
exec '$real_git' "\$@"
SH
    chmod +x "$fakebin/git"
    old_id="cg-git-${old_version//./-}"
    fm_test_spawn_brief "$home" "$old_id" "Test checks-guard Git version."
    printf '\n# Definition of done\nDelivery contract: mode=direct-PR\n' >> "$home/data/$old_id/brief.md"
    out=$(run_sp "$old_id" "$proj" --mode direct-PR --yolo off --harness claude 2>&1); rc=$?
    expect_code 0 "$rc" "spawn on Git $old_version must proceed"$'\n'"$out"
    if [ "$old_version" = 2.53.0 ]; then
      assert_contains "$out" "older than 2.54" "spawn on Git $old_version must warn"
    else
      assert_not_contains "$out" "older than 2.54" "spawn on Git $old_version must not warn"
    fi
    rm -f "$fakebin/git"
  done

  # 3. config/checks-guard ON + scout spawn injects hook.fm-checks-guard.* too
  fm_fake_exit0 "$fakebin" claude
  fm_test_spawn_brief "$home" cg-scout "Test scout checks-guard."
  out=$(run_sp cg-scout "$proj" --scout --harness claude); rc=$?
  expect_code 0 "$rc" "scout spawn with checks-guard on must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_contains "$launch" "fm-checks-guard.py" "scout launch must inject checks-guard"

  # 4. config/checks-guard ON + config/keep-ai-trailers ON: injects checks-guard WITHOUT core.hooksPath
  : > "$home/config/keep-ai-trailers"
  fm_test_spawn_brief "$home" cg-keep-trailers "Test keep-ai-trailers with checks-guard."
  printf '\n# Definition of done\nDelivery contract: mode=direct-PR\n' >> "$home/data/cg-keep-trailers/brief.md"
  out=$(run_sp cg-keep-trailers "$proj" --mode direct-PR --yolo off --harness claude); rc=$?
  expect_code 0 "$rc" "ship spawn with checks-guard + keep-ai-trailers must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_contains "$launch" "fm-checks-guard.py" "checks-guard still injects under keep-ai-trailers"
  assert_not_contains "$launch" "fm-git-strip-ai-trailers.sh" "keep-ai-trailers still omits strip hooks"
  rm -f "$home/config/keep-ai-trailers"

  # 5. config/checks-guard ON + --secondmate: secondmate does NOT get hook, but inherits config/checks-guard
  mkdir -p "$sm/bin" "$sm/config" "$sm/data" "$sm/state"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf 'sm-cg\n' > "$sm/.fm-secondmate-home"
  printf 'charter for sm-cg\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  printf 'manual\n' > "$sm/config/backlog-backend"
  git -C "$sm" init -q -b main
  fm_test_spawn_brief "$home" sm-cg "Test secondmate checks-guard."
  out=$(run_sp sm-cg "$sm" --secondmate --harness claude); rc=$?
  expect_code 0 "$rc" "secondmate spawn with checks-guard on must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_not_contains "$launch" "fm-checks-guard.py" "secondmate launch must never receive checks-guard"
  [ -e "$sm/config/checks-guard" ] || fail "secondmate home did not inherit config/checks-guard"

  # 6. Relaunch via bin/fm-control.sh relaunch: preserves checks-guard when ON, clears stale pane entries when OFF
  local ctl_dir="$d/ctl-fake" ctl_bin="$d/ctl-fakebin"
  mkdir -p "$ctl_dir" "$ctl_bin"
  printf 'claude\n' > "$ctl_dir/command"
  printf '%s\n' "$wt" > "$ctl_dir/cwd"
  printf 'fm-cg-ship\n' > "$ctl_dir/windows"
  cat > "$ctl_bin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_CG_CTL_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        /exit|/quit) printf 'zsh\n' > "$D/command" ;;
        ". '"*"'")
          staged=${payload#". '"}; staged=${staged%"'"}
          [ ! -f "$staged" ] || payload=$(cat "$staged")
          printf '%s\n' "$payload" >> "$FM_FAKE_LAUNCH_LOG"
          printf 'claude\n' > "$D/command"
          ;;
        *) printf '%s\n' "$payload" >> "$FM_FAKE_LAUNCH_LOG" ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; exit 0 ;;
        *pane_dead*) printf '0\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows)
    cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$ctl_bin/tmux"
  cp "$fakebin/claude" "$ctl_bin/claude"
  cp "$fakebin/treehouse" "$ctl_bin/treehouse"
  fm_test_fake_sleep_noop "$ctl_bin"

  : > "$launch_log"
  out=$(
    HOME="$d/empty-home" CLAUDE_CONFIG_DIR="" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
      FM_CG_CTL_DIR="$ctl_dir" FM_FAKE_LAUNCH_LOG="$launch_log" FM_SEND_SETTLE=0 \
      PATH="$ctl_bin:$PATH" \
      bash "$CONTROL" cg-ship relaunch --note "keep checks-guard on relaunch" 2>&1
  ); rc=$?
  expect_code 0 "$rc" "fm-control.sh relaunch with checks-guard on must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_contains "$launch" "fm-checks-guard.py" "fm-control.sh relaunch with checks-guard on preserves hook injection"
  assert_contains "$launch" "--env-file" "fm-control.sh relaunch uses --env-file to refresh hook cleanly"

  rm -f "$home/config/checks-guard"
  printf 'claude\n' > "$ctl_dir/command"
  : > "$launch_log"
  out=$(
    HOME="$d/empty-home" CLAUDE_CONFIG_DIR="" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
      FM_CG_CTL_DIR="$ctl_dir" FM_FAKE_LAUNCH_LOG="$launch_log" FM_SEND_SETTLE=0 \
      PATH="$ctl_bin:$PATH" \
      bash "$CONTROL" cg-ship relaunch --note "clear checks-guard after turning off" 2>&1
  ); rc=$?
  expect_code 0 "$rc" "fm-control.sh relaunch after turning checks-guard off must succeed"$'\n'"$out"
  launch=$(fm_test_launch_unframe "$(cat "$launch_log")")
  assert_contains "$launch" "--clear-env-file" "fm-control.sh relaunch with checks-guard off clears stale pane hook entries"
  staged_line=$(cat "$launch_log")
  cat > "$ctl_bin/claude" <<'SH'
#!/usr/bin/env bash
printf 'COUNT=%s\n' "${GIT_CONFIG_COUNT:-unset}"
git -C "$PWD" config --get hook.fm-checks-guard.event || printf 'NO_GUARD\n'
SH
  chmod +x "$ctl_bin/claude"
  # shellcheck disable=SC2016 # Positional args expand inside the child bash -c shell.
  out=$(env -u GIT_CONFIG_PARAMETERS -u XDG_CONFIG_HOME \
    -u GIT_CONFIG_KEY_2 -u GIT_CONFIG_VALUE_2 -u GIT_CONFIG_KEY_3 -u GIT_CONFIG_VALUE_3 \
    HOME="$d/empty-home" PATH="$ctl_bin:$PATH" FM_TASK_ID="cg-ship" \
    GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=hook.fm-checks-guard.event GIT_CONFIG_VALUE_0=pre-commit \
    GIT_CONFIG_KEY_1=hook.fm-checks-guard.command GIT_CONFIG_VALUE_1='exit 99' \
    bash -c 'cd "$1" && eval "$2"' _ "$wt" "$staged_line"); rc=$?
  expect_code 0 "$rc" "sourcing relaunch-off launch in previously guarded pane must succeed"$'\n'"$out"
  assert_contains "$out" "NO_GUARD" "stale hook.fm-checks-guard.* was cleared from reused pane shell"

  pass "bin/fm-spawn.sh and bin/fm-control.sh relaunch wire config/checks-guard for ship/scout, inherit into secondmates, and skip secondmates"
}

test_unit_and_code_settings_matrix
test_merge_commits_in_linked_worktree
test_rename_waiver_off_switch_and_step_aside
test_env_file_resilience_order_duplicate_cutoff
test_chaining_with_trailers_public_privacy_and_husky
test_spawn_and_relaunch_config_wiring

echo '# all fm-checks-guard tests passed'
