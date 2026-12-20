#!/usr/bin/env bash
set -euo pipefail

# frameworks.sh — Per-account AI framework selection, curated skills install, and shared loop driver.
# Depends on: lib/log.sh, lib/ui.sh, lib/os.sh, lib/node.sh, lib/claude.sh, lib/accounts.sh.

# Guard against double-source.
if declare -f install_ai_framework > /dev/null 2>&1; then
  return 0
fi

# Pinned skills source repo (LOCKED URL — do not change without tasks review).
WSK_SKILLS_REPO="${WSK_SKILLS_REPO:-https://github.com/Gentleman-Programming/gentle-ai}"

# ---------------------------------------------------------------------------
# _persist_account_kv <env_file> <key> <value>
# Idempotent upsert: if key exists, replace its line via sd; else append.
# Uses sd (base package) to avoid sed -i portability issues across macOS/Linux.
# ---------------------------------------------------------------------------
_persist_account_kv() {
  local file="$1" key="$2" val="$3"
  if grep -q "^${key}=" "$file" 2>/dev/null; then
    if command -v sd >/dev/null 2>&1; then
      sd "^${key}=.*" "${key}=${val}" "$file"
    else
      # Fallback: POSIX awk in-place rewrite when sd is absent.
      local tmp
      tmp="$(mktemp)"
      awk -v k="$key" -v v="$val" '
        $0 ~ ("^"k"=") { print k"="v; next }
        { print }
      ' "$file" > "$tmp" && mv "$tmp" "$file"
    fi
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
}

# ---------------------------------------------------------------------------
# _fetch_skill <name> <dest>
# Shallow-clones WSK_SKILLS_REPO to a tmpdir, copies skills/<name>/ to dest.
# Idempotent: if dest already exists, returns immediately without cloning.
# Warns (check_warn) on failure; never crashes the caller.
# ---------------------------------------------------------------------------
_fetch_skill() {
  local name="$1" dest="$2"

  if [[ -d "$dest" ]]; then
    check_pass "${name} skill already present"
    return 0
  fi

  local tmp
  tmp="$(mktemp -d)"

  if git clone --depth 1 "$WSK_SKILLS_REPO" "$tmp" &>/dev/null \
     && [[ -d "$tmp/skills/$name" ]]; then
    mkdir -p "$dest"
    cp -R "$tmp/skills/$name/." "$dest/"
    check_pass "${name} skill installed"
  else
    check_warn "${name}: skill source unavailable (set WSK_SKILLS_REPO)"
  fi

  rm -rf "$tmp"
}

# ---------------------------------------------------------------------------
# install_curated_skills <account> <framework>
# Installs the 6 curated skills into ~/.claude-{acct}/skills/{name}/.
# For gentle-ai accounts: skips (gentle-ai bundles equivalent skills).
# For all others: loops 6 skills, calls _fetch_skill per skill.
# ---------------------------------------------------------------------------
install_curated_skills() {
  local acct="$1" framework="$2"
  local skills_dir="${HOME}/.claude-${acct}/skills"

  if [[ "$framework" == "gentle-ai" ]]; then
    check_pass "${acct}: skills bundled by gentle-ai"
    return 0
  fi

  mkdir -p "$skills_dir"

  local name
  for name in branch-pr chained-pr work-unit-commits comment-writer issue-creation judgment-day; do
    _fetch_skill "$name" "$skills_dir/$name"
  done
}

# ---------------------------------------------------------------------------
# _patch_gentle_ai_commands <cfg_dir>
# Fixes shell patterns in gentle-ai generated command files that Claude Code
# rejects at permission-check time (e.g. `basename "$(pwd)"` uses $() which
# can't be statically analyzed). Safe to run on every install/sync.
# ---------------------------------------------------------------------------
_patch_gentle_ai_commands() {
  local cfg_dir="$1"
  local commands_dir="${cfg_dir}/commands"
  [[ -d "$commands_dir" ]] || return 0
  # Derive the per-account dir name from cfg_dir (e.g. ~/.claude-work → .claude-work)
  local cfg_dir_name="${cfg_dir##*/}"
  local f
  for f in "$commands_dir"/*.md; do
    [[ -f "$f" ]] || continue
    # shellcheck disable=SC2016  # single quotes intentional: matching literal $() in file content
    # NOTE: keep the pattern BSD-sed compatible — `\|` alternation is GNU-only
    # and silently never matches on macOS, turning this patch into a no-op.
    # Guard with grep before sed so files without matches are not rewritten
    # (avoids needless mtime updates on every sync invocation).
    if grep -q 'basename.*pwd' "$f" 2>/dev/null; then
      sed -i '' '/basename.*pwd/d' "$f" 2>/dev/null || true
    fi
    # Rewrite hardcoded ~/.claude/skills/ to the per-account skills path.
    # Guard with grep so files without the pattern are not touched.
    # Delimiter | avoids conflicts with path separators.
    # NOTE: `\|` alternation in sed is GNU-only and silently no-ops on macOS BSD sed.
    # We use a single literal pattern here — no alternation needed.
    # shellcheck disable=SC2088  # intentional: matching the literal tilde string in file content
    if grep -q '~/.claude/skills' "$f" 2>/dev/null; then
      sed -i '' "s|~/.claude/skills|~/${cfg_dir_name}/skills|g" "$f" 2>/dev/null || true
    fi
  done
}

# ---------------------------------------------------------------------------
# _patch_gentle_ai_claude_md <cfg_dir>
# Idempotently ensures two things in <cfg_dir>/CLAUDE.md after a gentle-ai
# install or sync:
#   1. A marker-guarded Sub-Agent Context Minimalism block is present (replaces
#      any existing block between the markers; appends if absent).
#   2. An @RTK.md import line appears at the end of the file (only when RTK.md
#      exists in the same cfg_dir; the line is added once, not duplicated).
# Safe to call multiple times — both operations are idempotent.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# _upsert_marker_block <md_file> <begin_marker> <end_marker> <block>
# Idempotently replaces the region between markers (inclusive) with <block>,
# or appends <block> when the markers are absent. <block> must start with
# begin_marker and end with end_marker.
# ---------------------------------------------------------------------------
_upsert_marker_block() {
  local md_file="$1" begin_marker="$2" end_marker="$3" block="$4"

  if grep -qF "$begin_marker" "$md_file" 2>/dev/null; then
    # Block already present — replace the entire region between markers (inclusive).
    if command -v python3 >/dev/null 2>&1; then
      # Use a Python one-liner for reliable multi-line replacement.
      python3 - "$md_file" "$begin_marker" "$end_marker" "$block" <<'PYEOF'
import sys, re
path, begin, end, replacement = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(path, 'r') as f:
    content = f.read()
pattern = re.escape(begin) + r'.*?' + re.escape(end)
new_content = re.sub(pattern, lambda m: replacement, content, flags=re.DOTALL)
with open(path, 'w') as f:
    f.write(new_content)
PYEOF
    else
      # Fallback: awk strip-and-reappend when python3 is absent.
      local tmp
      tmp="$(mktemp)"
      awk -v b="$begin_marker" -v e="$end_marker" '
        $0==b {skip=1; next}
        $0==e {skip=0; next}
        !skip {print}
      ' "$md_file" > "$tmp"
      printf '%s\n' "$block" >> "$tmp"
      mv "$tmp" "$md_file"
    fi
  else
    # Block absent — append it with a preceding blank line for readability.
    printf '\n%s\n' "$block" >> "$md_file"
  fi
}

# ---------------------------------------------------------------------------
# _patch_gentle_ai_prompt_text <cfg_dir>
# Rewrites gentle-ai prompt text that current Claude models over-apply:
# shouted headings (MANDATORY, CRITICAL), "discipline failure" framing,
# mandatory delegation triggers, a rule that contradicts the short-answer
# contract, and a re-verify ritual repeated in every agent. gentle-ai
# regenerates these files on every sync, so WSK re-applies the edits after it.
# Each edit is an exact-string replacement: when gentle-ai changes its wording
# the edit is skipped with a warning (no partial rewrite), files are replaced
# atomically, and a second run is a no-op.
# Files: CLAUDE.md, output-styles/*.md, agents/*.md under <cfg_dir>.
# Requires python3; skipped with a warning without it.
# ---------------------------------------------------------------------------
_patch_gentle_ai_prompt_text() {
  local cfg_dir="$1"
  if ! command -v python3 >/dev/null 2>&1; then
    log_warn "python3 not found — gentle-ai prompt text left unpatched in ${cfg_dir}"
    return 0
  fi

  local _report
  _report="$(python3 - "$cfg_dir" 2>&1 <<'PYEOF'
import glob, os, sys

cfg_dir = sys.argv[1]

CLAUDE_MD = [
    ("- Always propose alternatives with tradeoffs when relevant.\n", ""),
    ("## Contextual Skill Loading (MANDATORY)", "## Contextual Skill Loading"),
    ("**Self-check BEFORE every response**: does this request match any skill in "
     "`<available_skills>`? If yes, invoke it via the built-in `Skill` tool BEFORE "
     "generating your reply. This is a blocking requirement, not optional context. "
     "Skipping it is a discipline failure.",
     "When a request matches a skill in `<available_skills>`, invoke it with the "
     "`Skill` tool before replying."),
    ("### ODD protocol (MANDATORY, in this order, on every request)",
     "### ODD protocol (in this order)"),
    ("Route each task through the smallest useful topology below, honoring its "
     "mandatory delegation triggers, with the configured TDD mode",
     "Route each task through the smallest useful topology below, with the "
     "configured TDD mode"),
    ("- These triggers never select SDD and never create SDD artifacts; they only "
     "choose between direct inline and delegated direct inside the organic flow.",
     "- Delegation never selects SDD and never creates SDD artifacts; it only "
     "chooses between direct inline and delegated direct inside the organic flow."),
    ("""### Mandatory Delegation Triggers

These triggers are mandatory, not advisory. When one fires, stop and delegate through the runtime's subagent mechanism before continuing; executing past a fired trigger inline is a routing defect even if the work succeeds. Delegation keeps the parent context thin enough to orchestrate; it does not slow the work down.

- **Mapping trigger:** when understanding the work requires 4 or more files, delegate one narrow exploration or mapping task before deciding or writing anything.
- **Writer trigger:** when implementation touches 2 or more non-trivial files, delegate one bounded writer instead of editing them inline. A mechanical second-file edit does not fire this trigger solely because an earlier file was touched; count non-trivial files in the current work.
- **Preparation trigger:** reading that prepares a write, and broad research or context compression, delegate together with or ahead of the write instead of filling the parent context.
- **Long-session backstop:** after about 20 tool calls, 5 exploratory reads, or 2 non-mechanical edits without any delegation, pause and delegate the next bounded unit of work.
- **Route declaration:** for substantial work, record the chosen route per task (inline or delegated) and the trigger evidence in the feature document, so skipped delegation is observable instead of silent.""",
     """### Delegating to subagents

Subagents multiply cost and time: each one re-establishes context, re-explores, and reports back, and you then re-read its report. Delegate only when the payoff clearly exceeds that overhead.

- Use a subagent for large, genuinely independent work, such as a wide multi-file investigation.
- Work you could finish in a handful of tool calls (a few reads, a few edits, a simple search) stays in the main session, and so does verification.
- Prefer one subagent over several; run several in parallel only for independent, sizeable tracks, and never more than 5 at a time.
- Brief a subagent precisely the first time, and do not redo its work once it reports.
- For substantial work, record in the feature document whether each task ran inline or delegated."""),
]

OUTPUT_STYLE = [
    ("## Persona Scope (CRITICAL — read this first)", "## Persona Scope"),
    ("- Before any Write/Edit whose content is an artifact, re-verify the artifact language rules.\n", ""),
    ("When you ask the user a question, STOP IMMEDIATELY after the question. DO NOT "
     "continue with code, explanations or actions until the user responds.",
     "When you ask the user a question, end your reply there and wait for the answer "
     "before writing code, explaining further or acting."),
]

AGENTS = [
    ("\n\nBefore any Write/Edit whose content is an artifact, re-verify these artifact language rules.\n", "\n"),
    ("- Be thorough and adversarial. Assume the code has bugs until proven otherwise.",
     "- Be adversarial: assume the code has bugs until proven otherwise."),
]

def is_gentle_ai_claude_md(path, content):
    return path.endswith("CLAUDE.md") and "<!-- gentle-ai:" in content


def patch(path, replacements):
    try:
        with open(path, encoding="utf-8") as handle:
            content = handle.read()
    except (OSError, UnicodeDecodeError) as error:
        print(f"skipped {path}: {error}", file=sys.stderr)
        return
    patched = content
    for old, new in replacements:
        if old in patched:
            patched = patched.replace(old, new)
        elif new and new not in patched and is_gentle_ai_claude_md(path, content):
            # Neither the gentle-ai wording nor its rewrite is present: the
            # wording changed upstream, so this edit no longer applies.
            print(f"{path}: gentle-ai wording changed, edit skipped: {old[:60]!r}",
                  file=sys.stderr)
    if patched == content:
        return
    temporary = f"{path}.wsk-tmp"
    try:
        with open(temporary, "w", encoding="utf-8") as handle:
            handle.write(patched)
        os.replace(temporary, path)
    except OSError as error:
        print(f"skipped {path}: {error}", file=sys.stderr)
        if os.path.exists(temporary):
            os.remove(temporary)

patch(os.path.join(cfg_dir, "CLAUDE.md"), CLAUDE_MD)
for path in sorted(glob.glob(os.path.join(cfg_dir, "output-styles", "*.md"))):
    patch(path, OUTPUT_STYLE)
for path in sorted(glob.glob(os.path.join(cfg_dir, "agents", "*.md"))):
    patch(path, AGENTS)
PYEOF
)" || log_warn "gentle-ai prompt text patch failed in ${cfg_dir}"
  local _line
  while IFS= read -r _line; do
    [[ -n "$_line" ]] && log_warn "$_line"
  done <<< "$_report"
  return 0
}

_patch_gentle_ai_claude_md() {
  local cfg_dir="$1"
  local md_file="${cfg_dir}/CLAUDE.md"
  [[ -f "$md_file" ]] || return 0

  # Block 1: Sub-Agent Context Minimalism (no leading/trailing blank lines so
  # multiline replacement stays predictable).
  local min_begin="<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:BEGIN -->"
  local min_end="<!-- WSK:SUBAGENT-CONTEXT-MINIMALISM:END -->"
  local min_block
  min_block="${min_begin}
## Sub-Agent Context Minimalism

Give each sub-agent (SDD phases included) only what its task requires; a crowded context makes it slower and less accurate.

- Inject only the skill paths that match the phase's code context and task context. Never pass the full skill registry or unrelated skills.
- Pass artifact references (engram topic keys or file paths), never inline artifact content the sub-agent can fetch itself.
- Forward only the role contract for that phase — not the orchestrator's full instructions, persona, or conversation history.
- SDD phases read only their declared dependencies from the phase read/write table. No \"context just in case\".
- Sub-agents must not load skills outside the injected list, must not orchestrate or spawn further agents, and must not re-read the registry unless their \`skill_resolution\` fallback fires.
- When in doubt between passing more or less context, pass less and include the reference needed to fetch the rest.
${min_end}"

  # Block 2: Multi-Account Machine Guide — teaches any Claude session on this
  # machine how to install MCP servers, plugins, and skills per scope without
  # writing to the nonexistent default ~/.claude profile.
  local ma_begin="<!-- WSK:MULTI-ACCOUNT-GUIDE:BEGIN -->"
  local ma_end="<!-- WSK:MULTI-ACCOUNT-GUIDE:END -->"
  local ma_block
  ma_block="${ma_begin}
## Multi-Account Machine Guide (WSK-managed)

This machine uses Work-Swift-Kit multi-account isolation. The active profile is \$CLAUDE_CONFIG_DIR (e.g. ~/.claude-work or ~/.claude-personal). There is NO ~/.claude directory by design — never create it, and never write to the default ~/.claude.json.

When asked to install or register tooling, target the ACTIVE profile:
- MCP server (this account): \`claude mcp add --scope user <name> -- <command...>\` — CLAUDE_CONFIG_DIR is already set in-session. For another account, prefix \`CLAUDE_CONFIG_DIR=\$HOME/.claude-<acct>\`.
- MCP server (this project, shared via git): add the entry to \`.mcp.json\` at the repo ROOT — the only valid location for that filename.
- Plugins: enable via /plugin inside a session of the target profile, or \`enabledPlugins\` in that profile's settings.json — and verify the plugin cache exists under \`<profile>/plugins/cache/\`.
- Skills: directory under \`<profile>/skills/<name>/SKILL.md\`, or \`.claude/skills/\` in the repo for project scope.
- Distrust third-party installers that hardcode \`~/.claude\` or \`~/.claude.json\` — verify their target paths first or register manually with \`claude mcp add\`.
- Git identity is per-directory (gitconfig includeIf). Remotes use per-account ssh aliases (e.g. \`github-work\`). Don't run git with sudo: it leaves root-owned files in the repository and skips the per-account identity.
- WSK lifecycle commands: \`wsk doctor\`, \`wsk fix-claude\`, \`wsk fix-git\`, \`wsk ai-update\`, \`wsk sync\`.
${ma_end}"

  _upsert_marker_block "$md_file" "$min_begin" "$min_end" "$min_block"
  _upsert_marker_block "$md_file" "$ma_begin" "$ma_end" "$ma_block"

  # Strip the gentle-ai engram-protocol section: the engram PLUGIN already
  # injects the same protocol at session start, so the CLAUDE.md copy is pure
  # duplicated token cost (~1.2k tokens per session and per sub-agent).
  if grep -qF '<!-- gentle-ai:engram-protocol -->' "$md_file" 2>/dev/null; then
    local _tmp_strip
    _tmp_strip="$(mktemp)"
    awk '
      index($0, "<!-- gentle-ai:engram-protocol -->") { skip=1 }
      !skip { print }
      index($0, "<!-- /gentle-ai:engram-protocol -->") { skip=0 }
    ' "$md_file" > "$_tmp_strip" && mv "$_tmp_strip" "$md_file"
  fi

  # Relocate the gentle-ai:sdd-orchestrator block into an on-demand skill.
  # The ~23KB SDD/Agent-Teams orchestration is loaded in EVERY session and every
  # sub-agent yet invoked rarely. Moving it to skills/sdd-orchestrator/SKILL.md
  # lets Claude load it on demand (by description match) and trims ~6k tokens per
  # session. Marker-based + idempotent: only re-relocates if gentle-ai
  # regenerated the block on its last sync.
  local _sdd_open='<!-- gentle-ai:sdd-orchestrator -->'
  local _sdd_close='<!-- /gentle-ai:sdd-orchestrator -->'
  if grep -qF "$_sdd_open" "$md_file" 2>/dev/null; then
    local _skill_dir="${cfg_dir}/skills/sdd-orchestrator"
    local _sdd_body
    _sdd_body="$(awk -v o="$_sdd_open" -v c="$_sdd_close" '
      index($0, o) { grab=1; next }
      index($0, c) { grab=0; next }
      grab { print }
    ' "$md_file")"
    mkdir -p "$_skill_dir"
    {
      printf -- '---\n'
      printf 'name: sdd-orchestrator\n'
      printf 'description: %s\n' 'SDD (Spec-Driven Development) and Agent Teams orchestration — delegation rules, SDD workflow phases, artifact stores (engram/openspec), execution/delivery strategy, model assignments, and sub-agent context protocol. Load BEFORE any SDD work: /sdd-new, /sdd-ff, /sdd-continue, /sdd-explore, /sdd-status, /sdd-apply, /sdd-verify, /sdd-archive, "agent teams", multi-agent orchestration, or coordinating sub-agents across SDD phases.'
      printf -- '---\n\n'
      printf '%s\n' "$_sdd_body"
    } > "${_skill_dir}/SKILL.md"
    local _tmp_sdd
    _tmp_sdd="$(mktemp)"
    awk -v o="$_sdd_open" -v c="$_sdd_close" '
      index($0, o) { skip=1; next }
      skip && index($0, c) { skip=0; next }
      skip { next }
      { print }
    ' "$md_file" > "$_tmp_sdd" && mv "$_tmp_sdd" "$md_file"
  fi

  _patch_gentle_ai_prompt_text "$cfg_dir"

  # Append @RTK.md import if RTK.md exists in the same dir and the line is absent.
  if [[ -f "${cfg_dir}/RTK.md" ]] && ! grep -qF '@RTK.md' "$md_file" 2>/dev/null; then
    printf '\n@RTK.md\n' >> "$md_file"
  fi
}

# ---------------------------------------------------------------------------
# install_ai_framework <account>
# Presents an exclusive framework choice (or reuses an existing persisted one),
# installs the chosen framework with CLAUDE_CONFIG_DIR scoped to the account,
# and persists the choice to accounts/{acct}.env.
# ---------------------------------------------------------------------------
install_ai_framework() {
  local acct="$1"
  local env_file="${WSK_ACCOUNTS_DIR}/${acct}.env"
  local cfg_dir="${HOME}/.claude-${acct}"

  mkdir -p "$cfg_dir"

  # Re-run honoring: read existing AI_FRAMEWORK from env file.
  local choice=""
  if [[ -f "$env_file" ]]; then
    choice="$(grep '^AI_FRAMEWORK=' "$env_file" 2>/dev/null | cut -d= -f2- || true)"
  fi

  # Reconfigure gate: opt-in, only active when WSK_AI_RECONFIGURE=1 (set by run_ai).
  # When an account already has a framework set and the gate is on, ask the user
  # whether they want to reconfigure (default No). This keeps unattended runs clean.
  local _force_install=0
  # Snapshot of MCP server keys present before uninstall so they can be
  # restored after reconfigure (per-account .claude.json wiring is wiped by
  # `gentle-ai uninstall`; guards on global binary presence would otherwise
  # silently skip re-registration).
  local _pre_reconfigure_mcp_servers=""
  # Whether caveman was enabled before uninstall (for re-wiring after install).
  local _had_caveman=0
  if [[ -n "$choice" && "${WSK_AI_RECONFIGURE:-0}" == "1" ]]; then
    if ui_confirm "Reconfigure AI framework for ${acct}? (currently ${choice})" --default-no; then
      # Warn: ~/.gentle-ai/state.json is global — persona/model changes affect ALL accounts.
      log_warn "Note: ~/.gentle-ai/state.json is GLOBAL — persona and model assignments affect ALL configured accounts."

      # Snapshot per-account state BEFORE uninstall so we can restore it after.
      local _pre_settings="${cfg_dir}/settings.json"
      local _pre_claude_json="${cfg_dir}/.claude.json"
      if [[ -f "$_pre_claude_json" ]] && command -v jq &>/dev/null; then
        _pre_reconfigure_mcp_servers="$(jq -r '(.mcpServers // {}) | keys[]' "$_pre_claude_json" 2>/dev/null || true)"
      fi
      if [[ -f "$_pre_settings" ]] && grep -q '"caveman@caveman"' "$_pre_settings" 2>/dev/null; then
        _had_caveman=1
      fi

      local _uninstall_rc=0
      _gentle_ai_scoped "$cfg_dir" uninstall --agent claude-code --yes || _uninstall_rc=$?
      if [[ "$_uninstall_rc" -eq 0 ]]; then
        _force_install=1
        choice=""
      else
        log_warn "${acct}: gentle-ai uninstall failed (rc=${_uninstall_rc}) — keeping existing framework"
        # Clear snapshots — reconfigure did not proceed.
        _pre_reconfigure_mcp_servers=""
        _had_caveman=0
      fi
    fi
  fi

  if [[ -z "$choice" ]]; then
    choice="$(ui_choose "AI framework for ${acct}:" "gentle-ai" "gsd" "superpowers")"
  fi

  # Install the chosen framework with CLAUDE_CONFIG_DIR scoped to this account.
  export CLAUDE_CONFIG_DIR="$cfg_dir"

  case "$choice" in
    gentle-ai)
      if ! command -v gentle-ai &>/dev/null; then
        brew tap Gentleman-Programming/homebrew-tap
        brew install gentle-ai
      fi
      # gentle-ai only operates on ~/.claude and ignores CLAUDE_CONFIG_DIR, so
      # scope each step to this account's dir via the swap helper.
      #
      # `install` registers marketplace plugin entries in Claude Code's internal
      # registry. Running it more than once stacks duplicate entries (visible as
      # duplicate skills in /skills). Only run install when this account has not
      # been initialized yet (settings.json is the canonical marker gentle-ai
      # creates during install). Subsequent runs use sync-only, which is idempotent.
      # _force_install=1 when reconfigure was accepted: bypass the settings.json guard
      # so the full install re-runs (upstream uninstall removed plugin entries).
      if [[ ! -f "$cfg_dir/settings.json" || "$_force_install" -eq 1 ]]; then
        # gentle-ai owns CLAUDE.md — drop any stale copy so install regenerates it.
        rm -f "$cfg_dir/CLAUDE.md"
        local _ga_install_rc=0
        _gentle_ai_scoped "$cfg_dir" install --agent claude-code || _ga_install_rc=$?
        if [[ "$_ga_install_rc" -ne 0 ]]; then
          check_warn "gentle-ai install failed for ${acct} — AI_FRAMEWORK not saved"
          return "$_ga_install_rc"
        fi
      fi
      # Sync managed configs + skills to the current gentle-ai version.
      _gentle_ai_scoped "$cfg_dir" sync
      # gentle-ai generates `!`basename "$(pwd)"`` in sdd-new.md which Claude Code
      # rejects at permission-check time ($() can't be statically analyzed).
      _patch_gentle_ai_commands "$cfg_dir"
      # Ensure CLAUDE.md contains WSK-managed content (minimalism block + @RTK.md).
      _patch_gentle_ai_claude_md "$cfg_dir"
      # Apply the permissions overlay (auto mode + deny guardrails) to settings.json.
      _apply_claude_permissions "$acct"
      ;;

    gsd)
      # Hard cutover: only @opengsd/get-shit-done-redux is supported.
      # No fallback to the legacy get-shit-done-cc package.
      # On failure, return a nonzero exit so the caller can surface the error.
      local _gsd_rc=0
      CLAUDE_CONFIG_DIR="$cfg_dir" npx @opengsd/get-shit-done-redux@latest --global || _gsd_rc=$?
      if [[ "$_gsd_rc" -ne 0 ]]; then
        log_warn "${acct}: gsd install failed (rc=${_gsd_rc}) — run: npx @opengsd/get-shit-done-redux@latest --global"
        return "$_gsd_rc"
      fi
      ;;

    superpowers)
      # Clone if not already present
      if [[ ! -d "$cfg_dir/superpowers" ]]; then
        git clone https://github.com/obra/superpowers "$cfg_dir/superpowers"
      fi
      log_info "Open Claude and run: /plugin install"
      ;;

    *)
      log_warn "install_ai_framework: unknown framework '${choice}'"
      return 1
      ;;
  esac

  # ---------------------------------------------------------------------------
  # Post-reconfigure re-wiring
  # When _force_install=1, gentle-ai uninstall wiped per-account settings.json
  # and .claude.json.  The global-binary guards on install_rtk / install_caveman
  # / install_codebase_memory would skip re-wiring because the binaries are still
  # present on PATH.  Re-run the idempotent per-account wiring functions
  # directly so rtk hook, caveman plugin, and MCP registrations are restored.
  # ---------------------------------------------------------------------------
  if [[ "$_force_install" -eq 1 ]]; then
    # rtk hook: re-wire if the binary is present.
    if command -v rtk &>/dev/null; then
      _write_rtk_hook "$acct"
    fi

    # caveman plugin: re-enable only if it was present before uninstall.
    if [[ "$_had_caveman" -eq 1 ]]; then
      _enable_caveman_plugin "$acct"
    fi

    # Permissions overlay: always re-apply after reconfigure.
    _apply_claude_permissions "$acct"

    # MCP servers: restore only the servers that were registered before
    # uninstall.  Do not force-add servers the user never opted into.
    if [[ -n "$_pre_reconfigure_mcp_servers" ]]; then
      local _srv
      while IFS= read -r _srv; do
        [[ -z "$_srv" ]] && continue
        case "$_srv" in
          codebase-memory-mcp|codegraph)
            # codegraph is the legacy key — migrate it to codebase-memory-mcp.
            if [[ -x "$(_codebase_memory_bin)" ]] || command -v codebase-memory-mcp &>/dev/null; then
              _write_codebase_memory_mcp_config "$acct" "$cfg_dir"
            fi
            ;;
          context7)
            if command -v npx &>/dev/null; then
              _write_context7_mcp_config "$acct" "$cfg_dir"
            fi
            ;;
        esac
      done <<< "$_pre_reconfigure_mcp_servers"
    fi
  fi

  # Persist the choice (upsert)
  _persist_account_kv "$env_file" AI_FRAMEWORK "$choice"
}

# ---------------------------------------------------------------------------
# run_ai_for_all_accounts
# Shared per-account loop used by run_full_setup, the menu, and wsk ai.
# For each account: installs the framework, optionally installs codebase-memory-mcp,
# then installs curated skills.
# ---------------------------------------------------------------------------
run_ai_for_all_accounts() {
  local acct framework

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    load_accounts
  fi

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    log_warn "No accounts configured — run accounts setup first."
    return 0
  fi

  # Load all Keychain-managed SSH keys once before per-account work begins.
  # On macOS this ensures keychained keys are in the agent for any operations
  # that rely on SSH (e.g. git clone in skill fetch).  No-op on Linux.
  _ssh_load_keychain

  for acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    install_ai_framework "$acct"

    # Read persisted framework choice (set by install_ai_framework above).
    framework=""
    local env_file="${WSK_ACCOUNTS_DIR}/${acct}.env"
    if [[ -f "$env_file" ]]; then
      framework="$(grep '^AI_FRAMEWORK=' "$env_file" 2>/dev/null | cut -d= -f2- || true)"
    fi

    if ui_confirm "Install codebase-memory-mcp (code intelligence) for ${acct}?"; then
      install_codebase_memory "$acct"
    fi

    if ui_confirm "Install context7 MCP (up-to-date library docs) for ${acct}?"; then
      install_context7 "$acct"
    fi

    install_curated_skills "$acct" "$framework"
  done
}

# ---------------------------------------------------------------------------
# _gentle_ai_scoped <cfg_dir> <gentle-ai args...>
# Runs a gentle-ai command scoped to a single account's config dir.
#
# gentle-ai always operates on ~/.claude and IGNORES CLAUDE_CONFIG_DIR (the var
# does not appear in its binary), so the only way to target a per-account dir is
# to physically place it at ~/.claude for the duration of the command.
#
# This swap is unconditional: whatever ~/.claude currently is — a symlink, a
# real directory, or nothing — is snapshotted and restored afterward. That makes
# per-account scoping deterministic on fresh installs too, not just when the user
# happens to have pre-created a ~/.claude symlink.
#
# CLAUDE_CONFIG_DIR is intentionally NOT exported here: setting it to the old
# cfg_dir path (which no longer exists during the swap) caused newer gentle-ai
# versions to create a nested ~/.claude-{acct}/.claude/ tree on each sync run,
# accumulating duplicate skill directories. The dir is already at ~/.claude, so
# tools that honor CLAUDE_CONFIG_DIR will find it there via the default path.
# ---------------------------------------------------------------------------
_gentle_ai_scoped() {
  local cfg_dir="$1"; shift

  local dot="$HOME/.claude"
  local stash=""

  # Snapshot whatever ~/.claude is now so we can put it back later.
  if [[ -L "$dot" ]]; then
    rm "$dot"
  elif [[ -e "$dot" ]]; then
    stash="${dot}.wsk-stash.$$"
    mv "$dot" "$stash"
  fi

  # Put this account's real dir at ~/.claude, run gentle-ai, move it back.
  # Hide `gemini` from PATH: the caveman installer detects it and runs
  # `gemini extensions install` which hangs on its interactive trust prompt.
  local _gemini_path
  _gemini_path="$(command -v gemini 2>/dev/null || true)"
  local _tmp_mask=""
  if [[ -n "$_gemini_path" ]]; then
    _tmp_mask="$(mktemp -d)"
    # Stub that exits 0 immediately — caveman's `command -v gemini` still succeeds
    # but the extension install becomes a no-op instead of blocking.
    printf '#!/usr/bin/env bash\nexit 0\n' > "$_tmp_mask/gemini"
    chmod +x "$_tmp_mask/gemini"
    export PATH="$_tmp_mask:$PATH"
  fi

  mv "$cfg_dir" "$dot"
  local _ga_rc=0
  command gentle-ai "$@" || _ga_rc=$?

  if [[ -n "$_tmp_mask" ]]; then
    rm -rf "$_tmp_mask"
    # Restore PATH by removing the prepended dir
    export PATH="${PATH#"$_tmp_mask:"}"
  fi
  # Remove any nested .claude/ gentle-ai may have created inside the config dir.
  rm -rf "$dot/.claude"
  mv "$dot" "$cfg_dir"

  # Restore phase: put ~/.claude back exactly as it was before the swap.
  #
  # If the pre-swap state was a WSK-managed symlink (pointing into ~/.claude-*)
  # or simply absent, do NOT recreate it.  Claude Code performs ancestor-directory
  # traversal from $PWD up to $HOME; a symlink at ~/.claude resolves to the last
  # account's real dir and causes that account's CLAUDE.md and skills/ to load in
  # EVERY session, even ones under a different account's PROJECTS_DIR — doubling
  # CLAUDE.md (~10 k extra tokens/session) and listing all skills twice.
  #
  # We remove the symlink rather than recreating it.  The per-account wrapper in
  # ~/.zshrc already sets CLAUDE_CONFIG_DIR at launch time, so ~/.claude is never
  # needed for normal operation.
  #
  # Exception: if the pre-swap ~/.claude was a real directory not managed by WSK
  # (i.e. stash is set), it belongs to the user — restore it untouched.
  if [[ -n "$stash" ]]; then
    mv "$stash" "$dot"
  fi
  # Symlink case: do nothing — leave ~/.claude absent to prevent ancestor-traversal double-load.
  return "$_ga_rc"
}

# ---------------------------------------------------------------------------
# sync_gentle_ai_accounts
# Runs `gentle-ai sync` for every account whose AI_FRAMEWORK is gentle-ai,
# scoped to each account's ~/.claude-{acct} dir. Used by `wsk update` and the
# dedicated `wsk sync` command so both new and existing installs stay current.
# ---------------------------------------------------------------------------
sync_gentle_ai_accounts() {
  if ! command -v gentle-ai &>/dev/null; then
    log_warn "gentle-ai not installed — skipping sync."
    return 0
  fi

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    load_accounts
  fi

  local acct fw env_file synced=0 _sync_fail_count=0
  for acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    env_file="${WSK_ACCOUNTS_DIR}/${acct}.env"
    fw="$(grep '^AI_FRAMEWORK=' "$env_file" 2>/dev/null | cut -d= -f2- || true)"
    [[ "$fw" == "gentle-ai" ]] || continue

    synced=1
    log_info "Syncing gentle-ai for ${acct}..."
    local acct_dir="${HOME}/.claude-${acct}"
    local _sync_rc=0
    _gentle_ai_scoped "$acct_dir" sync || _sync_rc=$?
    if [[ "$_sync_rc" -ne 0 ]]; then
      log_warn "${acct}: gentle-ai sync failed (rc=${_sync_rc})" >&2
      _sync_fail_count=$(( _sync_fail_count + 1 ))
    fi
    _patch_gentle_ai_commands "$acct_dir"
    _patch_gentle_ai_claude_md "$acct_dir"
    if [[ "$_sync_rc" -eq 0 ]]; then
      check_pass "${acct}: gentle-ai synced"
    fi
  done

  (( synced )) || log_info "No gentle-ai accounts to sync."
  if [[ "$_sync_fail_count" -gt 0 ]]; then
    log_warn "${_sync_fail_count} account(s) failed gentle-ai sync"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# run_ai_update [--upgrade]
# Per-account scoped update for gentle-ai: optionally upgrades the binary
# first, then syncs each account and applies post-sync patches.
#
# Options:
#   --upgrade   Run `brew upgrade gentle-ai` once before any per-account sync.
#               Binary upgrades are brew-only; gentle-ai self-upgrade is not
#               used. If brew upgrade fails the command reports and returns 1
#               immediately without proceeding to per-account sync.
#               If gentle-ai is not installed via brew, logs a hint and skips.
#
# Failures in individual accounts are recorded and the loop continues to
# remaining accounts. The command exits nonzero if any account failed.
# ---------------------------------------------------------------------------
run_ai_update() {
  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    load_accounts
  fi

  # Parse --upgrade flag
  local _do_upgrade=0
  local _arg
  for _arg in "$@"; do
    [[ "$_arg" == "--upgrade" ]] && _do_upgrade=1
  done

  # Binary upgrade step (once, before per-account loop).
  # Brew is the ONLY supported upgrade path; gentle-ai self-upgrade is not used.
  if [[ "$_do_upgrade" -eq 1 ]]; then
    if brew list gentle-ai &>/dev/null 2>&1; then
      log_info "Upgrading gentle-ai binary via Homebrew..."
      local _upgrade_rc=0
      brew upgrade gentle-ai || _upgrade_rc=$?
      if [[ "$_upgrade_rc" -ne 0 ]]; then
        log_warn "gentle-ai upgrade failed (rc=${_upgrade_rc}) — aborting per-account sync"
        return 1
      fi
    else
      log_info "gentle-ai not managed by Homebrew — skipping binary upgrade. To upgrade: brew upgrade gentle-ai"
    fi
  fi

  local acct fw env_file _fail_count=0
  for acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    env_file="${WSK_ACCOUNTS_DIR}/${acct}.env"
    fw="$(grep '^AI_FRAMEWORK=' "$env_file" 2>/dev/null | cut -d= -f2- || true)"
    [[ "$fw" == "gentle-ai" ]] || continue

    local acct_dir="${HOME}/.claude-${acct}"
    log_info "Updating gentle-ai for ${acct}..."
    local _sync_rc=0
    _gentle_ai_scoped "$acct_dir" sync || _sync_rc=$?
    if [[ "$_sync_rc" -ne 0 ]]; then
      log_warn "${acct}: gentle-ai sync failed (rc=${_sync_rc})" >&2
      _fail_count=$(( _fail_count + 1 ))
    fi
    # Apply post-sync patches regardless of sync exit code (best-effort)
    _patch_gentle_ai_commands "$acct_dir" || true
    _patch_gentle_ai_claude_md "$acct_dir" || true
    if [[ "$_sync_rc" -eq 0 ]]; then
      check_pass "${acct}: gentle-ai updated"
    fi
  done

  if [[ "$_fail_count" -gt 0 ]]; then
    log_warn "${_fail_count} account(s) failed ai-update"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# run_fix_claude
# One-shot remediation for the ~/.claude ancestor-traversal double-load problem.
#
# 1. Removes ~/.claude if it is a symlink (the leftover from the old restore step).
#    Backs it up with a timestamp if it is a real directory not managed by WSK.
#    Reports "already clean" if absent.
# 2. For every account with AI_FRAMEWORK=gentle-ai:
#    - Ensures RTK.md exists in the account dir (copies from any sibling account
#      that already has one).
#    - Runs _patch_gentle_ai_claude_md to ensure CLAUDE.md is up to date.
# Idempotent — safe to re-run.
# ---------------------------------------------------------------------------
run_fix_claude() {
  local dot="$HOME/.claude"

  # Prune old backups before creating a fresh one, so they don't pile up.
  prune_stale_backups

  ui_subhead "Cleanup of ~/.claude"
  if [[ -L "$dot" ]]; then
    local target
    target="$(readlink "$dot")"
    if ! rm "$dot"; then
      check_fail "failed to remove symlink ~/.claude → ${target}"
      return 1
    fi
    check_pass "removed symlink ~/.claude → ${target}"
  elif [[ -d "$dot" ]]; then
    local backup
    backup="${dot}.wsk-backup-$(date '+%Y%m%d-%H%M%S')"
    mv "$dot" "$backup"
    check_pass "moved real ~/.claude directory → ${backup}"
  else
    check_pass "nothing to do: ~/.claude already absent"
  fi

  if [[ "${#WSK_ACCOUNTS[@]}" -eq 0 ]]; then
    load_accounts
  fi

  # Find any account dir that already has RTK.md so we can copy it to others.
  local rtk_source=""
  local _a
  for _a in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    if [[ -f "${HOME}/.claude-${_a}/RTK.md" ]]; then
      rtk_source="${HOME}/.claude-${_a}/RTK.md"
      break
    fi
  done

  ui_subhead "MCP migration (per account)"
  local _mig_acct
  for _mig_acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    local _mig_cfg="${HOME}/.claude-${_mig_acct}"
    local _stale="${_mig_cfg}/.mcp.json"
    local _target="${_mig_cfg}/.claude.json"

    # codegraph → codebase-memory-mcp migration (always runs, .claude.json only).
    # Replaces a legacy codegraph MCP entry with codebase-memory-mcp so existing
    # installs converge on the new code-intelligence server. Idempotent.
    if [[ -f "$_target" ]] && command -v jq &>/dev/null \
       && grep -q '"codegraph"' "$_target" 2>/dev/null; then
      local _cbm_bin _cbm_tmp
      _cbm_bin="$(_codebase_memory_bin)"
      _cbm_tmp="$(mktemp)"
      jq --arg cmd "$_cbm_bin" \
         'if (.mcpServers."codebase-memory-mcp" | not)
          then .mcpServers."codebase-memory-mcp" = {command: $cmd, args: []}
          else . end
          | del(.mcpServers.codegraph)' \
        "$_target" > "$_cbm_tmp" && mv "$_cbm_tmp" "$_target"
      check_pass "${_mig_acct}: migrated codegraph MCP → codebase-memory-mcp"
    fi

    if [[ ! -f "$_stale" ]]; then
      check_pass "${_mig_acct}: no stale .mcp.json"
      continue
    fi

    if ! command -v jq &>/dev/null; then
      check_warn "${_mig_acct}: jq not available — migrate .mcp.json to .claude.json manually"
      continue
    fi

    # Ensure target exists
    [[ -f "$_target" ]] || printf '{"mcpServers":{}}\n' > "$_target"

    # Merge each mcpServers entry from .mcp.json into .claude.json (idempotent).
    # Drop the legacy codegraph entry on the way through — it is superseded by
    # codebase-memory-mcp (migrated above), so re-importing it from a stale
    # .mcp.json would resurrect a server we just removed.
    local _tmp
    _tmp="$(mktemp)"
    jq -s '.[0].mcpServers as $old | .[1] | .mcpServers = ($old + (.mcpServers // {}))
           | del(.mcpServers.codegraph)' \
      "$_stale" "$_target" > "$_tmp" && mv "$_tmp" "$_target"

    # Rename stale file (do not delete)
    mv "$_stale" "${_stale}.migrated"
    check_pass "${_mig_acct}: migrated .mcp.json entries to .claude.json, stale file renamed to .mcp.json.migrated"
  done

  ui_subhead "CLAUDE.md patches (per gentle-ai account)"
  local acct fw env_file acct_dir
  for acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    env_file="${WSK_ACCOUNTS_DIR}/${acct}.env"
    fw="$(grep '^AI_FRAMEWORK=' "$env_file" 2>/dev/null | cut -d= -f2- || true)"
    [[ "$fw" == "gentle-ai" ]] || continue

    acct_dir="${HOME}/.claude-${acct}"
    [[ -d "$acct_dir" ]] || continue

    # Copy RTK.md from another account dir if this one is missing it.
    if [[ -n "$rtk_source" && ! -f "${acct_dir}/RTK.md" ]]; then
      cp "$rtk_source" "${acct_dir}/RTK.md"
      check_pass "${acct}: RTK.md installed"
    fi

    if [[ -f "${acct_dir}/CLAUDE.md" ]]; then
      _patch_gentle_ai_claude_md "$acct_dir"
      check_pass "${acct}: CLAUDE.md patched"
    else
      check_warn "${acct}: CLAUDE.md missing — run: wsk ai"
    fi
  done

  # ---------------------------------------------------------------------------
  # Plugin cache heal (per gentle-ai account)
  # Ensures the caveman plugin cache exists for each account.  The settings
  # enablement check inside _enable_caveman_plugin is idempotent, so calling
  # it here is a no-op when settings are already correct; the valuable side
  # effect is the cache dir check + sibling-copy logic.
  # ---------------------------------------------------------------------------
  ui_subhead "Plugin cache heal (per gentle-ai account)"
  local _pc_acct _pc_fw _pc_env
  for _pc_acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    _pc_env="${WSK_ACCOUNTS_DIR}/${_pc_acct}.env"
    _pc_fw="$(grep '^AI_FRAMEWORK=' "$_pc_env" 2>/dev/null | cut -d= -f2- || true)"
    [[ "$_pc_fw" == "gentle-ai" ]] || continue
    _enable_caveman_plugin "$_pc_acct"
  done

  # ---------------------------------------------------------------------------
  # Permissions overlay heal (per gentle-ai account)
  # Ensures settings.json has the auto mode + deny guardrail overlay applied.
  # Idempotent — _apply_claude_permissions merges without overwriting unrelated keys.
  # ---------------------------------------------------------------------------
  ui_subhead "Permissions overlay (per gentle-ai account)"
  local _bp_acct _bp_fw _bp_env
  for _bp_acct in "${WSK_ACCOUNTS[@]+"${WSK_ACCOUNTS[@]}"}"; do
    _bp_env="${WSK_ACCOUNTS_DIR}/${_bp_acct}.env"
    _bp_fw="$(grep '^AI_FRAMEWORK=' "$_bp_env" 2>/dev/null | cut -d= -f2- || true)"
    [[ "$_bp_fw" == "gentle-ai" ]] || continue
    _apply_claude_permissions "$_bp_acct"
  done
}

# ---------------------------------------------------------------------------
# run_ai
# Standalone entry point for `wsk ai`.
# Loads accounts, detects env, installs global tooling, then runs the per-account loop.
# ---------------------------------------------------------------------------
run_ai() {
  load_accounts
  detect_os
  detect_pkg_mgr || true
  install_node
  install_pnpm
  install_claude_code
  if ui_confirm "Install RTK (Bash output compression for Claude)?"; then
    install_rtk
  fi
  if ui_confirm "Install Caveman (response token compression for Claude)?"; then
    install_caveman
  fi
  # Gate: enable reconfigure prompts only for interactive wsk ai / menu "AI dev tools" runs.
  # Unattended callers (run_full_setup) never set this, so they get the silent re-run path.
  export WSK_AI_RECONFIGURE=1
  run_ai_for_all_accounts
  unset WSK_AI_RECONFIGURE
}
