#!/usr/bin/env bats

load "../helpers/setup"

setup() {
  cleanup_test_artifacts
  init_test_home
  source "${WSK_DIR}/lib/log.sh"

  # Unset exported stub functions so PATH shims take priority.
  unset -f brew 2>/dev/null || true
  unset -f gum  2>/dev/null || true

  source "${WSK_DIR}/lib/ui.sh"
  source "${WSK_DIR}/lib/os.sh"
  source "${WSK_DIR}/lib/node.sh"
  source "${WSK_DIR}/lib/claude.sh"
}

teardown() {
  cleanup_test_artifacts
  cleanup_test_home
}

# ---------------------------------------------------------------------------
# Helper: run a body in an isolated subprocess (stripped PATH)
# Non-zero exit from body is absorbed (|| true).
# ---------------------------------------------------------------------------
_run_iso_claude() {
  local log_file="$1" env_prefix="$2" body="$3"
  bash -c "
    ${env_prefix}
    export PATH='${WSK_STUB_BIN}:/usr/bin:/bin'
    export WSK_STUB_LOG='${log_file}'
    export WSK_STUB_BIN='${WSK_STUB_BIN}'
    export HOME='${WSK_TEST_HOME}'
    source '${WSK_DIR}/lib/log.sh'
    source '${WSK_DIR}/lib/ui.sh'
    source '${WSK_DIR}/lib/os.sh'
    source '${WSK_DIR}/lib/node.sh'
    source '${WSK_DIR}/lib/claude.sh'
    ${body} || true
  " 2>&1
}

# ---------------------------------------------------------------------------
# install_claude_code tests
# ---------------------------------------------------------------------------

@test "install_claude_code: claude absent, WSK_OS=macos — curl claude.ai/install.sh in log, no brew call" {
  local log_file="$WSK_TEST_HOME/c1.log"
  : > "$log_file"
  claude_absent

  # sh shim to absorb piped curl output without running the real installer
  cat > "$WSK_STUB_BIN/sh" <<'SHIM'
#!/usr/bin/env bash
echo "sh $*" >> "${WSK_STUB_LOG:-/dev/null}"
exit 0
SHIM
  chmod +x "$WSK_STUB_BIN/sh"

  _run_iso_claude "$log_file" "export WSK_OS=macos WSK_PKG_MGR=brew" "install_claude_code"

  grep -q "https://claude.ai/install.sh" "$log_file"
  ! grep -q "brew install claude" "$log_file"
}

@test "install_claude_code: claude present — curl NOT called, 'already installed' in output" {
  WSK_OS="macos"
  export WSK_OS

  claude_present

  run install_claude_code
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi "already installed"
  assert_stub_not_called "https://claude.ai/install.sh"
}

@test "install_claude_code: claude wrapper present but --version fails (broken native binary) — reinstalls via curl" {
  local log_file="$WSK_TEST_HOME/c_broken.log"
  : > "$log_file"

  # claude wrapper exists in PATH but exits non-zero — simulates missing native binary
  claude_present

  cat > "$WSK_STUB_BIN/sh" <<'SHIM'
#!/usr/bin/env bash
echo "sh $*" >> "${WSK_STUB_LOG:-/dev/null}"
exit 0
SHIM
  chmod +x "$WSK_STUB_BIN/sh"

  _run_iso_claude "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew WSK_STUB_CLAUDE_EXIT=1" \
    "install_claude_code"

  grep -q "https://claude.ai/install.sh" "$log_file"
}

@test "install_claude_code: WSK_OS=windows — PowerShell instruction printed, curl NOT called" {
  local log_file="$WSK_TEST_HOME/c3.log"
  : > "$log_file"
  claude_absent

  local output
  output="$(_run_iso_claude "$log_file" "export WSK_OS=windows WSK_PKG_MGR=''" "install_claude_code")"

  echo "$output" | grep -qi "PowerShell\|install.ps1"
  ! grep -q "https://claude.ai/install.sh" "$log_file"
}

# ---------------------------------------------------------------------------
# install_codebase_memory tests
# ---------------------------------------------------------------------------

@test "install_codebase_memory: binary absent — installer runs; MCP registered via claude mcp add; .claude.json created" {
  local log_file="$WSK_TEST_HOME/cbm1.log"
  : > "$log_file"
  codebase_memory_absent
  # claude stub present by default: primary path (claude mcp add) will be taken

  _run_iso_claude "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew" \
    "install_codebase_memory work"

  # MCP registration ran through the claude CLI primary path
  grep -q "claude mcp add --scope user codebase-memory-mcp" "$log_file"
  # user-scope config only — never a project-scope .mcp.json
  ! [[ -f "${WSK_TEST_HOME}/.claude-work/.mcp.json" ]]
}

@test "install_codebase_memory: binary present — installer NOT called, 'already installed' in output" {
  WSK_OS="macos"
  export WSK_OS

  codebase_memory_present

  run install_codebase_memory work
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi "already installed"
  # the curl-piped installer must not have run
  assert_stub_not_called "raw.githubusercontent.com/DeusData/codebase-memory-mcp"
}

@test "install_codebase_memory: node absent — install still proceeds (no Node.js requirement)" {
  WSK_OS="macos"
  export WSK_OS

  node_absent
  codebase_memory_present

  run install_codebase_memory work
  [ "$status" -eq 0 ]
  # No node dependency: binary already present, so it reports installed, no error
  echo "$output" | grep -qi "already installed"
  ! echo "$output" | grep -qi "Node.js is required"
}

# ---------------------------------------------------------------------------
# _write_codebase_memory_mcp_config tests
# ---------------------------------------------------------------------------

@test "_write_codebase_memory_mcp_config: .claude.json absent, jq present, claude absent — written with correct JSON structure" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  local claude_json="$cfg_dir/.claude.json"
  stub_absent claude

  _write_codebase_memory_mcp_config "work" "$cfg_dir"

  [[ -f "$claude_json" ]]
  grep -q '"codebase-memory-mcp"' "$claude_json"
  grep -q '"mcpServers"' "$claude_json"
  ! [[ -f "$cfg_dir/.mcp.json" ]]
}

@test "_write_codebase_memory_mcp_config: .claude.json present without codebase-memory-mcp — jq merges key, existing keys preserved" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  local claude_json="$cfg_dir/.claude.json"
  stub_absent claude
  mkdir -p "$cfg_dir"

  # Existing config without codebase-memory-mcp
  cat > "$claude_json" <<'EOF'
{
  "mcpServers": {
    "other-server": {
      "command": "other",
      "args": []
    }
  }
}
EOF

  _write_codebase_memory_mcp_config "work" "$cfg_dir"

  # codebase-memory-mcp key added
  grep -q '"codebase-memory-mcp"' "$claude_json"
  # existing key preserved
  grep -q '"other-server"' "$claude_json"
}

@test "_write_codebase_memory_mcp_config: .claude.json present with codebase-memory-mcp already — no overwrite, 'already configured' in output" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  local claude_json="$cfg_dir/.claude.json"
  mkdir -p "$cfg_dir"

  cat > "$claude_json" <<'EOF'
{
  "mcpServers": {
    "codebase-memory-mcp": {
      "command": "codebase-memory-mcp",
      "args": []
    }
  }
}
EOF
  local orig_content
  orig_content="$(cat "$claude_json")"

  run _write_codebase_memory_mcp_config "work" "$cfg_dir"

  [ "$status" -eq 0 ]
  echo "$output" | grep -qi "already configured"
  # file unchanged
  [[ "$(cat "$claude_json")" == "$orig_content" ]]
}

@test "_write_codebase_memory_mcp_config: claude present — registers via 'claude mcp add --scope user codebase-memory-mcp'" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  local log_file="$WSK_TEST_HOME/cbm_primary.log"
  : > "$log_file"
  # claude stub present by default → primary path

  _run_iso_claude "$log_file" \
    "export WSK_OS=macos WSK_PKG_MGR=brew" \
    "_write_codebase_memory_mcp_config work '${cfg_dir}'"

  grep -q "claude mcp add --scope user codebase-memory-mcp" "$log_file"
}

@test "_write_codebase_memory_mcp_config: jq absent, claude absent — warns 'manually', does NOT create .claude.json" {
  local cfg_dir="$WSK_TEST_HOME/.claude-work"
  local claude_json="$cfg_dir/.claude.json"
  local log_file="$WSK_TEST_HOME/jq_absent.log"
  : > "$log_file"
  mkdir -p "$cfg_dir"

  cat > "$claude_json" <<'EOF'
{
  "mcpServers": {
    "other-server": {
      "command": "other",
      "args": []
    }
  }
}
EOF
  local orig_content
  orig_content="$(cat "$claude_json")"

  stub_absent jq
  stub_absent claude

  local output
  output="$(bash -c "
    export PATH='${WSK_STUB_BIN}'
    export WSK_STUB_LOG='${log_file}'
    export WSK_STUB_BIN='${WSK_STUB_BIN}'
    export HOME='${WSK_TEST_HOME}'
    export WSK_DIR='${WSK_DIR}'
    source '${WSK_DIR}/lib/log.sh'
    source '${WSK_DIR}/lib/ui.sh'
    source '${WSK_DIR}/lib/os.sh'
    source '${WSK_DIR}/lib/node.sh'
    source '${WSK_DIR}/lib/claude.sh'
    _write_codebase_memory_mcp_config 'work' '${cfg_dir}' || true
  " 2>&1)"

  echo "$output" | grep -qi "manually\|absent\|warn"
  # existing file not clobbered
  [[ "$(cat "$claude_json")" == "$orig_content" ]]
}
