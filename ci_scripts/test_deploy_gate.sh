#!/usr/bin/env sh
# Copyright © 2026 Ping Identity Corporation

# Execute the publication gate against representative GitHub job results and
# pin its placement between the build/test jobs and aggregate deployment.

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_dir=$(CDPATH='' cd -- "${script_dir}/.." && pwd)
workflow="${repo_dir}/.github/workflows/docker-builds-ci.yml"
temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/deploy-gate-test.XXXXXX") || exit 1
trap 'rm -rf "${temp_dir}"' EXIT HUP INT TERM

failures=0

run_case() {
    description="$1"
    expected="$2"
    case_run_smoke="$3"
    case_smoke_result="$4"
    case_run_integration="$5"
    case_integration_result="$6"

    if RUN_SMOKE="${case_run_smoke}" \
        SMOKE_RESULT="${case_smoke_result}" \
        RUN_INTEGRATION="${case_run_integration}" \
        INTEGRATION_RESULT="${case_integration_result}" \
        "${script_dir}/check_deploy_gate.sh" > "${temp_dir}/output" 2>&1; then
        actual=pass
    else
        actual=fail
    fi

    if test "${actual}" = "${expected}"; then
        echo "PASS: ${description}"
    else
        echo "FAIL: ${description} (expected ${expected}, got ${actual})"
        cat "${temp_dir}/output"
        failures=$((failures + 1))
    fi
}

run_case "all required tests pass" pass true success true success
run_case "smoke failure blocks deployment" fail true failure true success
run_case "cancelled smoke blocks deployment" fail true cancelled false skipped
run_case "requested integration failure blocks deployment" fail true success true failure
run_case "disabled integration allows deployment" pass true success false skipped
run_case "requested but skipped integration blocks deployment" fail true success true skipped
run_case "explicit smoke bypass allows deployment" pass false skipped false skipped
run_case "smoke bypass does not bypass requested integration" fail false skipped true failure

assert_workflow_contains() {
    text="$1"
    if ! grep -F "${text}" "${workflow}" > /dev/null; then
        echo "FAIL: workflow does not contain: ${text}"
        failures=$((failures + 1))
    fi
}

assert_workflow_contains "    needs: [select, build, smoke, integration]"
assert_workflow_contains "        run: ci_scripts/check_deploy_gate.sh"
assert_workflow_contains "    needs: [select, deploy-gate]"

if test "${failures}" -ne 0; then
    echo "${failures} deployment gate test(s) failed."
    exit 1
fi

echo "All deployment gate tests passed."
exit 0
