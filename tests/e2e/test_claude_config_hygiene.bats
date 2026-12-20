#!/usr/bin/env bats
# test_claude_config_hygiene.bats
# Tests for:
#   1. _gentle_ai_scoped restore-step cleanup (no ~/.claude symlink left behind)
#   2. _patch_gentle_ai_claude_md idempotency
#   3. run_fix_claude — symlink case, real-dir backup case, absent case
#   4. Doctor checks: ancestor-traversal, missing RTK.md, missing minimalism block

bats_require_minimum_version 1.5.0

load "../helpers/setup.bash"

# ---------------------------------------------------------------------------
# Helper: run a code body in an isolated subprocess with WSK libs sourced.
# Captures combined stdout+stderr.
# ---------------------------------------------------------------------------
_run_iso() {
  local log_file="$1" env_prefix="$2" body="$3"
  bash -c "
    ${env_prefix}
    export PATH='${WSK_STUB_BIN}:/usr/bin:/bin'
    export WSK_STUB_LOG='${log_file}'
    export WSK_STUB_BIN='${WSK_STUB_BIN}'
    export HOME='${WSK_TEST_HOME}'
    export WSK_DIR='${WSK_DIR}'
    source '${WSK_DIR}/lib/log.sh'
    source '${WSK_DIR}/lib/ui.sh'
    source '${WSK_DIR}/lib/os.sh'
    source '${WSK_DIR}/lib/node.sh'
    source '${WSK_DIR}/lib/claude.sh'
    source '${WSK_DIR}/lib/frameworks.sh'
    ${body} || true
  " 2>&1
}

# Helper: run run_doctor in an isolated subprocess.
_run_doctor_iso() {
  local extra_setup="$1"
  bash -c "
    export WSK_STUB_LOG='$WSK_STUB_LOG'
    export WSK_TEST_HOME='$WSK_TEST_HOME'
    export WSK_DIR='$WSK_DIR'
    export HOME='$WSK_TEST_HOME'
    export PATH='$WSK_STUB_BIN:/usr/bin:/bin'

    source '${WSK_DIR}/lib/log.sh'
    source '${WSK_DIR}/lib/ui.sh'
    source '${WSK_DIR}/lib/os.sh'
    source '${WSK_DIR}/lib/accounts.sh'

    ${extra_setup}

    source '${WSK_DIR}/lib/doctor.sh'
    run_doctor 2>&1
  " 2>&1
}

setup() {
  cleanup_test_artifacts
  init_test_home
  source "${WSK_DIR}/lib/log.sh"
  unset -f brew 2>/dev/null || true
  unset -f gum  2>/dev/null || true
  source "${WSK_DIR}/lib/ui.sh"
  source "${WSK_DIR}/lib/os.sh"
  source "${WSK_DIR}/lib/node.sh"
  source "${WSK_DIR}/lib/claude.sh"
  source "${WSK_DIR}/lib/frameworks.sh"

  export WSK_OS=macos
  export WSK_PKG_MGR=brew
  WSK_ACCOUNTS=()
  export WSK_ACCOUNTS

  mkdir -p "${WSK_ACCOUNTS_DIR}"
}

teardown() {
  cleanup_test_artifacts
  cleanup_test_home
}

# ===========================================================================
# _gentle_ai_scoped: restore step must NOT leave ~/.claude as a symlink
# ===========================================================================

@test "_gentle_ai_scoped: pre-swap symlink is removed after run (no ancestor-traversal leftover)" {
  local log_file="$WSK_TEST_HOME/scope1.log"
  : > "$log_file"

  # Create a fake account dir and a pre-existing ~/.claude symlink pointing to it.
  mkdir -p "$WSK_TEST_HOME/.claude-work"
  ln -sfn "$WSK_TEST_HOME/.claude-work" "$WSK_TEST_HOME/.claude"

  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew" \
    "_gentle_ai_scoped '${WSK_TEST_HOME}/.claude-work' --version"

  # ~/.claude must NOT exist as symlink after the call
  [[ ! -L "$WSK_TEST_HOME/.claude" ]]
}

@test "_gentle_ai_scoped: ~/.claude absent before run — stays absent after run" {
  local log_file="$WSK_TEST_HOME/scope2.log"
  : > "$log_file"

  mkdir -p "$WSK_TEST_HOME/.claude-work"
  # Ensure ~/.claude does not exist
  rm -rf "$WSK_TEST_HOME/.claude"

  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew" \
    "_gentle_ai_scoped '${WSK_TEST_HOME}/.claude-work' --version"

  [[ ! -e "$WSK_TEST_HOME/.claude" ]]
  [[ ! -L "$WSK_TEST_HOME/.claude" ]]
}

@test "_gentle_ai_scoped: pre-swap real directory (non-WSK) is restored intact after run" {
  local log_file="$WSK_TEST_HOME/scope3.log"
  : > "$log_file"

  mkdir -p "$WSK_TEST_HOME/.claude-work"
  # A real non-WSK ~/.claude directory with a sentinel file
  mkdir -p "$WSK_TEST_HOME/.claude"
  echo "user-data" > "$WSK_TEST_HOME/.claude/sentinel.txt"

  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew" \
    "_gentle_ai_scoped '${WSK_TEST_HOME}/.claude-work' --version"

  # The real directory must be restored with its content
  [[ -f "$WSK_TEST_HOME/.claude/sentinel.txt" ]]
  grep -q "user-data" "$WSK_TEST_HOME/.claude/sentinel.txt"
}

# ===========================================================================
# _patch_gentle_ai_claude_md: idempotency
# ===========================================================================

@test "_patch_gentle_ai_claude_md: appends minimalism block when absent" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  echo "# base content" > "$cfg_dir/CLAUDE.md"

  _patch_gentle_ai_claude_md "$cfg_dir"

  grep -qF '<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN -->' "$cfg_dir/CLAUDE.md"
  grep -qF '<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:END -->' "$cfg_dir/CLAUDE.md"
}

@test "_patch_gentle_ai_claude_md: running twice produces exactly one minimalism block" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  echo "# base content" > "$cfg_dir/CLAUDE.md"

  _patch_gentle_ai_claude_md "$cfg_dir"
  _patch_gentle_ai_claude_md "$cfg_dir"

  local begin_count
  begin_count="$(grep -cF '<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN -->' "$cfg_dir/CLAUDE.md" || true)"
  [ "$begin_count" -eq 1 ]

  local end_count
  end_count="$(grep -cF '<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:END -->' "$cfg_dir/CLAUDE.md" || true)"
  [ "$end_count" -eq 1 ]
}

@test "_patch_gentle_ai_claude_md: replaces existing block content on second run" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  # Pre-seed with a stale minimalism block containing old text
  cat > "$cfg_dir/CLAUDE.md" <<'EOF'
# header
<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN -->
OLD STALE CONTENT
<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:END -->
EOF

  _patch_gentle_ai_claude_md "$cfg_dir"

  # Old text must be gone
  ! grep -q 'OLD STALE CONTENT' "$cfg_dir/CLAUDE.md"
  # Current content must be present
  grep -qF 'Sub-Agent Context Minimalism' "$cfg_dir/CLAUDE.md"
}

@test "_patch_gentle_ai_claude_md: appends @RTK.md when RTK.md present and import absent" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  echo "# base content" > "$cfg_dir/CLAUDE.md"
  echo "rtk content" > "$cfg_dir/RTK.md"

  _patch_gentle_ai_claude_md "$cfg_dir"

  grep -qF '@RTK.md' "$cfg_dir/CLAUDE.md"
}

@test "_patch_gentle_ai_claude_md: @RTK.md not duplicated on second run" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  echo "# base content" > "$cfg_dir/CLAUDE.md"
  echo "rtk content" > "$cfg_dir/RTK.md"

  _patch_gentle_ai_claude_md "$cfg_dir"
  _patch_gentle_ai_claude_md "$cfg_dir"

  local rtk_count
  rtk_count="$(grep -cF '@RTK.md' "$cfg_dir/CLAUDE.md" || true)"
  [ "$rtk_count" -eq 1 ]
}

@test "_patch_gentle_ai_claude_md: no @RTK.md appended when RTK.md missing from cfg_dir" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  echo "# base content" > "$cfg_dir/CLAUDE.md"
  # RTK.md intentionally absent

  _patch_gentle_ai_claude_md "$cfg_dir"

  ! grep -qF '@RTK.md' "$cfg_dir/CLAUDE.md"
}

@test "_patch_gentle_ai_claude_md: no-op when CLAUDE.md absent" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  mkdir -p "$cfg_dir"
  # No CLAUDE.md

  # Should not error
  _patch_gentle_ai_claude_md "$cfg_dir"
  [[ ! -f "$cfg_dir/CLAUDE.md" ]]
}

# ===========================================================================
# run_fix_claude
# ===========================================================================

@test "run_fix_claude: symlink case — removes ~/.claude symlink, prints what it pointed to" {
  local log_file="$WSK_TEST_HOME/fix1.log"
  : > "$log_file"
  seed_account "work" "Work" "Test" "t@t.com" "t" "$WSK_TEST_HOME/Work" "id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$WSK_TEST_HOME/.claude-work"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-work/CLAUDE.md"
  ln -sfn "$WSK_TEST_HOME/.claude-work" "$WSK_TEST_HOME/.claude"

  local output
  output="$(_run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work)" \
    "run_fix_claude")"

  # Symlink must be gone
  [[ ! -L "$WSK_TEST_HOME/.claude" ]]
  # Output must mention the removal
  echo "$output" | grep -qi "removed symlink\|\.claude"
}

@test "run_fix_claude: real-dir case — moves ~/.claude to timestamped backup" {
  local log_file="$WSK_TEST_HOME/fix2.log"
  : > "$log_file"
  seed_account "work" "Work" "Test" "t@t.com" "t" "$WSK_TEST_HOME/Work" "id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$WSK_TEST_HOME/.claude-work"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-work/CLAUDE.md"
  # Real directory (not a symlink)
  mkdir -p "$WSK_TEST_HOME/.claude"
  echo "old-data" > "$WSK_TEST_HOME/.claude/old.txt"

  local output
  output="$(_run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work)" \
    "run_fix_claude")"

  # Real dir must be gone from its original location (strict: path must not exist at all)
  [[ ! -d "$WSK_TEST_HOME/.claude" ]]
  # A backup directory must exist and contain the original file
  local backup_dir
  backup_dir="$(find "$WSK_TEST_HOME" -maxdepth 1 -name '.claude.wsk-backup-*' -type d | head -1)"
  [[ -n "$backup_dir" ]]
  [[ -f "$backup_dir/old.txt" ]]
  # A backup must exist
  local backup_count
  backup_count="$(find "$WSK_TEST_HOME" -maxdepth 1 -name '.claude.wsk-backup-*' -type d | wc -l | tr -d ' ')"
  [ "$backup_count" -ge 1 ]
  # Output must mention the backup path
  echo "$output" | grep -qi "wsk-backup\|moved"
}

@test "run_fix_claude: absent case — reports already clean" {
  local log_file="$WSK_TEST_HOME/fix3.log"
  : > "$log_file"
  seed_account "work" "Work" "Test" "t@t.com" "t" "$WSK_TEST_HOME/Work" "id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$WSK_TEST_HOME/.claude-work"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-work/CLAUDE.md"
  # ~/.claude intentionally absent

  local output
  output="$(_run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work)" \
    "run_fix_claude")"

  echo "$output" | grep -qi "already absent\|nothing to do\|already clean"
}

@test "run_fix_claude: idempotent — second run is safe when ~/.claude already absent" {
  local log_file="$WSK_TEST_HOME/fix4.log"
  : > "$log_file"
  seed_account "work" "Work" "Test" "t@t.com" "t" "$WSK_TEST_HOME/Work" "id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$WSK_TEST_HOME/.claude-work"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-work/CLAUDE.md"

  # First run (nothing to remove)
  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work)" \
    "run_fix_claude" >/dev/null

  # Second run must also exit cleanly
  local rc=0
  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work)" \
    "run_fix_claude" >/dev/null || rc=$?

  [ "$rc" -eq 0 ]
}

@test "run_fix_claude: copies RTK.md from one account dir to another that lacks it" {
  local log_file="$WSK_TEST_HOME/fix5.log"
  : > "$log_file"
  seed_account "work" "Work" "Test" "t@t.com" "t" "$WSK_TEST_HOME/Work" "id_work"
  seed_account "personal" "Personal" "Test" "t@p.com" "tp" "$WSK_TEST_HOME/Personal" "id_personal"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/personal.env"

  mkdir -p "$WSK_TEST_HOME/.claude-work"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-work/CLAUDE.md"
  echo "rtk content" > "$WSK_TEST_HOME/.claude-work/RTK.md"

  mkdir -p "$WSK_TEST_HOME/.claude-personal"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-personal/CLAUDE.md"
  # personal has no RTK.md initially

  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work personal)" \
    "run_fix_claude" >/dev/null

  [[ -f "$WSK_TEST_HOME/.claude-personal/RTK.md" ]]
}

@test "run_fix_claude: patches CLAUDE.md with minimalism block for each gentle-ai account" {
  local log_file="$WSK_TEST_HOME/fix6.log"
  : > "$log_file"
  seed_account "work" "Work" "Test" "t@t.com" "t" "$WSK_TEST_HOME/Work" "id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$WSK_TEST_HOME/.claude-work"
  echo "# CLAUDE" > "$WSK_TEST_HOME/.claude-work/CLAUDE.md"

  _run_iso "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_ACCOUNTS=(work)" \
    "run_fix_claude" >/dev/null

  grep -qF '<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN -->' "$WSK_TEST_HOME/.claude-work/CLAUDE.md"
}

# ===========================================================================
# Doctor: ancestor-traversal check
# ===========================================================================

@test "Doctor: check_fail when ~/.claude exists alongside ~/.claude-{acct}" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  mkdir -p "$HOME/.claude-work"
  # Simulate the leftover symlink situation
  ln -sfn "$HOME/.claude-work" "$HOME/.claude"

  local out
  out=$(_run_doctor_iso "
    load_accounts() { WSK_ACCOUNTS=(work); export WSK_ACCOUNTS; }
    ui_section()  { true; }
    ui_subhead()  { printf '\n%s\n' \"\$1\"; }
    gh()          { return 1; }
    export WSK_OS=macos WSK_PKG_MGR=brew
  ")

  echo "$out" | grep -qi "ancestor-traversal\|double-load\|wsk fix-claude"
}

@test "Doctor: check_pass for claude config hygiene when ~/.claude absent" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  mkdir -p "$HOME/.claude-work"
  # No ~/.claude

  local out
  out=$(_run_doctor_iso "
    load_accounts() { WSK_ACCOUNTS=(work); export WSK_ACCOUNTS; }
    ui_section()  { true; }
    ui_subhead()  { printf '\n%s\n' \"\$1\"; }
    gh()          { return 1; }
    export WSK_OS=macos WSK_PKG_MGR=brew
  ")

  echo "$out" | grep -qi "ancestor-traversal risk\|no ancestor"
}

# Settings.json as Orca's agent view writes it into ~/.claude: hooks only, every
# command running ~/.orca/agent-hooks/claude-hook.sh.
_write_orca_hook_settings() {
  mkdir -p "$1"
  cat > "$1/settings.json" <<'JSON'
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/bin/sh \"${HOME-}/.orca/agent-hooks/claude-hook.sh\""}]}],
 "PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"export X=1; /bin/sh \"${HOME-}/.orca/agent-hooks/claude-hook.sh\""}]}]}}
JSON
}

_doctor_hygiene_out() {
  _run_doctor_iso "
    load_accounts() { WSK_ACCOUNTS=(work); export WSK_ACCOUNTS; }
    ui_section()  { true; }
    ui_subhead()  { printf '\n%s\n' \"\$1\"; }
    gh()          { return 1; }
    export WSK_OS=macos WSK_PKG_MGR=brew
  "
}

@test "Doctor: ~/.claude with only Orca hooks is residue; any other setting is real config" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  mkdir -p "$HOME/.claude-work"
  _write_orca_hook_settings "$HOME/.claude"

  local out
  out=$(_doctor_hygiene_out)
  echo "$out" | grep -q "holds only residue"
  [[ "$out" != *"exists alongside"* ]]

  # A setting the user wrote turns it into real config: never called residue.
  jq '. + {model: "opus"}' "$HOME/.claude/settings.json" > "$HOME/s.json"
  mv "$HOME/s.json" "$HOME/.claude/settings.json"
  out=$(_doctor_hygiene_out)
  echo "$out" | grep -q "exists alongside"
  [[ "$out" != *"holds only residue"* ]]
}

@test "Doctor: warns when ~/.claude.json shows a launch without CLAUDE_CONFIG_DIR" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  mkdir -p "$HOME/.claude-work"

  local out
  out=$(_doctor_hygiene_out)
  [[ "$out" != *"~/.claude.json exists"* ]]

  echo '{}' > "$HOME/.claude.json"
  out=$(_doctor_hygiene_out)
  echo "$out" | grep -q "~/.claude.json exists"
}

# ===========================================================================
# claude wrapper: _wsk_autoheal_dot_claude (templates/zshrc.sh)
# ===========================================================================

# Runs the autoheal helpers exactly as rendered into ~/.zshrc, under zsh.
_run_autoheal() {
  local fns
  fns=$(awk '/^function _wsk_autoheal_dot_claude\(\)|^function _wsk_dot_claude_has_user_config\(\)/,/^}/' \
    "${WSK_DIR}/templates/zshrc.sh")
  HOME="$WSK_TEST_HOME" PATH="/usr/bin:/bin" zsh -f -c "${fns}
_wsk_autoheal_dot_claude" 2>&1
}

@test "autoheal: moves Orca-only ~/.claude aside, keeps one with user config" {
  command -v zsh >/dev/null || skip "zsh not installed"
  _write_orca_hook_settings "$WSK_TEST_HOME/.claude"
  mkdir -p "$WSK_TEST_HOME/.claude/backups"

  _run_autoheal
  [[ ! -e "$WSK_TEST_HOME/.claude" ]]
  [[ -f "$WSK_TEST_HOME/.claude.autoheal-bak/settings.json" ]]

  # User-written CLAUDE.md beside the same hooks: warn and leave it in place.
  _write_orca_hook_settings "$WSK_TEST_HOME/.claude"
  echo "# mine" > "$WSK_TEST_HOME/.claude/CLAUDE.md"
  local out
  out=$(_run_autoheal)
  [[ -f "$WSK_TEST_HOME/.claude/CLAUDE.md" ]]
  echo "$out" | grep -q "holds real config"
}

# ===========================================================================
# Doctor: RTK.md reference without file
# ===========================================================================

@test "Doctor: check_warn when CLAUDE.md references @RTK.md but RTK.md absent" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$HOME/.claude-work"
  printf '# CLAUDE\n@RTK.md\n' > "$HOME/.claude-work/CLAUDE.md"
  # RTK.md intentionally absent

  local out
  out=$(_run_doctor_iso "
    load_accounts() { WSK_ACCOUNTS=(work); export WSK_ACCOUNTS; }
    ui_section()  { true; }
    ui_subhead()  { printf '\n%s\n' \"\$1\"; }
    gh()          { return 1; }
    export WSK_OS=macos WSK_PKG_MGR=brew
  ")

  echo "$out" | grep -qi "RTK.md.*missing\|missing.*RTK.md"
}

# ===========================================================================
# Doctor: minimalism block markers missing
# ===========================================================================

@test "Doctor: check_warn when CLAUDE.md missing minimalism block markers" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$HOME/.claude-work"
  # CLAUDE.md without the minimalism markers
  echo "# CLAUDE" > "$HOME/.claude-work/CLAUDE.md"

  local out
  out=$(_run_doctor_iso "
    load_accounts() { WSK_ACCOUNTS=(work); export WSK_ACCOUNTS; }
    ui_section()  { true; }
    ui_subhead()  { printf '\n%s\n' \"\$1\"; }
    gh()          { return 1; }
    export WSK_OS=macos WSK_PKG_MGR=brew
  ")

  echo "$out" | grep -qi "minimalism block\|wsk fix-claude"
}

@test "Doctor: no minimalism-block warn when block present in CLAUDE.md" {
  seed_account "work" "Work" "Jane" "j@w.com" "jane" "$HOME/projects" "id_work"
  mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/id_work"
  echo "AI_FRAMEWORK=gentle-ai" >> "${WSK_ACCOUNTS_DIR}/work.env"
  mkdir -p "$HOME/.claude-work"
  cat > "$HOME/.claude-work/CLAUDE.md" <<'EOF'
# CLAUDE
<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN -->
## Sub-Agent Context Minimalism (MANDATORY)
content here
<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:END -->
EOF

  local out
  out=$(_run_doctor_iso "
    load_accounts() { WSK_ACCOUNTS=(work); export WSK_ACCOUNTS; }
    ui_section()  { true; }
    ui_subhead()  { printf '\n%s\n' \"\$1\"; }
    gh()          { return 1; }
    export WSK_OS=macos WSK_PKG_MGR=brew
  ")

  # No minimalism warning should be present
  ! echo "$out" | grep -qi "minimalism block.*missing\|missing.*minimalism"
}

# ---------------------------------------------------------------------------
# Multi-account guide block — upserted alongside the minimalism block
# ---------------------------------------------------------------------------
@test "claude_md patch: multi-account guide block added and idempotent" {
  local cfg_dir="${WSK_TEST_HOME}/.claude-test"
  mkdir -p "$cfg_dir"
  printf '# CLAUDE.md\n\nexisting content\n' > "${cfg_dir}/CLAUDE.md"

  _patch_gentle_ai_claude_md "$cfg_dir"
  _patch_gentle_ai_claude_md "$cfg_dir"

  run grep -c 'WSK:MULTI-ACCOUNT-GUIDE:BEGIN' "${cfg_dir}/CLAUDE.md"
  [ "$output" = "1" ]
  run grep -c 'WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN' "${cfg_dir}/CLAUDE.md"
  [ "$output" = "1" ]
  run grep -c 'Multi-Account Machine Guide' "${cfg_dir}/CLAUDE.md"
  [ "$output" = "1" ]
  run grep -c 'existing content' "${cfg_dir}/CLAUDE.md"
  [ "$output" = "1" ]
}

@test "claude_md patch: strips duplicated gentle-ai engram-protocol section" {
  local cfg_dir="${WSK_TEST_HOME}/.claude-test2"
  mkdir -p "$cfg_dir"
  cat > "${cfg_dir}/CLAUDE.md" <<'MDEOF'
# CLAUDE.md
keep this
<!-- gentle-ai:engram-protocol -->
engram body that the plugin already injects
<!-- /gentle-ai:engram-protocol -->
also keep this
MDEOF

  _patch_gentle_ai_claude_md "$cfg_dir"
  _patch_gentle_ai_claude_md "$cfg_dir"

  run grep -c 'engram-protocol' "${cfg_dir}/CLAUDE.md"
  [ "$output" = "0" ]
  run grep -c 'keep this' "${cfg_dir}/CLAUDE.md"
  [ "$output" = "2" ]
}

# ---------------------------------------------------------------------------
# gentle-ai prompt text — shouted and over-steering lines rewritten after sync
# Fixtures are verbatim gentle-ai 3.7 output (tests/fixtures/gentle-ai), patched
# once by the old WSK blocks.
# ---------------------------------------------------------------------------
@test "claude_md patch: rewrites gentle-ai prompt text in CLAUDE.md, output style and agents" {
  local cfg_dir="${WSK_TEST_HOME}/.claude-prompt"
  mkdir -p "$cfg_dir"
  cp -R "${BATS_TEST_DIRNAME}/../fixtures/gentle-ai/." "$cfg_dir/"

  _patch_gentle_ai_claude_md "$cfg_dir"

  local md="${cfg_dir}/CLAUDE.md"
  # Shouted headings and "discipline failure" framing are gone.
  run grep -cE 'MANDATORY|discipline failure|routing defect|NEVER run git' "$md"
  [ "$output" = "0" ]
  # Mandatory delegation triggers become the subagent guidance with the cap of 5.
  run grep -c 'Mandatory Delegation Triggers' "$md"
  [ "$output" = "0" ]
  grep -qF '### Delegating to subagents' "$md"
  grep -qF 'never more than 5 at a time' "$md"
  # The rule that contradicted the short-answer contract is removed; the contract stays.
  run grep -c 'Always propose alternatives' "$md"
  [ "$output" = "0" ]
  grep -qF 'Do not present option menus' "$md"
  # No reference to the removed triggers is left behind.
  run grep -ciE 'delegation triggers|these triggers' "$md"
  [ "$output" = "0" ]
  # Safety sections stay; the sudo rule keeps its meaning and gains its reason.
  grep -qF '## Remote operation authorization' "$md"
  grep -qF "Don't run git with sudo" "$md"

  local style="${cfg_dir}/output-styles/gentleman.md"
  run grep -cE 'CRITICAL|STOP IMMEDIATELY|re-verify' "$style"
  [ "$output" = "0" ]
  grep -qF 'end your reply there and wait for the answer' "$style"

  run grep -c 're-verify' "${cfg_dir}/agents/sdd-apply.md" "${cfg_dir}/agents/jd-judge-a.md"
  [ "$(echo "$output" | grep -c ':0$')" = "2" ]
  grep -qF '## Artifact Language Contract' "${cfg_dir}/agents/sdd-apply.md"
  grep -qF -- '- Be adversarial: assume the code has bugs' "${cfg_dir}/agents/jd-judge-a.md"
}

@test "claude_md patch: prompt text rewrite is idempotent" {
  local cfg_dir="${WSK_TEST_HOME}/.claude-prompt-twice"
  mkdir -p "$cfg_dir"
  cp -R "${BATS_TEST_DIRNAME}/../fixtures/gentle-ai/." "$cfg_dir/"

  _patch_gentle_ai_claude_md "$cfg_dir"
  local first
  first="$(cat "${cfg_dir}/CLAUDE.md" "${cfg_dir}/output-styles/gentleman.md" "${cfg_dir}"/agents/*.md)"

  _patch_gentle_ai_claude_md "$cfg_dir"
  local second
  second="$(cat "${cfg_dir}/CLAUDE.md" "${cfg_dir}/output-styles/gentleman.md" "${cfg_dir}"/agents/*.md)"

  [[ "$first" == "$second" ]]
}

@test "claude_md patch: warns when gentle-ai wording changed instead of half-rewriting" {
  local cfg_dir="${WSK_TEST_HOME}/.claude-drift"
  mkdir -p "$cfg_dir"
  printf '<!-- gentle-ai:persona -->\n## Contextual Skill Loading (REQUIRED)\n\nnew upstream wording\n' > "${cfg_dir}/CLAUDE.md"

  run _patch_gentle_ai_prompt_text "$cfg_dir"

  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'gentle-ai wording changed'
  grep -qF '## Contextual Skill Loading (REQUIRED)' "${cfg_dir}/CLAUDE.md"
}
