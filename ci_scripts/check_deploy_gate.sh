#!/usr/bin/env sh
# Copyright © 2026 Ping Identity Corporation

# Validate aggregate test results before aggregate publication. GitHub reports
# one matrix result: success means every architecture leg succeeded.
# RUN_SMOKE=false is the deliberate, dispatch-only smoke-test bypass.

smoke_result="${SMOKE_RESULT:-missing}"
integration_result="${INTEGRATION_RESULT:-missing}"
run_smoke="${RUN_SMOKE:-true}"
run_integration="${RUN_INTEGRATION:-false}"

if test "${run_smoke}" != "false" && test "${smoke_result}" != "success"; then
    echo "Deployment blocked: required smoke result is ${smoke_result}, not success."
    exit 1
fi

if test "${run_integration}" = "true" && test "${integration_result}" != "success"; then
    echo "Deployment blocked: requested integration result is ${integration_result}, not success."
    exit 1
fi

if test "${run_smoke}" = "false"; then
    echo "WARNING: explicit run_smoke=false bypass selected; deploying without smoke tests."
fi
if test "${run_integration}" != "true"; then
    echo "Integration tests not requested; skipped integration is allowed."
fi

echo "Deployment test gate passed."
exit 0
