#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXPECTED_PACKAGE_MANAGER='pnpm@11.20.0+sha512.9a6f330a95b66446ea088faf1521405a8a01f07fde7124cc9958dfed52d4bb436737e65b08f85f37b46fcba375092558ac51262b816844b22f63406ed166bfee'

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Print the named step without including settings from neighboring steps.
workflow_step() {
  awk -v name="$2" '
    $0 == "      - name: " name { inside = 1; next }
    inside && /^      - / { exit }
    inside { print }
  ' "$1"
}

# Corepack applies the root packageManager pin to every directory below it and,
# with its strict npm shim enabled, rejects npm package-management commands.
# Bare npx remains transparent to Corepack, so ban it as unpinned execution too.
# Root-level workflows, hooks, runners, and docs therefore use pnpm.
npm_invocation='(^|[^[:alnum:]])(npm (run|exec|install|ci)|npx)( |$)'

actual_package_manager="$(node -p "require('${REPO_ROOT}/package.json').packageManager")"
[[ "$actual_package_manager" == "$EXPECTED_PACKAGE_MANAGER" ]] || \
  fail "packageManager is not pinned to the expected integrity hash"

for workflow in playwright.yml update-nutrient-sdk.yml; do
  workflow_path="${REPO_ROOT}/.github/workflows/${workflow}"
  setup_step="$(workflow_step "$workflow_path" 'Setup pnpm')"
  [ -n "$setup_step" ] || fail "${workflow} does not set up pnpm"
  if grep -Eq '^[[:space:]]*version:' <<< "$setup_step"; then
    fail "${workflow} overrides the packageManager pnpm version"
  fi
done

grep -q 'run: pnpm install --frozen-lockfile && pnpm run install-dependencies' \
  "${REPO_ROOT}/.github/workflows/playwright.yml" || \
  fail "Playwright CI does not use the pinned pnpm for the root install"

security_after_install() {
  awk '
    function finish_step() {
      if (security && installed && !conditional) found=1
      if (install && !conditional) installed=1
      security=0; install=0; conditional=0
    }
    /^  test:[[:space:]]*$/ { job=1; next }
    job && /^  [[:alnum:]_-]+:[[:space:]]*$/ { finish_step(); job=0 }
    job && /^      - / { finish_step() }
    job && /^[[:space:]]*(-[[:space:]]*)?if:/ { conditional=1 }
    job && /^[[:space:]]*run: pnpm install --frozen-lockfile && pnpm run install-dependencies[[:space:]]*$/ { install=1; next }
    job && /^[[:space:]]*run: pnpm run test:security[[:space:]]*$/ { security=1 }
    END { finish_step(); exit !found }
  ' "$1"
}
security_after_install "${REPO_ROOT}/.github/workflows/playwright.yml" || \
  fail "Playwright CI must run security tests after installation"

for file in .github/workflows/playwright.yml .github/workflows/update-nutrient-sdk.yml \
  .github/pull_request_template.md AGENTS.md README.md .husky/pre-commit scripts/e2e-tests.sh; do
  [ -f "${REPO_ROOT}/${file}" ] || \
    fail "${file} is missing; the npm guard no longer covers it"
  if grep -Eq "$npm_invocation" "${REPO_ROOT}/${file}"; then
    fail "${file} invokes npm or unpinned npx at the repository root"
  fi
done

# Under pnpm 11 `pnpm run` verifies dependencies first (installing them by
# default), so the workflow calls this script directly and the repository
# downgrades that check to a warning so scripts never mutate the tree.
grep -q 'run: ./tests/pnpm-workflows.test.sh' "${REPO_ROOT}/.github/workflows/playwright.yml" || \
  fail "Playwright CI must run this script directly instead of through pnpm run"
grep -q '^verifyDepsBeforeRun: warn$' "${REPO_ROOT}/pnpm-workspace.yaml" || \
  fail "pnpm-workspace.yaml must set verifyDepsBeforeRun: warn so pnpm run never installs implicitly"

# The scripts and the e2e web server intentionally run npm inside the npm-based
# examples; Corepack would reject that under the root pin unless strict mode is off.
grep -q '^export COREPACK_ENABLE_STRICT=0$' "${REPO_ROOT}/scripts/pnpm-helpers.sh" || \
  fail "pnpm-helpers.sh must export COREPACK_ENABLE_STRICT=0 for the npm examples"
grep -q 'COREPACK_ENABLE_STRICT: "0"' "${REPO_ROOT}/playwright.config.ts" || \
  fail "playwright.config.ts must set COREPACK_ENABLE_STRICT=0 for the example web servers"

for script in audit-dependencies.sh install-dependencies.sh update-nutrient-in-examples.sh; do
  script_path="${REPO_ROOT}/scripts/${script}"
  grep -q 'pnpm-helpers.sh' "$script_path" || \
    fail "${script} does not load the pnpm guards"
  grep -q 'require_local_pnpm_workspace' "$script_path" || \
    fail "${script} does not reject pnpm examples without a local workspace file"
done

# shellcheck source=../scripts/pnpm-helpers.sh
source "${REPO_ROOT}/scripts/pnpm-helpers.sh"

# pnpm 11 checks every lockfile entry against minimum-release-age during install.
# The shared opt-out keeps all three callers on one effective policy.
[[ "${pnpm_config_minimum_release_age:-}" == "0" ]] || \
  fail "pnpm callers do not effectively opt out of the minimum release age"

for lockfile in "${REPO_ROOT}"/examples/*/pnpm-lock.yaml; do
  workspace="$(dirname "$lockfile")/pnpm-workspace.yaml"
  [ -f "$workspace" ] || \
    fail "${workspace#"${REPO_ROOT}/"} is missing"
  grep -q '^minimumReleaseAge: 0$' "$workspace" || \
    fail "${workspace#"${REPO_ROOT}/"} does not disable the minimum release age for direct installs"
done

PNPM_FROM_REPO="$(command -v pnpm)"
pnpm_version="$(cd "$REPO_ROOT" && "$PNPM_FROM_REPO" --version)"
[[ "pnpm@${pnpm_version}" == "${EXPECTED_PACKAGE_MANAGER%%+*}" ]] || \
  fail "the config fixture must use the pinned pnpm version"
export PNPM_FROM_REPO REPO_ROOT

fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"

printf '%s\n' '  test:' '    steps:' '      - name: Install' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' '      - name: Security' '        run: pnpm run test:security' > workflow.yml
security_after_install workflow.yml || fail "workflow guard rejected valid fixture"
printf '%s\n' '  test:' '    steps:' '      - name: Security' '        run: pnpm run test:security' '      - name: Install' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' > workflow.yml
if security_after_install workflow.yml; then fail "workflow guard accepted security tests before installation"; fi
printf '%s\n' '  test:' '    steps:' '      - name: Install' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' '      - name: Security' '        if: false' '        run: pnpm run test:security' > workflow.yml
if security_after_install workflow.yml; then fail "workflow guard accepted a disabled security step"; fi
printf '%s\n' '  test:' '    steps:' '      - name: Install' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' '      - if: false' '        run: pnpm run test:security' > workflow.yml
if security_after_install workflow.yml; then fail "workflow guard accepted a step starting with a false condition"; fi
printf '%s\n' '  test:' '    steps:' '      - name: Install' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' '      - name: Security' '        run: pnpm run test:security' '        if: false' > workflow.yml
if security_after_install workflow.yml; then fail "workflow guard accepted a condition after the security command"; fi

for condition_order in before after; do
  if [ "$condition_order" = before ]; then
    printf '%s\n' '  test:' '    steps:' '      - name: Install' '        if: false' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' '      - name: Security' '        run: pnpm run test:security' > workflow.yml
  else
    printf '%s\n' '  test:' '    steps:' '      - name: Install' '        run: pnpm install --frozen-lockfile && pnpm run install-dependencies' '        if: false' '      - name: Security' '        run: pnpm run test:security' > workflow.yml
  fi
  if security_after_install workflow.yml; then fail "workflow guard accepted conditional install ($condition_order)"; fi
done

if require_local_pnpm_workspace "fixture" 2>workspace-error.txt; then
  fail "missing pnpm-workspace.yaml was accepted"
fi
grep -q 'pnpm-workspace.yaml' workspace-error.txt || \
  fail "missing-workspace failure did not explain the invariant"

touch pnpm-workspace.yaml
require_local_pnpm_workspace "fixture" || \
  fail "local pnpm-workspace.yaml was rejected"

mkdir bin
cat > bin/pnpm <<'PNPM'
#!/bin/bash
printf '%s\n' "$*" > "${PNPM_ARGS_FILE}"

if [ "$*" = 'config get overrides --json' ]; then
  # Run from the repository so the pnpm shim uses the pin, but read the fixture.
  workspace="$PWD"
  cd "$REPO_ROOT" || exit 1
  exec "$PNPM_FROM_REPO" --dir "$workspace" "$@"
fi

if [ "${PNPM_MODE:-fail}" = "fail-install" ]; then
  if [ "${1:-}" = "audit" ] && [ "${2:-}" = "--json" ]; then
    printf '%s\n' '{"metadata":{"vulnerabilities":{"total":0}}}'
    exit 0
  fi
  if [ "${1:-}" = "audit" ]; then
    echo "3 overrides were added to pnpm-workspace.yaml"
    exit 0
  fi
fi

if [ -n "${PNPM_AUDIT_OUTPUT_FILE:-}" ]; then
  cat "$PNPM_AUDIT_OUTPUT_FILE"
  exit 1
fi

if [ -n "${PNPM_SUCCESS_OUTPUT:-}" ]; then
  printf '%s\n' "$PNPM_SUCCESS_OUTPUT"
  exit 0
fi

echo "simulated pnpm failure" >&2
exit 42
PNPM
chmod +x bin/pnpm
export PATH="${fixture}/bin:${PATH}"
export PNPM_ARGS_FILE="${fixture}/pnpm-args.txt"

set +e
run_pnpm_audit_fix >audit-stdout.txt 2>audit-stderr.txt
status=$?
set -e

[[ "$status" -eq 42 ]] || fail "pnpm audit failure status was swallowed"
[[ "$(cat pnpm-args.txt)" == 'audit --fix=override --ignore-registry-errors' ]] || \
  fail "pnpm audit fix used unexpected arguments"
grep -q 'simulated pnpm failure' audit-stderr.txt || \
  fail "pnpm audit failure details were hidden"

set +e
run_pnpm_install_quietly --no-frozen-lockfile >install-stdout.txt 2>install-stderr.txt
status=$?
set -e

[[ "$status" -eq 42 ]] || fail "pnpm install failure status was swallowed"
[[ "$(cat pnpm-args.txt)" == 'install --no-frozen-lockfile' ]] || \
  fail "pnpm install used unexpected arguments"
grep -q 'simulated pnpm failure' install-stderr.txt || \
  fail "pnpm install failure details were hidden"

PNPM_SUCCESS_OUTPUT="3 overrides were added" run_pnpm_audit_fix >audit-success.txt
[[ "$(cat audit-success.txt)" == '3 overrides were added' ]] || \
  fail "successful pnpm mutation output was hidden"

install_case="${fixture}/install-case"
mkdir -p "${install_case}/scripts" "${install_case}/examples/example"
cp "${REPO_ROOT}/scripts/install-dependencies.sh" \
  "${REPO_ROOT}/scripts/pnpm-helpers.sh" "${install_case}/scripts/"
touch "${install_case}/examples/example/pnpm-lock.yaml" \
  "${install_case}/examples/example/pnpm-workspace.yaml"
set +e
(cd "$install_case" && scripts/install-dependencies.sh) >install-script-stdout.txt 2>install-script-stderr.txt
status=$?
set -e
[[ "$status" -eq 42 ]] || \
  fail "install-dependencies.sh did not fail fast when pnpm install failed"

audit_case="${fixture}/audit-case"
mkdir -p "${audit_case}/scripts" "${audit_case}/examples/example"
cp "${REPO_ROOT}/scripts/audit-dependencies.sh" \
  "${REPO_ROOT}/scripts/pnpm-helpers.sh" "${audit_case}/scripts/"
touch "${audit_case}/examples/example/pnpm-lock.yaml" \
  "${audit_case}/examples/example/pnpm-workspace.yaml"
set +e
PNPM_MODE=fail-install \
  bash -c 'cd "$1" && scripts/audit-dependencies.sh' _ "$audit_case" \
  >audit-script-stdout.txt 2>audit-script-stderr.txt
status=$?
set -e
[[ "$status" -eq 1 ]] || \
  fail "audit-dependencies.sh did not fail when an example could not be audited"
grep -q 'examples/example/pnpm-workspace.yaml' audit-script-stdout.txt || \
  fail "audit failure did not name the workspace file that may have changed"
if grep -q 'No remaining vulnerabilities found' audit-script-stdout.txt; then
  fail "audit failure printed a contradictory success summary"
fi

# report_unapplied_audit_overrides checks every range override in the example's
# pnpm-workspace.yaml against a fresh audit. The update script and workflow must
# call it and carry its report into the pull request description.
grep -q 'report_unapplied_audit_overrides "examples/${directory}"' \
  "${REPO_ROOT}/scripts/update-nutrient-in-examples.sh" || \
  fail "update-nutrient-in-examples.sh does not check for audit overrides pnpm skipped"
update_workflow="${REPO_ROOT}/.github/workflows/update-nutrient-sdk.yml"
for step in 'Bump the SDK in every example' 'Open the pull request'; do
  workflow_step "$update_workflow" "$step" | awk '
    /^        env:$/ { env = 1; next }
    /^        [^ ]/ { env = 0 }
    env && $0 == "          AUDIT_OVERRIDE_REPORT: ${{ runner.temp }}/audit-override-report.md" { found = 1 }
    END { exit !found }
  ' || fail "$step does not receive the shared audit override report path"
done

override_case="${fixture}/override-case"
mkdir -p "${override_case}"
cd "$override_case"
# pnpm accepts comments on the heading and override, including a colon-space.
# Other sections can nest the same keys, but only overrides are checked.
printf '%s\n' 'allowBuilds:' '  vite@>=8.3.0 <8.3.7: true' 'overrides: # security fixes' \
  "  '@sveltejs/kit@<=2.70.1': ^2.70.2" '  glob@<=14.0.5: ^14.0.6' \
  '  vite@>=8.3.0 <8.3.7: "^8.3.7" # Fixed version: 8.3.7' '  vite: ^8.3.7' 'packageExtensions:' \
  '  vite@>=8.3.0 <8.3.7: {}' > pnpm-workspace.yaml
pnpm config get overrides --json >parsed-overrides.json || \
  fail "pinned pnpm rejected the commented workspace"
grep -Fq '"vite@>=8.3.0 <8.3.7": "^8.3.7"' parsed-overrides.json || \
  fail "pinned pnpm did not read the commented override"

audit_with() {
  printf '{"advisories":{"1":{"module_name":"%s","vulnerable_versions":"%s","severity":"critical","title":"Remote code execution","findings":[{"version":"8.3.5"}]}},"metadata":{}}' "$1" "$2"
}
report_file="${fixture}/override-report.md"

# An override pnpm skipped is named in the log, as a CI warning and in the report.
: > "$report_file"
PNPM_SUCCESS_OUTPUT="$(audit_with vite '>=8.3.0 <8.3.7')" \
  AUDIT_OVERRIDE_REPORT="$report_file" GITHUB_ACTIONS=true \
  report_unapplied_audit_overrides examples/svelte-kit >report-stdout.txt 2>report-stderr.txt || \
  fail "report_unapplied_audit_overrides failed instead of reporting"
grep -q 'examples/svelte-kit: The audit override "vite@>=8.3.0 <8.3.7: ^8.3.7" does not take effect: vite 8.3.5 is still installed' report-stderr.txt || \
  fail "a commented override pnpm skipped was not reported in the log"
[[ "$(cat "$PNPM_ARGS_FILE")" == 'audit --json --ignore-registry-errors' ]] || \
  fail "the re-audit used unexpected arguments"
[[ "$(wc -l < report-stderr.txt)" -eq 1 ]] || \
  fail "a non-override entry or an override without a range was reported"
grep -q '^::warning file=examples/svelte-kit/pnpm-workspace.yaml::' report-stdout.txt || \
  fail "an override pnpm skipped did not raise a CI warning"
grep -q '^- `examples/svelte-kit`: The audit override' "$report_file" || \
  fail "an override pnpm skipped was not added to the pull request report"

# A scoped package name is matched on the whole name.
: > "$report_file"
PNPM_SUCCESS_OUTPUT="$(audit_with @sveltejs/kit '<=2.70.1')" \
  AUDIT_OVERRIDE_REPORT="$report_file" \
  report_unapplied_audit_overrides example >scoped-stdout.txt 2>/dev/null
grep -q '@sveltejs/kit 8.3.5 is still installed' "$report_file" || \
  fail "a skipped override for a scoped package was not reported"

# An advisory for another package, or for another range of the same package,
# is not reported.
for advisory in "minimatch|<=11.0.7" "vite|>=7.0.0 <7.3.8"; do
  : > "$report_file"
  PNPM_SUCCESS_OUTPUT="$(audit_with "${advisory%%|*}" "${advisory#*|}")" \
    AUDIT_OVERRIDE_REPORT="$report_file" \
    report_unapplied_audit_overrides example 2>report-stderr.txt
  [ ! -s "$report_file" ] && [ ! -s report-stderr.txt ] || \
    fail "an override that took effect was reported (${advisory})"
done

# Large JSON must reach Node even when pnpm exits 1 because it found an advisory.
# Linux limits any single argument or environment value to about 128 KiB.
audit_with vite '>=8.3.0 <8.3.7' > large-audit.json
node -e 'process.stdout.write(" ".repeat(192 * 1024))' >> large-audit.json
PNPM_AUDIT_OUTPUT_FILE="$PWD/large-audit.json" GITHUB_ACTIONS='' \
  report_unapplied_audit_overrides example 2>large-audit-stderr.txt || \
  fail "a large re-audit stopped the bump"
grep -q 'does not take effect: vite 8.3.5 is still installed' large-audit-stderr.txt || \
  fail "a large re-audit lost the advisory"

# An audit that cannot run uses all three outputs and does not stop the bump.
: > "$report_file"
PNPM_SUCCESS_OUTPUT='not json' AUDIT_OVERRIDE_REPORT="$report_file" GITHUB_ACTIONS=true \
  report_unapplied_audit_overrides example >failed-audit-stdout.txt 2>failed-audit-stderr.txt || \
  fail "a failed re-audit stopped the bump"
grep -q '^::warning file=example/pnpm-workspace.yaml::The audit overrides could not be checked' failed-audit-stdout.txt || \
  fail "a failed re-audit did not raise a CI warning"
grep -q "^- \`example\`: The audit overrides could not be checked" "$report_file" || \
  fail "a failed re-audit was not added to the pull request report"
grep -q '^example: The audit overrides could not be checked' failed-audit-stderr.txt || \
  fail "a failed re-audit was not reported in the log"

# If pnpm cannot read the config, report it through the same outputs without
# attempting an audit or stopping the bump.
printf '%s\n' 'overrides: [' > pnpm-workspace.yaml
: > "$report_file"
AUDIT_OVERRIDE_REPORT="$report_file" GITHUB_ACTIONS=true \
  report_unapplied_audit_overrides example >failed-config-stdout.txt 2>failed-config-stderr.txt || \
  fail "a failed config lookup stopped the bump"
[[ "$(cat "$PNPM_ARGS_FILE")" == 'config get overrides --json' ]] || \
  fail "an example with unreadable overrides was audited"
config_failure='The audit overrides could not be checked because pnpm could not read the override configuration.'
grep -Fxq "example: $config_failure" failed-config-stderr.txt || \
  fail "a failed config lookup was not reported in the log"
grep -Fxq "::warning file=example/pnpm-workspace.yaml::$config_failure" failed-config-stdout.txt || \
  fail "a failed config lookup did not raise a CI warning"
grep -Fxq -- "- \`example\`: $config_failure" "$report_file" || \
  fail "a failed config lookup was not added to the pull request report"

# Without overrides there is nothing to audit or report.
for config in 'minimumReleaseAge: 0' 'overrides: {}'; do
  printf '%s\n' "$config" > pnpm-workspace.yaml
  rm -f "$PNPM_ARGS_FILE"
  : > "$report_file"
  AUDIT_OVERRIDE_REPORT="$report_file" GITHUB_ACTIONS=true \
    report_unapplied_audit_overrides example >no-overrides-stdout.txt 2>no-overrides-stderr.txt || \
    fail "an example without overrides failed ($config)"
  [[ "$(cat "$PNPM_ARGS_FILE")" == 'config get overrides --json' ]] || \
    fail "an example without overrides was audited ($config)"
  [ ! -s no-overrides-stdout.txt ] && [ ! -s no-overrides-stderr.txt ] && [ ! -s "$report_file" ] || \
    fail "an example without overrides produced a warning ($config)"
done
cd "$fixture"

# Run the actual workflow body through gh's --body-file interface, without
# contacting GitHub. The local runner temp directory also checks path quoting.
workflow_step "$update_workflow" 'Open the pull request' | awk '
  inside && NF && !/^          / { exit }
  inside { print substr($0, 11) }
  /^        run: \|$/ { inside = 1 }
' > open-pr.sh
cat > bin/gh <<'GH'
#!/bin/bash
set -eu
[ "$1" = pr ] && [ "$2" = create ] || exit 1
printf '%s\n' "$@" > "$RUNNER_TEMP/gh-args.txt"
while [ "$#" -gt 0 ]; do
  if [ "$1" = --body-file ]; then
    [[ "$2" == "$RUNNER_TEMP/"* && -s "$2" ]] || exit 1
    cp "$2" "$RUNNER_TEMP/submitted-pr-body.md"
    exit
  fi
  shift
done
exit 1
GH
chmod +x bin/gh
runner_temp="$fixture/runner temp"
mkdir "$runner_temp"
report_file="$runner_temp/audit-override-report.md"
submitted_body="$runner_temp/submitted-pr-body.md"

run_open_pr_step() {
  rm -f "$submitted_body" "$runner_temp/gh-args.txt"
  RUNNER_TEMP="$runner_temp" AUDIT_OVERRIDE_REPORT="$report_file" \
    VERSION=1.28.0 CURRENT=1.27.0 BRANCH=fixture-bump BASE=main \
    RUN_URL=https://example.invalid/run E2E_OUTCOME="$1" \
    bash -e open-pr.sh >open-pr-stdout.txt || fail "Open the pull request step failed"
  [ -s "$submitted_body" ] || fail "gh pr create did not receive a pull request body"
}

skipped_override='- `examples/svelte-kit`: The audit override does not take effect.'
unchecked_audit='- `examples/vue-composition-api`: The audit overrides could not be checked because the re-audit failed.'
printf '%s\n' "$skipped_override" "$unchecked_audit" > "$report_file"
run_open_pr_step success
grep -Fxq '## Security audit follow-up' "$submitted_body" || \
  fail "the submitted pull request body omitted the security audit follow-up"
for entry in "$skipped_override" "$unchecked_audit"; do
  grep -Fxq -- "$entry" "$submitted_body" || \
    fail "the submitted pull request body omitted the report entry: $entry"
done
if grep -Fxq -- '--draft' "$runner_temp/gh-args.txt"; then
  fail "passing e2e tests created a draft pull request"
fi

: > "$report_file"
run_open_pr_step failure
if grep -Fq 'Security audit follow-up' "$submitted_body"; then
  fail "an empty report added a security audit follow-up to the pull request body"
fi
grep -Fxq -- '--draft' "$runner_temp/gh-args.txt" && \
  grep -Fxq '## This draft needs a human' "$submitted_body" || \
  fail "failing e2e tests did not create a draft with recovery instructions"

echo "pnpm workflow checks passed"
