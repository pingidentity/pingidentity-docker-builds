#!/usr/bin/env bash
# Copyright © 2026 Ping Identity Corporation

# Mirror a validated EMU source ref to the public repository. Callers supply
# SOURCE_REF (master or a numeric release tag), PUBLIC_REPOSITORY, and
# MIRROR_TOKEN (a scoped GitHub App installation token).
# MIRROR_DRY_RUN=true performs the push negotiation and source validation only.

SCRIPT_DIR="$(
    cd "$(dirname "${0}")" || exit 97
    pwd
)"
# shellcheck source=./ci_tools.lib.sh
. "${SCRIPT_DIR}/ci_tools.lib.sh"
# Do not expose the installation token through ci_tools.lib.sh's VERBOSE tracing.
set +x

test -z "${PUBLIC_REPOSITORY}" && echo_red "PUBLIC_REPOSITORY is required" && exit 1
test -z "${MIRROR_TOKEN}" && echo_red "MIRROR_TOKEN is required" && exit 1
# shellcheck disable=SC2153 # Required input is supplied by the workflow environment.
test -z "${SOURCE_REF}" && echo_red "SOURCE_REF is required" && exit 1
source_name="${SOURCE_REF}"

case "${source_name}" in
    master)
        source_ref="refs/heads/master"
        ;;
    [0-9][0-9][0-9][0-9]*)
        source_ref="refs/tags/${source_name}"
        ;;
    *)
        echo_red "SOURCE_REF must be master or a four-digit release tag: ${source_name}"
        exit 1
        ;;
esac

git rev-parse --verify "${source_ref}" > /dev/null || exit 1
source_sha=$(git rev-parse "${source_ref}")

# Scope the App credential only to the public endpoint.
git remote remove public 2> /dev/null || true
git remote add public "https://github.com/${PUBLIC_REPOSITORY}.git"
git config --local --unset-all http.https://github.com/.extraheader 2> /dev/null || true
# base64 -w0 is GNU-specific; tr keeps this portable for local validation.
auth_header=$(printf 'x-access-token:%s' "${MIRROR_TOKEN}" | base64 | tr -d '\n')
git config --local http.https://github.com/.extraheader "AUTHORIZATION: basic ${auth_header}"
unset auth_header MIRROR_TOKEN
header_count=$(git config --includes --get-all http.https://github.com/.extraheader | wc -l | tr -d ' ')
test "${header_count}" != "1" && echo_red "Expected exactly one public authorization header; found ${header_count}" && exit 1

push_refs="${source_ref}:${source_ref}"
test "${source_name}" != "master" && push_refs="${push_refs} refs/remotes/origin/master:refs/heads/master"

test "${MIRROR_DRY_RUN}" = "true" && dry_run="--dry-run" || dry_run=""

# Do not force: public history is append-only and release tags are immutable.
# shellcheck disable=SC2086 # Explicit refspec list plus the optional dry-run flag.
git push ${dry_run} --atomic public ${push_refs} || exit $?

test "${MIRROR_DRY_RUN}" = "true" && test "${source_name}" = "master" && exit 0

# Compare object IDs, not ancestry. For annotated tags this also verifies that
# the original signed tag object, rather than a recreated tag, was published.
verify_ref() {
    expected="${2}"
    actual=$(git ls-remote --exit-code public "${1}" | awk 'NR == 1 { print $1 }') || return 1
    if test "${actual}" != "${expected}"; then
        echo_red "${1} mismatch: expected ${expected}, found ${actual}"
        return 1
    fi
    echo "${1}: ${actual}"
}

if test "${MIRROR_DRY_RUN}" != "true"; then
    verify_ref "${source_ref}" "${source_sha}" || exit 1
    if test "${source_name}" != "master"; then
        master_sha=$(git rev-parse refs/remotes/origin/master)
        verify_ref refs/heads/master "${master_sha}" || exit 1
    fi
else
    git ls-remote --exit-code public refs/heads/master || exit 1
fi
