#!/usr/bin/env bash

FM_CUSTOM_CHECK_HASH=
FM_CUSTOM_CHECK_SNAPSHOT=

fm_custom_check_sha256() {
  local file=$1 line hash
  if command -v sha256sum >/dev/null 2>&1; then
    line=$(sha256sum "$file" 2>/dev/null) || return 1
  elif command -v shasum >/dev/null 2>&1; then
    line=$(shasum -a 256 "$file" 2>/dev/null) || return 1
  else
    return 1
  fi
  IFS=' ' read -r hash _ <<< "$line"
  hash=${hash#\\}
  [ -n "$hash" ] || return 1
  printf '%s\n' "$hash"
}

fm_custom_check_trust_read() {
  local state=$1 id=$2 trust state_device version hash
  FM_CUSTOM_CHECK_HASH=
  fm_pr_task_id_valid "$id" || return 1
  [ -d "$state" ] && [ ! -L "$state" ] || return 1
  state_device=$(fm_pr_file_device "$state") || return 1
  trust="$state/$id.check-trust"
  fm_pr_private_file_valid "$trust" 600 "$state_device" || return 1
  exec 9< "$trust" || return 1
  IFS= read -r version <&9 || { exec 9<&-; return 1; }
  IFS= read -r hash <&9 || { exec 9<&-; return 1; }
  if IFS= read -r _extra <&9; then
    exec 9<&-
    return 1
  fi
  exec 9<&-
  [ "$version" = fm-custom-check-v1 ] || return 1
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || return 1
  FM_CUSTOM_CHECK_HASH=$hash
}

fm_custom_check_registered() {
  local state=$1 id=$2 check hash state_device
  check="$state/$id.check.sh"
  fm_custom_check_trust_read "$state" "$id" || return 1
  state_device=$(fm_pr_file_device "$state") || return 1
  fm_pr_private_file_valid "$check" 700 "$state_device" || return 1
  hash=$(fm_custom_check_sha256 "$check") || return 1
  [ "$hash" = "$FM_CUSTOM_CHECK_HASH" ]
}

fm_custom_check_snapshot_prepare() {
  local state=$1 id=$2 check hash state_device
  fm_custom_check_snapshot_cleanup
  check="$state/$id.check.sh"
  fm_custom_check_trust_read "$state" "$id" || return 1
  state_device=$(fm_pr_file_device "$state") || return 1
  fm_pr_private_file_valid "$check" 700 "$state_device" || return 1
  FM_CUSTOM_CHECK_SNAPSHOT=$(mktemp "$state/.fm-custom-check.XXXXXX") || return 1
  cp "$check" "$FM_CUSTOM_CHECK_SNAPSHOT" || { fm_custom_check_snapshot_cleanup; return 1; }
  chmod 0600 "$FM_CUSTOM_CHECK_SNAPSHOT" || { fm_custom_check_snapshot_cleanup; return 1; }
  [ -f "$FM_CUSTOM_CHECK_SNAPSHOT" ] && [ ! -L "$FM_CUSTOM_CHECK_SNAPSHOT" ] \
    || { fm_custom_check_snapshot_cleanup; return 1; }
  [ "$(fm_pr_file_mode "$FM_CUSTOM_CHECK_SNAPSHOT")" = 600 ] \
    || { fm_custom_check_snapshot_cleanup; return 1; }
  [ "$(fm_pr_file_device "$FM_CUSTOM_CHECK_SNAPSHOT")" = "$state_device" ] \
    || { fm_custom_check_snapshot_cleanup; return 1; }
  [ "$(fm_pr_file_link_count "$FM_CUSTOM_CHECK_SNAPSHOT")" = 1 ] \
    || { fm_custom_check_snapshot_cleanup; return 1; }
  hash=$(fm_custom_check_sha256 "$FM_CUSTOM_CHECK_SNAPSHOT") \
    || { fm_custom_check_snapshot_cleanup; return 1; }
  [ "$hash" = "$FM_CUSTOM_CHECK_HASH" ] || { fm_custom_check_snapshot_cleanup; return 1; }
}

fm_custom_check_snapshot_cleanup() {
  [ -z "$FM_CUSTOM_CHECK_SNAPSHOT" ] || rm -f -- "$FM_CUSTOM_CHECK_SNAPSHOT"
  FM_CUSTOM_CHECK_SNAPSHOT=
}

# Install the generated check read from stdin as state/<id>.check.sh and bind it
# with fm-check-register.sh.
# An unbound check is not inert: the watcher rejects it on every cycle and wakes
# firstmate about it. So a failed or interrupted install puts back a check that
# is still bound, and otherwise removes both files. A symlink at the binding path
# is not a binding this repo wrote, so it stays and keeps the next arm refused.
# The body is a subshell, so its traps never replace the caller's.
fm_custom_check_install() (  # <state> <id>; check on stdin
  state=$1
  id=$2
  check="$state/$id.check.sh"
  trust="$state/$id.check-trust"
  staged=
  backup=
  umask 077
  # shellcheck disable=SC2329 # Run by the EXIT trap below.
  rollback() {
    trap '' HUP INT TERM
    [ -z "$staged" ] || rm -f -- "$staged"
    [ -z "$backup" ] || mv -f -- "$backup" "$check" 2>/dev/null || rm -f -- "$backup"
    ! fm_custom_check_registered "$state" "$id" || return 0
    rm -f -- "$check"
    [ -L "$trust" ] || rm -f -- "$trust"
  }
  device=$(fm_pr_file_device "$state") || exit 1
  if ! fm_pr_regular_destination_on_device_or_absent "$check" "$device"; then
    printf 'error: unsafe check destination: %s\n' "$check" >&2
    exit 1
  fi
  trap rollback EXIT
  trap 'exit 1' HUP INT TERM
  if [ -e "$check" ]; then
    staged=$(mktemp "$state/.fm-custom-check-backup.XXXXXX") || exit 1
    cp -p -- "$check" "$staged" || exit 1
    backup=$staged
    staged=
  fi
  staged=$(mktemp "$state/.fm-custom-check-staged.XXXXXX") || exit 1
  cat > "$staged" || exit 1
  chmod 0700 "$staged" || exit 1
  mv -f -- "$staged" "$check" || exit 1
  staged=
  FM_STATE_OVERRIDE="$state" "$(dirname "${BASH_SOURCE[0]}")/fm-check-register.sh" "$id" || exit 1
  trap - EXIT HUP INT TERM
  [ -z "$backup" ] || rm -f -- "$backup"
)
