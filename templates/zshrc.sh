#!/usr/bin/env bash
set -euo pipefail

# render_zshrc — builds the Work-Swift-Kit shell fragment.
#
# IMPORTANT: this NO LONGER owns the whole ~/.zshrc. It renders a fragment to
# ${WSK_DIR}/.rendered/wsk-zshrc; lib/stow.sh:inject_zshrc_block() then splices
# that fragment into the user's real ~/.zshrc between managed markers, so any
# pre-existing user config is preserved.
# Each section is its own heredoc append so it reads on its own.
# shellcheck disable=SC2129
render_zshrc() {
  local out="${WSK_DIR}/.rendered/wsk-zshrc"
  mkdir -p "${WSK_DIR}/.rendered"

  cat > "$out" <<'EOF'
# typeset -U keeps $path unique — macOS path_helper already adds
# /opt/homebrew/bin, so a raw export would duplicate it.
typeset -U path PATH
path=(/opt/homebrew/bin "$HOME/.local/bin" "$HOME/Library/pnpm" "$HOME/.fzf/bin" $path)

autoload -Uz compinit && compinit

eval "$(starship init zsh)"
eval "$(zoxide init zsh)"

EOF

  # claude wrapper — bare `claude` resolves the account, then launches
  # Claude Code with that account's CLAUDE_CONFIG_DIR.
  #   - If CLAUDE_CONFIG_DIR is already set (e.g. via the work/personal helpers
  #     or claude-<acct> shorthands), honor it and skip everything.
  #   - If $PWD is inside an account's PROJECTS_DIR, use that account
  #     automatically — no prompt (mirrors git's includeIf behavior).
  #   - 0 accounts → plain claude.  1 account → use it directly, no prompt.
  #   - 2+ accounts outside any PROJECTS_DIR → fzf picker.
  local acct_list="" acct_dir_list="" acct_gh_list="" _pd _gh
  for acct in "${WSK_ACCOUNTS[@]}"; do
    acct_list+="\"${acct}\" "
    _pd=$(grep '^PROJECTS_DIR=' "${WSK_ACCOUNTS_DIR}/${acct}.env" | cut -d= -f2-)
    [[ -n "$_pd" ]] && acct_dir_list+="\"${acct}:${_pd}\" "
    _gh=$(grep '^GIT_GITHUB_USER=' "${WSK_ACCOUNTS_DIR}/${acct}.env" | cut -d= -f2-)
    [[ -n "$_gh" ]] && acct_gh_list+="\"${acct}:${_gh}\" "
  done

  cat >> "$out" <<'GAEOF'
# gentle-ai interceptor: subcommands that regenerate ~/.claude (install, sync,
# upgrade, restore) are routed through WSK so account isolation is preserved.
# All other subcommands (e.g. `gentle-ai --version`) pass straight through.
function gentle-ai() {
  local subcmd="${1:-}"
  case "$subcmd" in
    install|sync|upgrade|restore)
      echo "[wsk] routing 'gentle-ai ${subcmd}' through wsk sync to preserve account isolation"
      wsk sync
      ;;
    *)
      command gentle-ai "$@"
      ;;
  esac
}

GAEOF

  cat >> "$out" <<EOF
function claude() {
  # Keep a stray ~/.claude from double-loading config (IDE/desktop launches
  # without CLAUDE_CONFIG_DIR recreate it). Silently moves regenerable residue
  # aside; warns only when ~/.claude holds real user config.
  _wsk_autoheal_dot_claude

  if [[ -n "\${CLAUDE_CONFIG_DIR:-}" ]]; then
    command claude "\$@"
    return
  fi

  local -a _wsk_accts=(${acct_list})
  local -a _wsk_acct_dirs=(${acct_dir_list})
  local -a _wsk_acct_ghs=(${acct_gh_list})

  if (( \${#_wsk_accts[@]} == 0 )); then
    command claude "\$@"
    return
  fi

  # Resolve the target account: by PWD first, then single-account, then fzf.
  local _target_acct="" _cd_after=0 _pair _acct _dir
  for _pair in "\${_wsk_acct_dirs[@]}"; do
    _acct="\${_pair%%:*}"
    _dir="\${_pair#*:}"
    if [[ "\$PWD" == "\$_dir" || "\$PWD" == "\$_dir"/* ]]; then
      _target_acct="\$_acct"   # auto-detected — keep current PWD
      break
    fi
  done

  if [[ -z "\$_target_acct" ]]; then
    if (( \${#_wsk_accts[@]} == 1 )); then
      _target_acct="\${_wsk_accts[1]}"
    else
      _target_acct=\$(printf '%s\\n' "\${_wsk_accts[@]}" | fzf --prompt="claude › " --height=40% --reverse) || return
      [[ -z "\$_target_acct" ]] && return
      _cd_after=1   # explicit choice — land in the chosen account's route on exit
    fi
  fi

  # Switch gh to the account's user (global side effect).
  local _gh_pair _gh=""
  for _gh_pair in "\${_wsk_acct_ghs[@]}"; do
    if [[ "\${_gh_pair%%:*}" == "\$_target_acct" ]]; then
      _gh="\${_gh_pair#*:}"
      break
    fi
  done
  [[ -n "\$_gh" ]] && _wsk_gh_switch "\$_gh"

  # On an explicit pick, cd into the account's projects dir so exiting claude
  # leaves you in the route you chose.
  if (( _cd_after )); then
    local _pd_pair _pd=""
    for _pd_pair in "\${_wsk_acct_dirs[@]}"; do
      if [[ "\${_pd_pair%%:*}" == "\$_target_acct" ]]; then
        _pd="\${_pd_pair#*:}"
        break
      fi
    done
    [[ -n "\$_pd" && -d "\$_pd" ]] && cd "\$_pd"
  fi

  CLAUDE_CONFIG_DIR="\$HOME/.claude-\${_target_acct}" command claude "\$@"
}

EOF

  # _wsk_autoheal_dot_claude helper — written once, shared by the claude wrapper.
  # ROOT CAUSE this addresses: Claude Code launched WITHOUT CLAUDE_CONFIG_DIR
  # (the IDE/JetBrains extensions, the desktop app, cron jobs, or a plain
  # `command claude` that bypasses this wrapper) falls back to ~/.claude, where
  # it migrates the legacy ~/.claude.json and creates sessions/ + backups/.
  # That stray dir then double-loads CLAUDE.md and skills via ancestor traversal.
  # Heal it automatically instead of only nagging:
  #   - symlink                       → remove (leftover; pure double-load risk)
  #   - real dir with NO user config  → move to a rolling ~/.claude.autoheal-bak
  #   - real dir WITH user config     → warn only (never destroy user data)
  cat >> "$out" <<'EOF'
function _wsk_autoheal_dot_claude() {
  local dot="$HOME/.claude"
  [[ -e "$dot" || -L "$dot" ]] || return 0

  if [[ -L "$dot" ]]; then
    rm -f "$dot" 2>/dev/null
    return 0
  fi

  # Genuine user config present — do not touch it, just warn.
  if _wsk_dot_claude_has_user_config "$dot"; then
    echo "[wsk] WARNING: ~/.claude holds real config — may double-load. Run: wsk fix-claude" >&2
    return 0
  fi

  # Regenerable residue (sessions/, backups/, statsig/, .claude.json, hooks
  # another tool injected) — fold it aside into a single rolling backup so it
  # stops double-loading config.
  rm -rf "$HOME/.claude.autoheal-bak" 2>/dev/null
  mv "$dot" "$HOME/.claude.autoheal-bak" 2>/dev/null
}

# Succeeds when a ~/.claude directory holds config the user wrote: CLAUDE.md,
# skills, agents, commands, or a settings.json with anything beyond hooks that
# third-party tools inject. Orca's agent view writes a settings.json holding
# only its own hooks (every command runs ~/.orca/agent-hooks/claude-hook.sh);
# that file alone must not block the heal, or ~/.claude is never cleaned.
# Keep in sync with _doctor_dot_claude_has_user_config in lib/doctor.sh.
function _wsk_dot_claude_has_user_config() {
  local dot="$1"
  [[ -f "$dot/CLAUDE.md" || -d "$dot/skills" || -d "$dot/agents" || -d "$dot/commands" ]] && return 0
  [[ -f "$dot/settings.json" ]] || return 1
  # Without jq the settings cannot be inspected: assume they are the user's.
  command -v jq >/dev/null 2>&1 || return 0
  jq -e '
    (keys - ["hooks"] | length) == 0
    and ([.. | .command? | strings] | all(test("/\\.orca/agent-hooks/")))
  ' "$dot/settings.json" >/dev/null 2>&1 && return 1
  return 0
}

EOF

  # _wsk_gh_switch helper — written once, shared by all claude wrappers.
  # GLOBAL side effect: gh auth switch changes the active gh account for the
  # entire machine session, not only the current terminal.
  cat >> "$out" <<'EOF'
function _wsk_gh_switch() {
  local _gh_user="$1"
  if ! command -v gh >/dev/null 2>&1; then
    echo "[wsk] gh not found — skipping account switch" >&2
    return 0
  fi
  gh auth switch --user "$_gh_user" 2>/dev/null || \
    echo "[wsk] gh auth switch failed — Claude will use current active gh account" >&2
  return 0
}

EOF

  # _switch_profile helper — written once, shared by all profile functions
  cat >> "$out" <<'EOF'
function _wsk_switch_profile() {
  local gh_user="$1" claude_config="$2" base="$3"
  shift 3
  local arg="${1:-}"

  gh auth switch --user "$gh_user" 2>/dev/null && \
    echo "gh → $gh_user" || echo "gh: could not switch to $gh_user"

  if [[ "$arg" == "-p" ]]; then
    ls "$base"; return
  fi

  local project
  if [[ -n "$arg" ]]; then
    if [[ -d "$base/$arg" ]]; then
      project="$arg"
    else
      project=$(find "$base" -maxdepth 1 -mindepth 1 -type d -exec basename {} \; | grep -i "^$arg" | head -1)
    fi
    [[ -z "$project" ]] && echo "no project matching '$arg'" && return 1
  else
    project=$(find "$base" -maxdepth 1 -mindepth 1 -type d -exec basename {} \; \
      | fzf --prompt="${base##*/} › " --height=40%)
    [[ -z "$project" ]] && return
  fi

  cd "$base/$project" && CLAUDE_CONFIG_DIR="$claude_config" claude
}

EOF

  for acct in "${WSK_ACCOUNTS[@]}"; do
    local env_file="${WSK_ACCOUNTS_DIR}/${acct}.env"

    local projects_dir github_user
    projects_dir=$(grep '^PROJECTS_DIR=' "$env_file" | cut -d= -f2-)
    github_user=$(grep '^GIT_GITHUB_USER=' "$env_file" | cut -d= -f2-)

    local fn_base="$projects_dir"
    local fn_claude_dir="$HOME/.claude-${acct}"
    local fn_gh_user="$github_user"

    # unified profile function: switches gh + opens claude
    cat >> "$out" <<EOF
function ${acct}() {
  _wsk_switch_profile "${fn_gh_user}" "${fn_claude_dir}" "${fn_base}" "\$@"
}

# claude-only shorthand: launch claude with account config; switch gh account first.
# GLOBAL side effect: _wsk_gh_switch changes the active gh account for the entire session.
function claude-${acct}() {
  _wsk_gh_switch "${fn_gh_user}"
  CLAUDE_CONFIG_DIR="${fn_claude_dir}" claude "\$@"
}

# gh-only shorthand
function gh-${acct}() {
  gh auth switch --user "${fn_gh_user}" 2>/dev/null && gh "\$@"
}

EOF
  done
}
