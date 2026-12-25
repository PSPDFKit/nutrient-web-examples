#!/bin/bash

# These helpers back scripts that run npm inside the npm-based examples below
# the root pnpm pin. Corepack applies that pin to every directory under the
# root and, with its strict npm shim enabled, would reject those npm calls.
export COREPACK_ENABLE_STRICT=0

# pnpm 11 applies its minimum release age to every lockfile entry during
# install, not only while resolving new versions. All scripts must use the same
# policy so a lockfile written by the audit or update script remains installable
# in CI. The opt-out also avoids tracked minimumReleaseAgeExclude entries.
export pnpm_config_minimum_release_age=0

require_local_pnpm_workspace() {
  local example="${1:-The current directory}"

  if [ ! -f "pnpm-workspace.yaml" ]; then
    echo "${example} has a pnpm-lock.yaml but no sibling pnpm-workspace.yaml; refusing to use an ancestor workspace." >&2
    return 1
  fi
}

run_pnpm_command_quietly() {
  local output
  local status=0

  output=$(pnpm "$@" 2>&1) || status=$?
  if (( status != 0 )); then
    printf '%s\n' "$output" >&2
    return "$status"
  fi
  if [ -n "$output" ]; then
    printf '%s\n' "$output"
  fi
}

run_pnpm_audit_fix() {
  local before
  local status=0

  before="$(mktemp)"
  cp pnpm-workspace.yaml "${before}"

  # A successful fix exits zero even when the initial audit found advisories.
  # Preserve every real pnpm failure instead of hiding bad flags, registry
  # failures, or an unwritable workspace file.
  run_pnpm_command_quietly audit --fix=override --ignore-registry-errors || status=$?

  if (( status == 0 )); then
    drop_unpublished_overrides "${before}" || status=$?
  fi

  rm -f "${before}"
  return "${status}"
}

# pnpm audit --fix=override pins the first patched version an advisory names,
# whether or not that version was ever published. For the 1.25.0 bump it wrote
# deepmerge@^4.3.2 into examples/svelte-kit although deepmerge stops at 4.3.1,
# so the install that follows failed and stopped the bump for every example
# after it. Drop each override the fix just added that no published version
# satisfies, and say so. A registry error keeps the override, so a network
# failure never removes a real fix.
drop_unpublished_overrides() {
  local before=$1
  local line entry key value name matches

  while IFS= read -r line; do
    entry="${line#"${line%%[![:space:]]*}"}"
    key="${entry%: *}"
    value="${entry##*: }"
    key="${key//[\"\']/}"
    value="${value//[\"\']/}"

    # The key is a package name with an optional version range, and a scoped
    # name starts with its own @.
    if [[ "${key}" == @* ]]; then
      name="${key:1}"
      name="@${name%%@*}"
    else
      name="${key%%@*}"
    fi

    # npm answers a range nothing satisfies with E404 "No match found for
    # version", which is the case to drop. Any other failure, such as an
    # unreachable registry, keeps the override.
    if matches="$(npm view "${name}@${value}" version 2>&1)"; then
      if [ -n "${matches}" ]; then
        continue
      fi
    elif ! grep -q "No match found for version" <<< "${matches}"; then
      echo "Could not look up ${name}@${value}; keeping the override for ${key}." >&2
      continue
    fi

    echo "No published ${name} matches ${value}; dropping the audit override for ${key}." >&2
    grep -vxF -- "${line}" pnpm-workspace.yaml > pnpm-workspace.yaml.tmp
    mv pnpm-workspace.yaml.tmp pnpm-workspace.yaml
  done < <(grep -vxF -f "${before}" pnpm-workspace.yaml | grep -E '^[[:space:]]+[^[:space:]#].*: ' || true)
}

run_pnpm_install_quietly() {
  # pnpm 11 fails when it encounters an unapproved dependency build. Keep the
  # successful output quiet, but print the complete failure before propagating it.
  run_pnpm_command_quietly install "$@"
}

# In the 1.28.0 bump, examples/svelte-kit still resolved vulnerable vite 8.3.5
# after pnpm added an override for the advisory's range. Run this after the
# post-fix install to report overrides whose advisories are still present,
# whether the overrides are new or from an earlier bump. If the config lookup
# or re-audit fails, report that the overrides were not checked. These checks
# do not stop the bump. In CI, raise a workflow warning. When
# AUDIT_OVERRIDE_REPORT is set, also add a line to the pull request report.
report_unapplied_audit_overrides() {
  local example="${1:-The current directory}"
  local overrides audit_json messages message

  if ! overrides="$(pnpm config get overrides --json 2>/dev/null)"; then
    messages="The audit overrides could not be checked because pnpm could not read the override configuration."
  elif [ -z "${overrides}" ]; then
    return 0
  else
    # pnpm audit exits nonzero whenever it finds an advisory, so only the parse
    # below decides whether the audit worked.
    audit_json="$(pnpm audit --json --ignore-registry-errors 2>/dev/null || true)"

    # Pass the audit through stdin and the overrides through descriptor 3 to
    # avoid Linux's size limit on a single environment value.
    if ! messages="$(node -e '
      const { readFileSync } = require("node:fs");
      const audit = JSON.parse(readFileSync(0, "utf8"));
      if (!audit || typeof audit.advisories !== "object") throw new Error("no advisories");
      const advisories = Object.values(audit.advisories);
      const overrides = JSON.parse(readFileSync(3, "utf8"));
      for (const [key, value] of Object.entries(overrides)) {
        // A scoped name starts with its own @, so look for the next one.
        const at = key.indexOf("@", key.startsWith("@") ? 1 : 0);
        // An override without a range applies to every version, so pnpm never
        // skips it. Only a range override can silently do nothing.
        if (at === -1) continue;
        const name = key.slice(0, at);
        const range = key.slice(at + 1);
        for (const advisory of advisories) {
          if (advisory.module_name !== name || advisory.vulnerable_versions !== range) continue;
          const versions = [...new Set((advisory.findings || []).map((f) => f.version))].join(", ");
          console.log(
            `The audit override "${key}: ${value}" does not take effect: ${name} ${versions} is still installed and still has the ${advisory.severity} advisory "${advisory.title}".`,
          );
        }
      }
    ' 3<<< "${overrides}" <<< "${audit_json}" 2>/dev/null)"; then
      messages="The audit overrides could not be checked because the re-audit failed."
    fi
  fi

  while IFS= read -r message; do
    [ -n "${message}" ] || continue
    echo "${example}: ${message}" >&2
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      echo "::warning file=${example}/pnpm-workspace.yaml::${message}"
    fi
    if [ -n "${AUDIT_OVERRIDE_REPORT:-}" ]; then
      echo "- \`${example}\`: ${message}" >> "${AUDIT_OVERRIDE_REPORT}"
    fi
  done <<< "${messages}"
}
