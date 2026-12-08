#!/usr/bin/env sh
# Copyright © 2026 Ping Identity Corporation

# shellcheck source=../../../../runtime/common/staging/hooks/pingcommon.lib.sh
. "${HOOKS_DIR}/pingcommon.lib.sh"

# Resolve the administrator password from PING_IDENTITY_PASSWORD or
# PING_IDENTITY_PASSWORD_FILE (no image default).
_pa_admin_password="$(get_value PING_IDENTITY_PASSWORD true)"

pingaccess_private_port=${PA_ADMIN_PORT}
test -n "${PA_ADMIN_PRIVATE_PORT_HTTPS}" && pingaccess_private_port=${PA_ADMIN_PRIVATE_PORT_HTTPS}

pingaccess_api_out=$(mktemp)

# Agree to the EULA for the administrator
accept_administrator_eula() {
    test -z "${1}" && container_failure 83 "ERROR: The function accept_administrator_eula requires a password."
    echo "INFO: Accepting end user license agreement. PING_IDENTITY_ACCEPT_EULA = ${PING_IDENTITY_ACCEPT_EULA}"

    # Toggle on debug logging if DEBUG=true is set
    start_debug_logging
    https_result_code=$(
        curl \
            --insecure \
            --silent \
            --show-error \
            --write-out '%{http_code}' \
            --request PUT \
            --write-out '%{http_code}' \
            --user "${ROOT_USER}:${1}" \
            --output "${pingaccess_api_out}" \
            --header "X-Xsrf-Header: PingAccess" \
            --data '{ "email": null, "slaAccepted": true, "firstLogin": false, "showTutorial": false,"username": "'"${ROOT_USER}"'"}' \
            "https://localhost:${pingaccess_private_port}/pa-admin-api/v3/users/1" \
            2> /dev/null
    )
    # Toggle off debug logging
    stop_debug_logging

    if test "${https_result_code}" != "200"; then
        cat "${pingaccess_api_out}"
        container_failure 83 "ERROR: Could not accept End User License Agreement"
    fi
}

# Toggle on debug logging if DEBUG=true is set
start_debug_logging
# Make an attempt to authenticate with the user-provided administrator password
https_result_code=$(
    curl \
        --insecure \
        --silent \
        --write-out '%{http_code}' \
        --output "${pingaccess_api_out}" \
        --request GET \
        --user "${ROOT_USER}:${_pa_admin_password}" \
        -H "X-Xsrf-Header: PingAccess" \
        "https://localhost:${pingaccess_private_port}/pa-admin-api/v3/users/1" \
        2> /dev/null
)
# Toggle off debug logging
stop_debug_logging

# Check to see if the user-provided administrator password authenticated correctly.
# If so, make sure the EULA is accepted.
if test "${https_result_code}" = "200"; then
    slaAccepted="$(jq -r '.slaAccepted' "${pingaccess_api_out}")"
    if test "${slaAccepted}" != "true"; then
        # Accepted the EULA
        accept_administrator_eula "${_pa_admin_password}"
    fi
else # Else attempt to authenticate with the default initial administrator password
    # Toggle on debug logging if DEBUG=true is set
    start_debug_logging
    https_result_code=$(
        curl \
            --insecure \
            --silent \
            --write-out '%{http_code}' \
            --output "${pingaccess_api_out}" \
            --request GET \
            --user "${ROOT_USER}:${PA_ADMIN_PASSWORD_INITIAL}" \
            --header "X-Xsrf-Header: PingAccess" \
            "https://localhost:${pingaccess_private_port}/pa-admin-api/v3/users/1" \
            2> /dev/null
    )
    # Toggle off debug logging
    stop_debug_logging

    # Check to see if the default initial administrator password authenticated correctly.
    # If so, accept the EULA and change the administrator password.
    if test "${https_result_code}" = "200"; then
        # Accepted the EULA
        accept_administrator_eula "${PA_ADMIN_PASSWORD_INITIAL}"

        # Change the administrator password
        if test -n "${_pa_admin_password}"; then
            echo "INFO: Changing administrator password"

            # Toggle on debug logging if DEBUG=true is set
            start_debug_logging
            https_result_code=$(
                curl \
                    --insecure \
                    --silent \
                    --write-out '%{http_code}' \
                    --output "${pingaccess_api_out}" \
                    --request PUT \
                    --user "${ROOT_USER}:${PA_ADMIN_PASSWORD_INITIAL}" \
                    --header "X-Xsrf-Header: PingAccess" \
                    --data '{"currentPassword": "'"${PA_ADMIN_PASSWORD_INITIAL}"'","newPassword": "'"${_pa_admin_password}"'"}' \
                    "https://localhost:${pingaccess_private_port}/pa-admin-api/v3/users/1/password" \
                    2> /dev/null
            )
            # Toggle off debug logging
            stop_debug_logging

            if test "${https_result_code}" != "200"; then
                cat "${pingaccess_api_out}"
                container_failure 83 "ERROR: Administrator password change not accepted"
            fi
        else
            container_failure 83 "ERROR: PING_IDENTITY_PASSWORD is not defined"
        fi
    else # Neither PING_IDENTITY_PASSWORD nor the image's first-boot default authenticated. This is an error state.
        container_failure 83 "ERROR: No valid administrator password found. Set PING_IDENTITY_PASSWORD (or PING_IDENTITY_PASSWORD_FILE) to the desired administrator password - the image ships no default administrator credential (PA_ADMIN_PASSWORD_INITIAL is only the fixed product first-boot handle hook 83 rotates from, not a configurable credential). If this is not a fresh install, the prior administrator password differs from PING_IDENTITY_PASSWORD - supply the matching value or re-provision the instance."
    fi
fi

rm -f "${pingaccess_api_out}"

exit 0
