# shellcheck shell=bash
# Rendered agy 1.5.30 composer screens, as captured live with styling (gray is
# palette 8; the glyph is 12). Sourced by the composer and control tests.

# agy_screen <composer-rows> [footer] [panel-row]: <composer-rows> is the whole
# content between the two rules, already styled.
agy_screen() {
  local rows=$1 footer=${2-'? for shortcuts'} panel=${3:-} e=$'\033' rule i=0
  rule=
  while [ "$i" -lt 40 ]; do rule+='─'; i=$((i + 1)); done
  printf '%s\n' "${e}[0m${e}[1m${e}[38;5;4m> an earlier prompt${e}[0m" '' '  READY' '' \
    "${e}[0m${e}[38;5;8m$rule${e}[0m" "$rows" "${e}[0m${e}[38;5;8m$rule${e}[0m"
  [ -z "$panel" ] || printf '%s\n' "$panel" "${e}[0m${e}[38;5;8m$rule${e}[0m"
  printf '%s\n' "${e}[0m${e}[38;5;8m$footer${e}[0m        ${e}[38;5;3mauto${e}[0m${e}[2m · Gemini 4 Neon · high${e}[0m"
}

# agy_composer_row [typed-text]: the glyph row, with agy's gray placeholder
# when <typed-text> is omitted.
# shellcheck disable=SC2120 # the argument is optional.
agy_composer_row() {
  local e=$'\033'
  if [ "$#" = 0 ]; then
    printf '%s' "${e}[0m${e}[38;5;12m>${e}[0m ${e}[0m${e}[38;5;8mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)${e}[0m"
  else
    printf '%s' "${e}[0m${e}[38;5;12m>${e}[0m $1"
  fi
}
