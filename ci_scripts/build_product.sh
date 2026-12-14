#!/usr/bin/env bash
# Copyright © 2026 Ping Identity Corporation

#
# Ping Identity DevOps - CI scripts
#
# This script builds the product images
#
test "${VERBOSE}" = "true" && set -x

#
# Usage printing function
#
usage() {
    test -n "${*}" && echo "${*}"
    cat << END_USAGE
Usage: ${0} {options}
    where {options} include:
    -p, --product
        The name of the product for which to build a docker image
    -s, --shim
        the name of the operating system for which to build a docker image
    -j, --jvm
        the id of the jvm to build
    -v, --version
        the version of the product for which to build a docker image
        this setting overrides the versions in the version file of the target product
    --dry-run
        does everything except actually call the docker command and prints it instead
    --fail-fast
        exit and report failure when an error occurs
    --no-cache
        no docker cache
    --snapshot
        create snapshot image
    --verbose-build
        verbose docker build not using docker buildkit
    --help
        Display general usage information
END_USAGE
    exit 99
}

# export PING_IDENTITY_SNAPSHOT=--snapshot to trigger snapshot build
DOCKER_BUILDKIT=1
# noCache from DOCKER_BUILD_CACHE (e.g. --no-cache) or the --no-cache flag;
# progress from --verbose-build. Words split into the build-arg array below.
noCache=" ${DOCKER_BUILD_CACHE}"
progress=""
while ! test -z "${1}"; do
    case "${1}" in
        -p | --product)
            shift
            test -z "${1}" && usage "You must provide a product to build"
            productToBuild="${1}"
            ;;
        -s | --shim)
            shift
            test -z "${1}" && usage "You must provide an OS Shim"
            shimsToBuild="${shimsToBuild:+${shimsToBuild} }${1}"
            ;;
        -j | --jvm)
            shift
            test -z "${1}" && usage "You must provide a JVM id"
            jvmsToBuild="${jvmsToBuild:+${jvmsToBuild} }${1}"
            ;;
        -v | --version)
            shift
            test -z "${1}" && usage "You must provide a version to build"
            versionsToBuild="${versionsToBuild:+${versionsToBuild} }${1}"
            ;;
        --no-cache)
            noCache="--no-cache"
            ;;
        --verbose-build)
            progress="--progress plain"
            ;;
        --dry-run)
            dryRun="echo"
            ;;
        --fail-fast)
            failFast=true
            ;;
        --snapshot)
            PING_IDENTITY_SNAPSHOT="--snapshot"
            export PING_IDENTITY_SNAPSHOT
            ;;
        --help)
            usage
            ;;
        *)
            usage "Unrecognized option"
            ;;
    esac
    shift
done

if test -z "${productToBuild}"; then
    echo "You must specify a product name to build, for example pingfederate or pingcentral"
    usage
fi

if test -z "${CI_COMMIT_REF_NAME}"; then
    CI_PROJECT_DIR="$(
        cd "$(dirname "${0}")/.." || exit 97
        pwd
    )"
    test -z "${CI_PROJECT_DIR}" && echo "Invalid call to dirname ${0}" && exit 97
fi
CI_SCRIPTS_DIR="${CI_PROJECT_DIR:-.}/ci_scripts"
# shellcheck source=./ci_tools.lib.sh
. "${CI_SCRIPTS_DIR}/ci_tools.lib.sh"
# shellcheck source=./cosign_sign.sh
. "${CI_SCRIPTS_DIR}/cosign_sign.sh"

# Handle snapshot pipeline logic and requirements
if test -n "${PING_IDENTITY_SNAPSHOT}"; then
    case "${productToBuild}" in
        pingaccess)
            snapshot_url="${SNAPSHOT_ARTIFACTORY_URL}"
            ;;
        pingcentral)
            snapshot_url="${SNAPSHOT_PINGCENTRAL_URL}"
            ;;
        pingfederate)
            snapshot_url="${SNAPSHOT_BLD_FED_URL}"
            ;;
        pingdelegator)
            snapshot_url="${SNAPSHOT_DELEGATOR_URL}"
            ;;
        pingauthorize | pingauthorizepap | pingdataconsole | pingdatasync | pingdirectory | pingdirectoryproxy)
            snapshot_url="${SNAPSHOT_NEXUS_URL}"
            ;;
        *)
            echo "Snapshot not supported"
            exit 0
            ;;
    esac
fi

# Handle versions to build and shims to build for snapshot images
if test -z "${versionsToBuild}"; then
    if test -n "${PING_IDENTITY_SNAPSHOT}"; then
        versionsToBuild=$(_getLatestSnapshotVersionForProduct "${productToBuild}")
        latestVersion=$(_getLatestVersionForProduct "${productToBuild}")
        if test -z "${shimsToBuild}"; then
            shimsToBuild=$(_getShimsToBuildForProductVersion "${productToBuild}" "${latestVersion}")
        fi
    else
        versionsToBuild=$(_getAllVersionsToBuildForProduct "${productToBuild}")
    fi
fi

# result table header
_resultsFile="${TMPDIR:-/tmp}/$$.results"
_reportPattern='%-23s| %-20s| %-20s| %-10s| %10s| %7s'

# Add header to results file
printf ' %-24s| %-20s| %-20s| %-10s| %10s| %7s\n' "PRODUCT" "VERSION" "SHIM" "JDK" "DURATION" "RESULT" > "${_resultsFile}"
_totalStart=$(date '+%s')

_date=$(date +"%y%m%d")

returnCode=0

# Check if the given dryRun executes successfully.
# No eval: dry-run prints, otherwise runs directly. Callers that need word
# splitting pass pre-split args (see the docker image cleanups below).
exec_cmd_or_fail() {
    if test -n "${dryRun}"; then
        echo "${*}"
        return 0
    fi
    "${@}"
    result_code=${?}
    if test ${result_code} -ne 0; then
        echo_red "The following command resulted in an error: ${*}"
        returnCode=${result_code}
        _result=FAIL
        if test -n "${failFast}"; then
            exit ${result_code}
        fi
    fi
}

for _version in ${versionsToBuild}; do
    # if the list of shims was not provided as arguments, get the list from the versions file
    if test -z "${shimsToBuild}"; then
        _shimsToBuild=$(_getShimsToBuildForProductVersion "${productToBuild}" "${_version}")
    else
        _shimsToBuild=${shimsToBuild}
    fi

    _buildVersion="${_version}"

    # Check if a file named product.zip is present within the product directory.
    # If so, use a different buildVersion to differentiate the build from regular
    # builds that source from Artifactory. It is up to the product specific
    # Dockerfile to copy the product.zip into the build container.
    _overrideProductFile="${productToBuild}/tmp/product.zip"
    if test -f "${_overrideProductFile}"; then
        banner "Using file system location ${_overrideProductFile}"
        _buildVersion="${_version}-fsoverride"
    fi

    # In the snapshot pipeline, provide the latest version in the product's version.json
    # for the dependency check, as the snapshot version is not present in the versions.json
    if test -n "${PING_IDENTITY_SNAPSHOT}"; then
        dependency_check_version="${latestVersion}"
    else
        dependency_check_version="${_version}"
    fi
    _dependencies=$(_getDependenciesForProductVersion "${productToBuild}" "${dependency_check_version}")

    # iterate over the shims (default to alpine)
    for _shim in ${_shimsToBuild:-alpine}; do
        _start=$(date '+%s')
        _shimLongTag=$(_getLongTag "${_shim}")
        if test -z "${jvmsToBuild}"; then
            # Handle jvms to build for snapshot images
            if test -n "${PING_IDENTITY_SNAPSHOT}"; then
                _jvmsToBuild=$(_getJVMsToBuildForProductVersionShim "${productToBuild}" "${latestVersion}" "${_shim}")
            else
                _jvmsToBuild=$(_getJVMsToBuildForProductVersionShim "${productToBuild}" "${_version}" "${_shim}")
            fi
        else
            _jvmsToBuild=${jvmsToBuild}
        fi

        for _jvm in ${_jvmsToBuild}; do
            fullTag="${_buildVersion}-${_shimLongTag}-${_jvm}-${CI_TAG}-${ARCH}"
            imageVersion="${_buildVersion}-${_shimLongTag}-${_jvm}"
            licenseVersion="$(_getLicenseVersion "${_version}")"

            # Resolve the Ping-provided base image args for this jvm id. Fail-fast
            # on any unmapped id: a product must not silently build without its
            # base image.
            _base_image=""
            _java_link=""
            _base_stop=$(date '+%s')
            _base_duration=$((_base_stop - _start))
            if ! _base_image="$(_getBaseImageForJVM "${_jvm}")" ||
                ! _java_link="$(_getJavaLinkForJVM "${_jvm}")"; then
                echo_red "ERROR: No base image mapping for jvm ID ${_jvm}; refusing to build ${productToBuild} ${_buildVersion} ${_shim} without it."
                _result=FAIL
                append_status "${_resultsFile}" "${_result}" "${_reportPattern}" "${productToBuild}" "${_buildVersion}" "${_shim}" "${_jvm}" "${_base_duration}" "${_result}"
                exit 1
            fi

            _image="${FOUNDATION_REGISTRY}/${productToBuild}:${fullTag}"
            # No eval: values pass through as quoted array elements, so shell
            # metacharacters in branch-derived strings (CI_TAG embeds the branch
            # name) are inert. dry-run prints the command instead of running it.
            _buildArgs=(-t "${_image}")
            _sbom_artifact=""
            _sbom_archive=""
            if test "${PRODUCT_SBOM_ENABLED:-false}" = "true"; then
                # Reuse BuildKit's native scanner (no Syft CLI/runtime install).
                # Keep the established image export and add an OCI export only
                # long enough to extract the genuine per-arch SPDX predicate.
                _sbom_output_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/product-sbom"
                _sbom_artifact="${_sbom_output_dir}/${productToBuild}-${_buildVersion}-${_shimLongTag}-${_jvm}-${ARCH}.json"
                _sbom_archive="${_sbom_output_dir}/oci/${productToBuild}-${_buildVersion}-${_shimLongTag}-${_jvm}-${ARCH}.tar"
                mkdir -p "$(dirname "${_sbom_archive}")" || exit 1
                _sbom_generator="${PRODUCT_SBOM_GENERATOR:-docker.io/docker/buildkit-syft-scanner:stable-1@sha256:a190379321cf51fba8c284a1834555b55e7bf58d577d574db23370461defc430}"
                _buildArgs+=(
                    --sbom "generator=${_sbom_generator}"
                    --output type=docker
                    --output "type=oci,dest=${_sbom_archive}"
                )
            fi
            # progress/noCache are one-or-more single-word docker options; split
            # them into the array (DOCKER_BUILD_CACHE may hold multiple tokens).
            # shellcheck disable=SC2206
            for _progress_word in ${progress}; do
                _buildArgs+=("${_progress_word}")
            done
            # shellcheck disable=SC2206
            for _no_cache_word in ${noCache}; do
                _buildArgs+=("${_no_cache_word}")
            done
            _buildArgs+=(
                --build-arg PRODUCT="${productToBuild}"
                --build-arg DEPS="${DEPS_REGISTRY}"
                --build-arg ARTIFACTORY_URL="${ARTIFACTORY_URL}"
                --build-arg JVM="${_jvm}"
                --build-arg ARCH="${ARCH}"
                --build-arg VERSION="${_buildVersion}"
                --build-arg DATE="${_date}"
                --build-arg IMAGE_VERSION="${imageVersion}"
                --build-arg IMAGE_GIT_REV="${GIT_REV_MED}"
                --build-arg LICENSE_VERSION="${licenseVersion}"
            )
            test -n "${_base_image}" && _buildArgs+=(--build-arg BASE_IMAGE="${_base_image}")
            test -n "${_java_link}" && _buildArgs+=(--build-arg JAVA_LINK="${_java_link}")
            test -n "${VERBOSE}" && _buildArgs+=(--build-arg VERBOSE="true")
            test -n "${PING_IDENTITY_SNAPSHOT}" && _buildArgs+=(--build-arg SNAPSHOT_URL="${snapshot_url}")
            # BuildKit resolves generators itself and ignores Docker CLI --config.
            # Use the already-authenticated Hub config for the native SBOM scanner;
            # subsequent ECR pushes continue to use the default registry config.
            _buildEnv=(env "DOCKER_BUILDKIT=${DOCKER_BUILDKIT}")
            # docker_config_hub_dir is initialized by ci_tools.lib.sh.
            # shellcheck disable=SC2154
            test -n "${_sbom_artifact}" && _buildEnv+=("DOCKER_CONFIG=${docker_config_hub_dir}")
            # Word-split is expected behavior for $_dependencies (list of
            # --build-arg tokens). Disable shellcheck.
            # shellcheck disable=SC2086
            ${dryRun} "${_buildEnv[@]}" docker image build \
                "${_buildArgs[@]}" \
                ${_dependencies} \
                -f "${CI_PROJECT_DIR}/${productToBuild}/Dockerfile" \
                "${CI_PROJECT_DIR}"

            _returnCode=${?}
            _stop=$(date '+%s')
            _duration=$((_stop - _start))
            if test ${_returnCode} -ne 0; then
                returnCode=${_returnCode}
                _result=FAIL
                if test -n "${failFast}"; then
                    banner "Build break for ${productToBuild} on ${_shim} for version ${_buildVersion}"
                    exit ${_returnCode}
                fi
            else
                _result=PASS
                if test -z "${IS_LOCAL_BUILD}"; then
                    exec_cmd_or_fail docker push "${_image}"
                    if test -n "${_sbom_artifact}"; then
                        test -z "${CI_COMMIT_SHA}" && echo_red "CI_COMMIT_SHA is required for SBOM provenance" && exit 1
                        "${CI_SCRIPTS_DIR}/product_sbom.sh" export \
                            --archive "${_sbom_archive}" \
                            --output "${_sbom_artifact}" \
                            --arch "${ARCH}" \
                            --source-image "${_image}" \
                            --source-revision "${CI_COMMIT_SHA}" \
                            --build-revision "${GIT_REV_MED}" || exit 1
                        rm -f "${_sbom_archive}"
                    fi
                    if test -n "${PING_IDENTITY_SNAPSHOT}" && test "${_jvm}" = "al25"; then
                        _snap_date="$(date "+%m%d%Y")"
                        exec_cmd_or_fail docker tag "${_image}" "${FOUNDATION_REGISTRY}/${productToBuild}:latest-${ARCH}-${_snap_date}"
                        exec_cmd_or_fail docker push "${FOUNDATION_REGISTRY}/${productToBuild}:latest-${ARCH}-${_snap_date}"
                        # docker_config_default_dir is set by ci_tools.lib.sh (sourced above).
                        # shellcheck disable=SC2154
                        cosign_sign_image "${FOUNDATION_REGISTRY}/${productToBuild}:latest-${ARCH}-${_snap_date}" "${docker_config_default_dir}" || exit 1
                        exec_cmd_or_fail docker image rm -f "${FOUNDATION_REGISTRY}/${productToBuild}:latest-${ARCH}-${_snap_date}"
                        exec_cmd_or_fail docker tag "${_image}" "${FOUNDATION_REGISTRY}/${productToBuild}:${_version}-${ARCH}-${_snap_date}"
                        exec_cmd_or_fail docker push "${FOUNDATION_REGISTRY}/${productToBuild}:${_version}-${ARCH}-${_snap_date}"
                        cosign_sign_image "${FOUNDATION_REGISTRY}/${productToBuild}:${_version}-${ARCH}-${_snap_date}" "${docker_config_default_dir}" || exit 1
                        exec_cmd_or_fail docker image rm -f "${FOUNDATION_REGISTRY}/${productToBuild}:${_version}-${ARCH}-${_snap_date}"
                        if test "${ARCH}" = "x86_64"; then
                            exec_cmd_or_fail docker tag "${_image}" "${FOUNDATION_REGISTRY}/${productToBuild}:latest"
                            exec_cmd_or_fail docker push "${FOUNDATION_REGISTRY}/${productToBuild}:latest"
                            cosign_sign_image "${FOUNDATION_REGISTRY}/${productToBuild}:latest" "${docker_config_default_dir}" || exit 1
                            exec_cmd_or_fail docker image rm -f "${FOUNDATION_REGISTRY}/${productToBuild}:latest"
                        fi
                    fi
                    exec_cmd_or_fail docker image rm -f "${_image}"
                fi
            fi
            append_status "${_resultsFile}" "${_result}" "${_reportPattern}" "${productToBuild}" "${_buildVersion}" "${_shim}" "${_jvm}" "${_duration}" "${_result}"
        done
    done
done

# leave the runner without clutter
if test -z "${IS_LOCAL_BUILD}"; then
    imagesToClean=$(docker image ls -qf "reference=*/*/*${CI_TAG}*" | sort | uniq)
    # Word-split is expected behavior for $imagesToClean. Disable shellcheck.
    # shellcheck disable=SC2086
    test -n "${imagesToClean}" && exec_cmd_or_fail docker image rm -f ${imagesToClean}
    imagesToClean=$(docker image ls -qf "dangling=true")
    # Word-split is expected behavior for $imagesToClean. Disable shellcheck.
    # shellcheck disable=SC2086
    test -n "${imagesToClean}" && exec_cmd_or_fail docker image rm -f ${imagesToClean}
fi

cat "${_resultsFile}"
rm "${_resultsFile}"
_totalStop=$(date '+%s')
_totalDuration=$((_totalStop - _totalStart))
echo "Total duration: ${_totalDuration}s"
exit ${returnCode}
