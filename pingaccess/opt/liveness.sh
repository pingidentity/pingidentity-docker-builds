#!/usr/bin/env sh
# Copyright © 2026 Ping Identity Corporation

# Admin-side liveness is unauthenticated (PF-parity): the /tmp/ready file,
# written by 80-post-start.sh only after the post-start chain (heartbeat wait,
# import/default-cluster setup) completed, gates the check; then the
# unauthenticated heartbeat endpoint on the admin port signals that the admin
# runtime is serving. The admin API used to be probed with an authenticated
# curl, but gating liveness on credential state is an anti-pattern: any
# out-of-band password rotation made the probe 401 -> kubelet kill -> restart
# loop. This also removes the image-side runtime dependency on
# PING_IDENTITY_PASSWORD.
#
# The private admin port override is honored the same way the hooks
# (83-change-password.sh, 81-after-start-process.sh, 51-add-engine.sh) honor
# it; a plain heartbeat works on both ports.
case "${OPERATIONAL_MODE}" in
    "CLUSTERED_CONSOLE" | "STANDALONE")
        # Check for empty ready file created by the 80-post-start hooks when PA is considered ready. If not present, fail health check.
        if ! test -f /tmp/ready; then
            exit 1
        fi
        _pa_admin_port="${PA_ADMIN_PORT}"
        test -n "${PA_ADMIN_PRIVATE_PORT_HTTPS}" && _pa_admin_port="${PA_ADMIN_PRIVATE_PORT_HTTPS}"
        curl -sS -o /dev/null -k "https://127.0.0.1:${_pa_admin_port}/pa/heartbeat.ping"
        if test ${?} -ne 0; then
            # the health check must return 0 for healthy, 1 otherwise
            # but not any other code so we catch the curl return code and
            # change any non-zero code to 1
            # https://docs.docker.com/engine/reference/builder/#healthcheck
            exit 1
        fi
        # curl succeeded, signal healthy
        exit 0
        ;;
    "CLUSTERED_ENGINE" | "CLUSTERED_CONSOLE_REPLICA")
        curl -sS -o /dev/null -k "https://127.0.0.1:${PA_ENGINE_PORT}/pa/heartbeat.ping"
        # ^ this will succeed if PA has not been configured to a port other than the default
        if test ${?} -ne 0; then
            # if the default failed, we try on the custom port
            curl -sS -o /dev/null -k "https://127.0.0.1:${HTTPS_PORT}/pa/heartbeat.ping"
            # ^ this will succeed if PA has been customized to listen to ${HTTPS_PORT}
            if test ${?} -ne 0; then
                # the health check must return 0 for healthy, 1 otherwise
                # but not any other code so we catch the curl return code and
                # change any non-zero code to 1
                # https://docs.docker.com/engine/reference/builder/#healthcheck
                exit 1
            fi
        fi
        # curl succeeded, signal healthy
        exit 0
        ;;
    *)
        # OPERATIONAL_MODE/PA_RUN_PA_OPERATIONAL_MODE is unset or an invalid value. Return unsuccessful on health check by default.
        echo "Error: OPERATIONAL_MODE or PA_RUN_PA_OPERATIONAL_MODE (for PA 7.3+) are either unset or an invalid value. OPERATIONAL_MODE: ${OPERATIONAL_MODE}, PA_RUN_PA_OPERATIONAL_MODE: ${PA_RUN_PA_OPERATIONAL_MODE})"
        exit 1
        ;;
esac
