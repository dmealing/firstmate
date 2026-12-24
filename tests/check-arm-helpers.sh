#!/usr/bin/env bash
# Shared proof that arming a watcher check either finishes or leaves nothing
# half set up. Source after tests/lib.sh.

# assert_failed_arm_is_undone <scratch dir> <state> <check id> <arm command...>
# The arm command must succeed in this home when nothing is in its way. It ends
# armed.
assert_failed_arm_is_undone() {
  local scratch=$1 state=$2 id=$3 check trust target nohash tool armed bound leftover
  shift 3
  check="$state/$id.check.sh"
  trust="$state/$id.check-trust"
  target="$scratch/not-the-binding"
  nohash="$scratch/nohash"
  mkdir -p "$nohash"
  # Only this check's hash fails, so an arm that arms another check first still
  # reaches this one.
  # While the "once" file exists, only the first hash fails.
  for tool in sha256sum shasum; do
    cat > "$nohash/$tool" <<TOOL
#!/bin/sh
case "\$*" in
  *"$id.check.sh"*)
    [ ! -e "$nohash/recovered" ] || exec "$(command -v "$tool" || printf /bin/false)" "\$@"
    if [ -e "$nohash/once" ]; then mv "$nohash/once" "$nohash/recovered"; fi
    exit 1
    ;;
esac
exec "$(command -v "$tool" || printf /bin/false)" "\$@"
TOOL
    chmod +x "$nohash/$tool"
  done
  rm -f -- "$check" "$trust"

  # Registration refuses a symlink at the binding path.
  printf 'untouched\n' > "$target"
  ln -s "$target" "$trust"
  if "$@" >/dev/null 2>&1; then fail "$id: arm succeeded over a symlinked binding"; fi
  assert_absent "$check" "$id: a failed arm left an unbound check behind"
  [ -L "$trust" ] || fail "$id: a failed arm removed a symlink it did not write"
  [ "$(cat "$target")" = untouched ] || fail "$id: a failed arm wrote through the symlink"
  rm -f -- "$trust"

  # Registration also fails when it cannot hash the check.
  if fm_with_tools "$nohash" "$@" >/dev/null 2>&1; then fail "$id: arm succeeded without a hash"; fi
  assert_absent "$check" "$id: a failed first arm left an unbound check behind"
  assert_absent "$trust" "$id: a failed first arm left a binding behind"

  # A binding that no longer matches its check is removed along with it.
  "$@" >/dev/null || fail "$id: arm failed with nothing in its way"
  printf '# changed since it was bound\n' >> "$check"
  if fm_with_tools "$nohash" "$@" >/dev/null 2>&1; then fail "$id: re-arm succeeded without a hash"; fi
  assert_absent "$check" "$id: a failed re-arm left an unbound check behind"
  assert_absent "$trust" "$id: a failed re-arm left a stale binding behind"

  # A working check survives a re-arm that fails to bind. The hash fails once,
  # so the rollback can still prove the check it puts back.
  "$@" >/dev/null || fail "$id: arm failed after a rolled back arm"
  armed=$(cat "$check")
  bound=$(cat "$trust")
  : > "$nohash/once"
  if fm_with_tools "$nohash" "$@" >/dev/null 2>&1; then fail "$id: re-arm succeeded without a hash"; fi
  [ ! -e "$nohash/once" ] || fail "$id: the re-arm never tried to hash its check"
  [ "$(cat "$check" 2>/dev/null)" = "$armed" ] && [ "$(cat "$trust" 2>/dev/null)" = "$bound" ] \
    || fail "$id: a failed re-arm did not keep the working check"

  # A working check survives a re-arm that cannot finish copying it.
  mkdir -p "$scratch/nocp"
  cat > "$scratch/nocp/cp" <<TOOL
#!/bin/sh
case "\$*" in
  *"$id.check.sh"*)
    for dest; do :; done
    printf 'partial' > "\$dest"
    exit 1
    ;;
esac
exec "$(command -v cp)" "\$@"
TOOL
  chmod +x "$scratch/nocp/cp"
  if fm_with_tools "$scratch/nocp" "$@" >/dev/null 2>&1; then fail "$id: re-arm succeeded without a copy"; fi
  [ "$(cat "$check" 2>/dev/null)" = "$armed" ] && [ "$(cat "$trust" 2>/dev/null)" = "$bound" ] \
    || fail "$id: a re-arm that could not copy the working check did not keep it"

  leftover=$(find "$state" -maxdepth 1 -name '.fm-custom-check-*' -print)
  [ -z "$leftover" ] || fail "$id: arming leaked temporary files: $leftover"
}

fm_with_tools() ( # <dir of failing tools> <command...>
  PATH="$1:$PATH"
  export PATH
  shift
  "$@"
)
