#!/usr/bin/env bash
set -euo pipefail

# claude.sh — Claude Code and codebase-memory-mcp installers, per-account MCP config writer.
# Depends on: lib/log.sh, lib/ui.sh, lib/os.sh (WSK_OS), lib/node.sh (node prereq).

# Guard against double-source.
if declare -f install_claude_code > /dev/null 2>&1; then
  return 0
fi

# ---------------------------------------------------------------------------
# install_claude_code
# Installs Claude Code via the official cross-platform curl installer.
# Idempotent via command -v claude.
# Windows: prints a PowerShell instruction, no installer run.
# ---------------------------------------------------------------------------
install_claude_code() {
  if command -v claude &>/dev/null; then
    if claude --version &>/dev/null 2>&1; then
      check_pass "claude already installed"
      return 0
    fi
    log_info "claude wrapper found but native binary missing — reinstalling..."
  fi

  if [[ "${WSK_OS:-}" == "windows" ]]; then
    log_info "Run in PowerShell: irm https://claude.ai/install.ps1 | iex"
    return 0
  fi

  ui_spin "Installing Claude Code..." bash -c 'curl -fsSL https://claude.ai/install.sh | bash'
}

# ---------------------------------------------------------------------------
# _codebase_memory_bin
# Resolves the codebase-memory-mcp binary path. The official installer drops it
# at ~/.local/bin, which is NOT guaranteed to be on Claude Code's PATH when it
# spawns MCP servers — so MCP entries must use an absolute command. Prefer a
# PATH hit (custom installs) and fall back to the documented install location.
# ---------------------------------------------------------------------------
_codebase_memory_bin() {
  command -v codebase-memory-mcp 2>/dev/null || printf '%s\n' "${HOME}/.local/bin/codebase-memory-mcp"
}

# ---------------------------------------------------------------------------
# _write_codebase_memory_mcp_config <account> <cfg_dir>
# Registers the codebase-memory-mcp MCP server for the given account.
# Target file: $cfg_dir/.claude.json (user-scope MCP, NOT .mcp.json).
# Claude Code reads MCP servers from .claude.json under mcpServers; .mcp.json
# is project-scope only (repo root) and is never read from a config dir.
#
# The server is a stdio MCP that takes no arguments; it is registered with the
# ABSOLUTE binary path (see _codebase_memory_bin) so Claude can launch it even
# when ~/.local/bin is absent from its PATH.
#
# Primary path: CLAUDE_CONFIG_DIR="$cfg_dir" claude mcp add --scope user codebase-memory-mcp
#   (requires claude CLI on PATH; writes to .claude.json automatically).
# Fallback:     jq-merge entry into .claude.json (creates file if absent).
# Idempotent:   skips if "codebase-memory-mcp" key already present in .claude.json.
# ---------------------------------------------------------------------------
_write_codebase_memory_mcp_config() {
  local acct="$1" cfg_dir="$2"
  local claude_json="${cfg_dir}/.claude.json"
  local cbm_bin
  cbm_bin="$(_codebase_memory_bin)"

  mkdir -p "$cfg_dir"

  # Idempotency: already registered in .claude.json?
  if [[ -f "$claude_json" ]] && grep -q '"codebase-memory-mcp"' "$claude_json" 2>/dev/null; then
    check_pass "${acct}: codebase-memory-mcp MCP already configured"
    return 0
  fi

  local cbm_entry
  cbm_entry="$(printf '{"command":"%s","args":[]}' "$cbm_bin")"

  # Primary path: use claude CLI with CLAUDE_CONFIG_DIR
  if command -v claude &>/dev/null; then
    CLAUDE_CONFIG_DIR="$cfg_dir" claude mcp add --scope user codebase-memory-mcp -- "$cbm_bin"
    check_pass "${acct}: codebase-memory-mcp MCP registered (claude mcp add)"
    return 0
  fi

  # Fallback: jq-merge into .claude.json
  if command -v jq &>/dev/null; then
    if [[ ! -f "$claude_json" ]]; then
      printf '{"mcpServers":{}}\n' > "$claude_json"
    fi
    local tmp
    tmp="$(mktemp)"
    jq --argjson entry "$cbm_entry" \
       '.mcpServers."codebase-memory-mcp" = $entry' \
       "$claude_json" > "$tmp" && mv "$tmp" "$claude_json"
    check_pass "${acct}: codebase-memory-mcp MCP config written (.claude.json)"
    return 0
  fi

  check_warn "${acct}: claude CLI and jq both absent — add codebase-memory-mcp MCP server manually"
}

# ---------------------------------------------------------------------------
# install_rtk
# Installs RTK (Rust Token Killer) via Homebrew and wires the PreToolUse hook
# into EVERY account's Claude settings so Bash commands are auto-compressed.
# NOTE: `rtk init -g` does NOT write the hook itself — it only prints a manual
# snippet — so the kit merges the hook entry directly via jq.
# Idempotent via command -v rtk and per-account hook checks.
# ---------------------------------------------------------------------------
_write_rtk_hook() {
  local acct="$1"
  local cfg_dir="${HOME}/.claude-${acct}"
  local settings="${cfg_dir}/settings.json"

  mkdir -p "$cfg_dir"

  if [[ -f "$settings" ]] && grep -q 'rtk hook claude' "$settings" 2>/dev/null; then
    check_pass "${acct}: rtk hook already configured"
    return 0
  fi

  if ! command -v jq &>/dev/null; then
    check_warn "${acct}: jq not available — add the rtk PreToolUse hook to ${settings} manually"
    return 0
  fi

  [[ -f "$settings" ]] || printf '{}\n' > "$settings"

  local tmp
  tmp="$(mktemp)"
  jq '.hooks.PreToolUse = ((.hooks.PreToolUse // []) + [{
        matcher: "Bash",
        hooks: [{ type: "command", command: "rtk hook claude" }]
      }])' "$settings" > "$tmp" && mv "$tmp" "$settings"
  check_pass "${acct}: rtk hook configured"
}

install_rtk() {
  if ! command -v rtk &>/dev/null; then
    ui_spin "Installing rtk..." brew install rtk
  else
    check_pass "rtk already installed"
  fi

  command -v rtk &>/dev/null || return 0

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    load_accounts
  fi

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    check_warn "no accounts configured — rtk hook not wired (run accounts setup first)"
    return 0
  fi

  local acct
  for acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    _write_rtk_hook "$acct"
  done
}

# ---------------------------------------------------------------------------
# install_caveman
# Enables the Caveman token-compression plugin for EVERY account via the
# Claude Code plugin system (marketplace entry + enabledPlugins).
# Plugin-based install only — the standalone curl installer is intentionally
# NOT used because it duplicates the plugin's SessionStart/UserPromptSubmit
# hooks (both fire on every prompt).
# Idempotent via per-account settings checks.
# ---------------------------------------------------------------------------
_enable_caveman_plugin() {
  local acct="$1"
  local cfg_dir="${HOME}/.claude-${acct}"
  local settings="${cfg_dir}/settings.json"

  mkdir -p "$cfg_dir"

  if [[ -f "$settings" ]] && grep -q '"caveman@caveman"' "$settings" 2>/dev/null; then
    check_pass "${acct}: caveman plugin already enabled"
    # Fall through to cache check even when settings already enabled.
  else
    if ! command -v jq &>/dev/null; then
      check_warn "${acct}: jq not available — enable the caveman plugin in ${settings} manually"
      return 0
    fi

    [[ -f "$settings" ]] || printf '{}\n' > "$settings"

    local tmp
    tmp="$(mktemp)"
    jq '.enabledPlugins."caveman@caveman" = true
        | .extraKnownMarketplaces.caveman = {
            source: { source: "github", repo: "JuliusBrussee/caveman" }
          }' "$settings" > "$tmp" && mv "$tmp" "$settings"
    check_pass "${acct}: caveman plugin enabled"
  fi

  # ---------------------------------------------------------------------------
  # Plugin cache verification
  # After enabling (or confirming already-enabled), check that the plugin cache
  # dir exists.  gentle-ai reconfigure wipe removes it, causing Claude Code to
  # error "Plugin directory does not exist … run /plugin to reinstall".
  #
  # Strategy:
  #   1. Cache dir present  → nothing to do.
  #   2. Cache dir missing, sibling ~/.claude-*/plugins/cache/caveman found
  #                         → copy it with cp -r.
  #   3. Cache dir missing, no sibling → emit check_warn with /plugin hint.
  # ---------------------------------------------------------------------------
  local cache_dir="${cfg_dir}/plugins/cache/caveman"
  if [[ -d "$cache_dir" ]]; then
    return 0
  fi

  # Search sibling account dirs for a copy of the cache.
  local sibling_cache=""
  local _sib
  for _sib in "${HOME}"/.claude-*/plugins/cache/caveman; do
    # Skip the current account's own (missing) dir and glob non-matches.
    [[ -d "$_sib" ]] || continue
    [[ "$_sib" == "$cache_dir" ]] && continue
    sibling_cache="$_sib"
    break
  done

  if [[ -n "$sibling_cache" ]]; then
    mkdir -p "${cfg_dir}/plugins/cache"
    cp -r "$sibling_cache" "${cfg_dir}/plugins/cache/caveman"
    check_pass "${acct}: caveman plugin cache restored from sibling account"
  else
    check_warn "${acct}: caveman plugin cache missing — open a Claude session in that profile and run /plugin to reinstall caveman"
  fi
}

install_caveman() {
  if ! command -v node &>/dev/null; then
    check_warn "caveman requires Node ≥18 — skipping"
    return 0
  fi

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    load_accounts
  fi

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    check_warn "no accounts configured — caveman not enabled (run accounts setup first)"
    return 0
  fi

  local acct
  for acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    _enable_caveman_plugin "$acct"
  done
}

# ---------------------------------------------------------------------------
# _account_permission_mode <account>
# Prints the permission mode for an account: CLAUDE_PERMISSION_MODE from
# accounts/<account>.env when it names a Claude Code mode, else "auto".
# Use it for an account whose model has no auto mode, such as a profile that
# runs local models: CLAUDE_PERMISSION_MODE=bypassPermissions.
# Warnings go to stderr so command substitution captures only the mode.
# ---------------------------------------------------------------------------
_account_permission_mode() {
  local acct="$1"
  local env_file="${WSK_ACCOUNTS_DIR:-${HOME}/.config/wsk/accounts}/${acct}.env"
  local mode=""
  if [[ -f "$env_file" ]]; then
    mode="$(grep '^CLAUDE_PERMISSION_MODE=' "$env_file" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
  fi
  case "$mode" in
    "") printf 'auto\n' ;;
    auto|default|acceptEdits|plan|dontAsk|bypassPermissions) printf '%s\n' "$mode" ;;
    *)
      check_warn "${acct}: CLAUDE_PERMISSION_MODE=${mode} is not a Claude Code permission mode — using auto" >&2
      printf 'auto\n'
      ;;
  esac
}

# ---------------------------------------------------------------------------
# _apply_claude_permissions <account>
# Deep-merges the permissions overlay (auto mode + deny guardrails) into
# ~/.claude-{acct}/settings.json. Creates the file as {} if absent.
# The account's CLAUDE_PERMISSION_MODE (see _account_permission_mode)
# replaces auto; bypassPermissions also skips its startup warning.
# Deny rules hold in every permission mode, so they guard secrets and
# irreversible commands whether the session runs in auto or bypass mode.
# Pre-existing settings keys not in the overlay are preserved; overlay wins
# on conflict. Idempotent — merging twice yields an identical file.
# Overlay path: ${WSK_DIR}/templates/claude-permissions-overlay.json
# ---------------------------------------------------------------------------
_apply_claude_permissions() {
  local acct="$1"
  local cfg_dir="${HOME}/.claude-${acct}"
  local settings="${cfg_dir}/settings.json"
  local overlay="${WSK_DIR}/templates/claude-permissions-overlay.json"

  mkdir -p "$cfg_dir"

  if [[ ! -f "$overlay" ]]; then
    check_warn "${acct}: permissions overlay not found at ${overlay} — skipping"
    return 0
  fi

  if ! command -v jq &>/dev/null; then
    check_warn "${acct}: jq not available — apply the permissions overlay manually"
    return 0
  fi

  local mode
  mode="$(_account_permission_mode "$acct")"
  log_info "${acct}: applying permissions overlay (defaultMode=${mode} + deny guardrails)"

  [[ -f "$settings" ]] || printf '{}\n' > "$settings"

  local tmp
  tmp="$(mktemp)"
  # Deep-merge: overlay wins on conflict; existing keys not in overlay are kept.
  # skipDangerousModePermissionPrompt only matters in bypass mode: it is kept
  # for an account that chose bypass and removed for every other mode.
  if ! jq -s --arg mode "$mode" '
      (.[0] * .[1])
      | .permissions.defaultMode = $mode
      | if $mode == "bypassPermissions"
        then .skipDangerousModePermissionPrompt = true
        else del(.skipDangerousModePermissionPrompt) end
    ' "$settings" "$overlay" > "$tmp"; then
    rm -f "$tmp"
    check_warn "${acct}: jq could not merge settings.json with the overlay (invalid JSON?) — permissions overlay not applied"
    return 0
  fi
  mv "$tmp" "$settings"
  check_pass "${acct}: permissions overlay applied"
}

# ---------------------------------------------------------------------------
# install_codebase_memory <account>
# Installs the codebase-memory-mcp binary (a precompiled, checksum-verified Rust
# binary placed at ~/.local/bin by the official installer) and registers the
# per-account MCP config in ~/.claude-{acct}/.claude.json.
# No Node.js required. Idempotent via _codebase_memory_bin presence.
# ---------------------------------------------------------------------------
install_codebase_memory() {
  local acct="$1"
  local cfg_dir="${HOME}/.claude-${acct}"
  local cbm_bin
  cbm_bin="$(_codebase_memory_bin)"

  if [[ -x "$cbm_bin" ]] || command -v codebase-memory-mcp &>/dev/null; then
    check_pass "codebase-memory-mcp already installed"
  else
    if [[ "${WSK_OS:-}" == "windows" ]]; then
      log_info "Run in PowerShell: irm https://raw.githubusercontent.com/DeusData/codebase-memory-mcp/main/install.ps1 | iex"
    else
      # --skip-config: install ONLY the binary. The upstream installer otherwise
      # auto-wires every detected agent (Gemini, OpenCode, VS Code) and writes a
      # stale config-dir .mcp.json + a raw PATH line into ~/.zshrc. WSK owns that
      # wiring instead: per-account .claude.json (below) + ~/.local/bin on PATH
      # via the rendered zshrc block. This keeps account isolation intact.
      ui_spin "Installing codebase-memory-mcp..." bash -c 'curl -fsSL https://raw.githubusercontent.com/DeusData/codebase-memory-mcp/main/install.sh | bash -s -- --skip-config'
    fi
  fi

  _write_codebase_memory_mcp_config "$acct" "$cfg_dir"
}

# ---------------------------------------------------------------------------
# run_codebase_memory_index [path]
# Seed or refresh the codebase-memory index for a project (default: current dir).
# Closes the gap where WSK registers the codebase-memory-mcp server per account
# but never builds an index, so a project shows empty code intelligence until it
# is first queried. The server's CLI is idempotent and safe to re-run.
# ---------------------------------------------------------------------------
run_codebase_memory_index() {
  local target="${1:-$PWD}"
  local cbm_bin
  cbm_bin="$(_codebase_memory_bin)"

  if [[ ! -x "$cbm_bin" ]] && ! command -v codebase-memory-mcp &>/dev/null; then
    log_error "codebase-memory-mcp not installed — run: wsk ai"
    return 1
  fi
  if [[ ! -d "$target" ]]; then
    log_error "Not a directory: ${target}"
    return 1
  fi

  # Resolve an absolute repo path — the CLI expects an absolute repo_path.
  local abs_target
  abs_target="$(cd "$target" && pwd)"

  ui_spin "Indexing codebase-memory (${abs_target})..." \
    "$cbm_bin" cli index_repository "$(printf '{"repo_path": "%s"}' "$abs_target")"
  check_pass "codebase-memory index ready: ${abs_target}"
}

# ---------------------------------------------------------------------------
# _write_context7_mcp_config <account> <cfg_dir>
# Registers the context7 MCP server for the given account.
# Target file: $cfg_dir/.claude.json (user-scope MCP, NOT .mcp.json).
# Claude Code reads MCP servers from .claude.json under mcpServers; .mcp.json
# is project-scope only (repo root) and is never read from a config dir.
#
# Primary path: CLAUDE_CONFIG_DIR="$cfg_dir" claude mcp add --scope user context7
#   (requires claude CLI on PATH; writes to .claude.json automatically).
# Fallback:     jq-merge entry into .claude.json (creates file if absent).
# Idempotent:   skips if "context7" key already present in .claude.json.
# ---------------------------------------------------------------------------
_write_context7_mcp_config() {
  local acct="$1" cfg_dir="$2"
  local claude_json="${cfg_dir}/.claude.json"

  mkdir -p "$cfg_dir"

  # Idempotency: already registered in .claude.json?
  if [[ -f "$claude_json" ]] && grep -q '"context7"' "$claude_json" 2>/dev/null; then
    check_pass "${acct}: context7 MCP already configured"
    return 0
  fi

  local context7_entry
  context7_entry='{"command":"npx","args":["-y","@upstash/context7-mcp"]}'

  # Primary path: use claude CLI with CLAUDE_CONFIG_DIR
  if command -v claude &>/dev/null; then
    CLAUDE_CONFIG_DIR="$cfg_dir" claude mcp add --scope user context7 -- npx -y @upstash/context7-mcp
    check_pass "${acct}: context7 MCP registered (claude mcp add)"
    return 0
  fi

  # Fallback: jq-merge into .claude.json
  if command -v jq &>/dev/null; then
    if [[ ! -f "$claude_json" ]]; then
      printf '{"mcpServers":{}}\n' > "$claude_json"
    fi
    local tmp
    tmp="$(mktemp)"
    jq --argjson entry "$context7_entry" \
       '.mcpServers.context7 = $entry' \
       "$claude_json" > "$tmp" && mv "$tmp" "$claude_json"
    check_pass "${acct}: context7 MCP config written (.claude.json)"
    return 0
  fi

  check_warn "${acct}: claude CLI and jq both absent — add context7 MCP server manually"
}

# ---------------------------------------------------------------------------
# install_context7 <account>
# Verifies npx is available and registers the per-account context7 MCP config
# in ~/.claude-{acct}/.claude.json. No binary install required — context7 runs
# via `npx -y @upstash/context7-mcp` at MCP startup. Idempotent.
# ---------------------------------------------------------------------------
install_context7() {
  local acct="$1"
  local cfg_dir="${HOME}/.claude-${acct}"

  if ! command -v npx &>/dev/null; then
    check_warn "npx not found — install Node.js to enable context7 MCP for ${acct}"
    return 0
  fi

  _write_context7_mcp_config "$acct" "$cfg_dir"
}
