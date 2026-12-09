#!/usr/bin/env bash
# Fast deterministic architecture, static, and repo-hygiene gate (<2s, Bash 3.2 safe).
# Encodes recurring SaidDone mistake classes as executable checks instead of prose rules.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

FAILURES=0

pass() {
  printf 'PASS [%s] %s\n' "$1" "$2"
}

fail() {
  printf 'FAIL [%s] %s\n' "$1" "$2" >&2
  FAILURES=$((FAILURES + 1))
}

# ---------------------------------------------------------------------------
# 1. Module import boundaries
# ---------------------------------------------------------------------------
IMPORT_PREFIX='^[[:space:]]*(@[A-Za-z_][A-Za-z0-9_]*[[:space:]]+)*((public|internal|package|private|fileprivate)[[:space:]]+)?import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?'
CORE_FORBIDDEN='(AppKit|SwiftUI|AVFoundation|AVFAudio|WhisperKit|MLX|MLXLLM|MLXLMCommon|SaidDoneEngines|SaidDoneApp)([[:space:].;/]|$)'
ENGINES_FORBIDDEN='(AppKit|SwiftUI|SaidDoneApp)([[:space:].;/]|$)'

if [[ ! -d Sources/SaidDoneCore || ! -d Sources/SaidDoneEngines ]]; then
  fail "import-boundaries" "Expected Sources/SaidDoneCore and Sources/SaidDoneEngines directories"
else
  core_hits="$(find Sources/SaidDoneCore -type f -name '*.swift' \
    -exec grep -nH -E "${IMPORT_PREFIX}${CORE_FORBIDDEN}" {} + 2>/dev/null || true)"
  if [[ -n "$core_hits" ]]; then
    printf '%s\n' "$core_hits" >&2
    fail "import-boundaries" "Sources/SaidDoneCore must stay pure and dependency-free. Define protocols in SaidDoneCore and implement them in SaidDoneEngines or SaidDoneApp."
  else
    pass "import-boundaries" "Sources/SaidDoneCore imports are pure"
  fi

  engines_hits="$(find Sources/SaidDoneEngines -type f -name '*.swift' \
    -exec grep -nH -E "${IMPORT_PREFIX}${ENGINES_FORBIDDEN}" {} + 2>/dev/null || true)"
  if [[ -n "$engines_hits" ]]; then
    printf '%s\n' "$engines_hits" >&2
    fail "import-boundaries" "Sources/SaidDoneEngines must stay UI-free (no AppKit/SwiftUI/SaidDoneApp). Move UI/AppKit wiring into Sources/SaidDoneApp."
  else
    pass "import-boundaries" "Sources/SaidDoneEngines imports are UI-free"
  fi
fi

# ---------------------------------------------------------------------------
# 2. Shell & packaging script hygiene
# ---------------------------------------------------------------------------
bash_syntax_bad=0
for script in scripts/*.sh; do
  [[ -e "$script" ]] || continue
  if ! /bin/bash -n "$script"; then
    fail "bash-syntax" "/bin/bash -n failed on $script (must be macOS Bash 3.2 valid)"
    bash_syntax_bad=1
  fi
done
if [[ "$bash_syntax_bad" -eq 0 ]]; then
  pass "bash-syntax" "/bin/bash -n scripts/*.sh"
fi

if PYTHONPYCACHEPREFIX="$TMP_DIR/pycache" python3 -m py_compile scripts/stub-cloud.py; then
  pass "python-syntax" "python3 -m py_compile scripts/stub-cloud.py"
else
  fail "python-syntax" "scripts/stub-cloud.py failed py_compile"
fi

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S error scripts/*.sh; then
    pass "shellcheck" "shellcheck -S error scripts/*.sh"
  else
    fail "shellcheck" "Fix shellcheck error(s) in scripts/*.sh"
  fi
elif [[ "${SAIDDONE_REQUIRE_SHELLCHECK:-0}" == "1" ]]; then
  fail "shellcheck" "shellcheck is required when SAIDDONE_REQUIRE_SHELLCHECK=1 (install via: brew install shellcheck)"
else
  printf 'NOTE [shellcheck] not installed locally (skipped; enforced in CI)\n'
fi

# 2a. Bash 3.2 set -u empty-array regression test for scripts/test.sh
SHIM_BIN="$TMP_DIR/shim-bin"
mkdir -p "$SHIM_BIN"
cat > "$SHIM_BIN/xcode-select" <<'EOF'
#!/bin/sh
echo "/Applications/Xcode.app/Contents/Developer"
EOF
cat > "$SHIM_BIN/swift" <<'EOF'
#!/bin/sh
printf '%s\n' "$@"
EOF
chmod +x "$SHIM_BIN/xcode-select" "$SHIM_BIN/swift"

test_sh_ok=1
if ! out_empty="$(PATH="$SHIM_BIN:$PATH" /bin/bash scripts/test.sh 2>&1)"; then
  printf '%s\n' "$out_empty" >&2
  fail "bash32-empty-array" "scripts/test.sh crashed under /bin/bash with empty FLAGS (guard empty array expansion with (( \${#FLAGS[@]} )) before \"\${FLAGS[@]}\")"
  test_sh_ok=0
elif [[ "$out_empty" != "test" ]]; then
  printf 'unexpected shim output: %s\n' "$out_empty" >&2
  fail "bash32-empty-array" "scripts/test.sh did not invoke 'swift test' cleanly when FLAGS is empty"
  test_sh_ok=0
fi

if ! out_filter="$(PATH="$SHIM_BIN:$PATH" /bin/bash scripts/test.sh --filter Smoke 2>&1)"; then
  printf '%s\n' "$out_filter" >&2
  fail "bash32-empty-array" "scripts/test.sh --filter Smoke crashed under /bin/bash with empty FLAGS"
  test_sh_ok=0
elif [[ "$out_filter" != "$(printf 'test\n--filter\nSmoke')" ]]; then
  printf 'unexpected shim output: %s\n' "$out_filter" >&2
  fail "bash32-empty-array" "scripts/test.sh did not forward args cleanly when FLAGS is empty"
  test_sh_ok=0
fi

if ! grep -qE '\(\([[:space:]]*\$\{#FLAGS\[@\]\}[[:space:]]*\)\)|\$\{FLAGS\[@\]\+' scripts/test.sh; then
  fail "bash32-empty-array" "scripts/test.sh must explicitly guard empty FLAGS expansion (e.g. if (( \${#FLAGS[@]} )); then)"
  test_sh_ok=0
fi

if [[ "$test_sh_ok" -eq 1 ]]; then
  pass "bash32-empty-array" "scripts/test.sh empty FLAGS path passes under /bin/bash"
fi

# 2b. Guard against `|| true` / `|| :` swallowing CLI or command exits in e2e.sh and verify-live.sh
swallow_hits=""
for check_script in scripts/e2e.sh scripts/verify-live.sh; do
  hits="$(awk -v file="$check_script" '
    /^[[:space:]]*#/ { next }
    /\|\|[[:space:]]*(true|:)([[:space:]]|[);#]|$)/ {
      # Allow background stub cleanup in cleanup()
      if ($0 ~ /^[[:space:]]*(kill|wait)[[:space:]]+"\$STUB"[[:space:]]+2>\/dev\/null[[:space:]]+\|\|[[:space:]]+true[[:space:]]*$/) {
        next
      }
      # Allow the single explicit bad-spec rejection smoke test in scripts/e2e.sh
      if (file == "scripts/e2e.sh" && $0 ~ /^[[:space:]]*rejection="\$\(\.build\/debug\/saiddone-cli run \/dev\/null --speech nonsense 2>&1 \|\| true\)"[[:space:]]*$/) {
        next
      }
      printf "%s:%d:%s\n", file, NR, $0
    }
  ' "$check_script")"
  if [[ -n "$hits" ]]; then
    swallow_hits="${swallow_hits}${hits}"$'\n'
  fi
done
if [[ -n "$swallow_hits" ]]; then
  printf '%s' "$swallow_hits" >&2
  fail "no-swallowed-exits" "scripts/e2e.sh and scripts/verify-live.sh must not swallow CLI/test exits with '|| true' or '|| :'. Check exit status explicitly with 'if ! out=\"\$(...)\"; then exit 1; fi'."
else
  pass "no-swallowed-exits" "scripts/e2e.sh and scripts/verify-live.sh do not swallow CLI exits"
fi

# 2c. Guard against hdiutil DMG flattening regression & missing SAIDDONE_REQUIRE_METAL gate
packaging_ok=1
for dmg_script in scripts/notarize.sh scripts/release.sh; do
  flatten_hits="$(awk -v file="$dmg_script" '
    /^[[:space:]]*#/ { next }
    /hdiutil[[:space:]]+create/ && /-srcfolder[[:space:]]+["'\'']?(\$APP|\$\{APP\}|dist\/SaidDone\.app)["'\'']?([[:space:]]|$)/ {
      printf "%s:%d:%s\n", file, NR, $0
    }
  ' "$dmg_script")"
  if [[ -n "$flatten_hits" ]]; then
    printf '%s\n' "$flatten_hits" >&2
    fail "packaging-hygiene" "$dmg_script passes SaidDone.app directly to hdiutil -srcfolder (flattens Contents/ into DMG root). Stage into \$STAGE with /Applications symlink and use -srcfolder \"\$STAGE\"."
    packaging_ok=0
  fi
done

if ! grep -qE 'hdiutil[[:space:]]+create.*-srcfolder[[:space:]]+"\$STAGE"' scripts/notarize.sh \
   || ! grep -qE 'ln -s /Applications "\$STAGE/Applications"' scripts/notarize.sh; then
  fail "packaging-hygiene" "scripts/notarize.sh must stage SaidDone.app + /Applications symlink into \$STAGE before hdiutil create"
  packaging_ok=0
fi

if ! grep -qE 'SAIDDONE_REQUIRE_METAL' scripts/notarize.sh; then
  fail "packaging-hygiene" "scripts/notarize.sh must enforce SAIDDONE_REQUIRE_METAL when calling scripts/bundle.sh"
  packaging_ok=0
fi

if ! grep -qE '\$\{SAIDDONE_REQUIRE_METAL:-0\}" == "1"' scripts/bundle.sh \
   || ! grep -qE 'default\.metallib|mlx\.metallib' scripts/bundle.sh; then
  fail "packaging-hygiene" "scripts/bundle.sh must keep both the pre-build SAIDDONE_REQUIRE_METAL=1 gate and post-bundle metallib verification"
  packaging_ok=0
fi

if [[ "$packaging_ok" -eq 1 ]]; then
  pass "packaging-hygiene" "DMG staging and SAIDDONE_REQUIRE_METAL gates intact"
fi

# ---------------------------------------------------------------------------
# 3. Repo & secret hygiene (tracked files only; respects gitignored local files)
# ---------------------------------------------------------------------------
forbidden_tracked="$(git ls-files | grep -E '(^|/)\.env($|\.)|^\.claude/|^Sources/DownloadWhisper(/|$)' | grep -vE '(^|/)\.env\.(example|sample)$' || true)"
if [[ -n "$forbidden_tracked" ]]; then
  printf '%s\n' "$forbidden_tracked" >&2
  fail "tracked-files" "Remove forbidden tracked path(s) (.env, .claude/, or legacy Sources/DownloadWhisper) from git index"
else
  pass "tracked-files" "No tracked .env, .claude/, or Sources/DownloadWhisper files"
fi

# Construct patterns dynamically so this script can still be scanned for accidental literal leaks.
AUTHOR_USERS_RE="$(printf '/%s/' 'Users')"
AUTHOR_SGLANG_RE="$(printf '%s %s' 'SGLang' 'Omni')"

users_hits="$(git grep -I -n -F "$AUTHOR_USERS_RE" || true)"
if [[ -n "$users_hits" ]]; then
  printf '%s\n' "$users_hits" >&2
  fail "author-paths" "Tracked files must not contain hardcoded author path '${AUTHOR_USERS_RE}'. Use FileManager/HOME/environment variables instead."
else
  pass "author-paths" "No hardcoded '${AUTHOR_USERS_RE}' paths in tracked files"
fi

sglang_hits="$(git grep -I -n -F "$AUTHOR_SGLANG_RE" || true)"
if [[ -n "$sglang_hits" ]]; then
  # Allow only negative regression assertions in Tests/ verifying the path is absent.
  sglang_real="$(printf '%s\n' "$sglang_hits" | grep -vE '^Tests/.*#expect\(!.*'"$AUTHOR_SGLANG_RE" || true)"
  if [[ -n "$sglang_real" ]]; then
    printf '%s\n' "$sglang_real" >&2
    fail "author-paths" "Tracked files must not contain hardcoded '${AUTHOR_SGLANG_RE}' path"
  else
    pass "author-paths" "No hardcoded '${AUTHOR_SGLANG_RE}' paths (negative test assertion only)"
  fi
else
  pass "author-paths" "No hardcoded '${AUTHOR_SGLANG_RE}' paths"
fi

SECRET_RE='(^|[^A-Za-z0-9_-])(sk-(proj-|svcacct-|or-v1-|ant-api[0-9]{2}-)?[A-Za-z0-9_-]{20,}|tvly-(dev-|prod-)?[A-Za-z0-9_-]{16,}|gsk_[A-Za-z0-9]{24,}|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,}|hf_[A-Za-z0-9]{24,})([^A-Za-z0-9_-]|$)|(^|[^0-9a-fA-F])[0-9a-f]{32}\.[A-Za-z0-9]{12,}([^A-Za-z0-9]|$)'
secret_hits="$(git grep -I -n -E "$SECRET_RE" || true)"
if [[ -n "$secret_hits" ]]; then
  printf '%s\n' "$secret_hits" >&2
  fail "secret-hygiene" "Possible API key/token detected in tracked files. Move real secrets to Keychain/.env and use short test stubs like 'sk-test'."
else
  pass "secret-hygiene" "No API key shapes found in tracked files"
fi

# ---------------------------------------------------------------------------
# 4. Test architecture hygiene
# ---------------------------------------------------------------------------
DICTATION_TESTS="Tests/SaidDoneAppTests/DictationFlowTests.swift"
if [[ ! -f "$DICTATION_TESTS" ]]; then
  fail "test-hygiene" "Missing $DICTATION_TESTS"
else
  bare_probe_hits="$(find Tests -type f -name '*.swift' -print0 | xargs -0 awk '
    {
      line = $0
      sub(/\/\/.*/, "", line)
      if (line ~ /PermissionsModel[[:space:]]*\([[:space:]]*\)/) {
        printf "%s:%d:%s\n", FILENAME, FNR, $0
      }
    }
  ')"
  if [[ -n "$bare_probe_hits" ]]; then
    printf '%s\n' "$bare_probe_hits" >&2
    fail "test-hygiene" "Tests must not instantiate bare PermissionsModel() directly (reads host macOS TCC). Inject PermissionsModel(probe: .fixed(...)) instead."
  elif ! grep -q 'PermissionsModel(probe:' "$DICTATION_TESTS"; then
    fail "test-hygiene" "$DICTATION_TESTS must inject PermissionsModel(probe:) instead of bypassing PermissionsModel.Probe"
  else
    pass "test-hygiene" "Tests inject PermissionsModel.Probe (no bare PermissionsModel())"
  fi
fi

# ---------------------------------------------------------------------------
# 5. GitHub Actions workflow YAML validity
# ---------------------------------------------------------------------------
if command -v ruby >/dev/null 2>&1; then
  if ruby -ryaml -e 'ARGV.each { |f| YAML.load_file(f) }' .github/workflows/*.yml; then
    pass "workflow-yaml" "GitHub Actions workflow YAML valid"
  else
    fail "workflow-yaml" "Invalid YAML in .github/workflows/*.yml"
  fi
fi

if [[ "$FAILURES" -gt 0 ]]; then
  printf '\ncheck-structure: FAILED (%d check(s) failed)\n' "$FAILURES" >&2
  exit 1
fi

printf '\ncheck-structure: PASS\n'
