#!/usr/bin/env bash
# Copyright © 2026 Ping Identity Corporation

#
# Ping Identity DevOps - CI scripts
#
# This script deploys products to registries based on the
# registries listed in the product's versions.json file
#
test "${VERBOSE}" = "true" && set -x

# Usage printing function
usage() {
    cat << END_USAGE
Usage: ${0} {options}
    where {options} include:

    -p, --product
        The name of the product for which to deploy docker images
    --help
        Display general usage information
END_USAGE
    test -n "${*}" && echo "${*}"
    exit 99
}

# Tags the product being deployed and push into registry
tag_and_push() {
    target_tag="${1}"
    source="${FOUNDATION_REGISTRY}/${product_to_deploy}:${full_tag}"
    target="${target_registry_url}/${product_to_deploy}:${target_tag}"

    echo "Function tag_and_push() is deploying ${target}"
    if test -z "${IS_LOCAL_BUILD}"; then
        if test -z "${DEPLOY_NO_PUSH}"; then
            exec_cmd_or_fail docker tag "${source}" "${target}"
            case "${target_registry}" in
                "artifactory")
                    exec_cmd_or_retry docker --config "${docker_config_default_dir}" push "${target}"
                    ;;
                "dockerhub")
                    exec_cmd_or_retry docker --config "${docker_config_hub_dir}" push "${target}"
                    ;;
                "fedramp")
                    AWS_PROFILE=govPreProd exec_cmd_or_retry docker --config "${docker_config_default_dir}" push "${target}"
                    ;;
                *)
                    echo_yellow "Non-default registry ${target_registry} -- Defaulting to unsigned docker push"
                    exec_cmd_or_fail docker push "${target}"
                    ;;
            esac
            exec_cmd_or_fail docker image rm -f "${target}"
        fi
    fi
}

while test -n "${1}"; do
    case "${1}" in
        -p | --product)
            shift
            test -z "${1}" && usage "You must provide a product to build"
            product_to_deploy="${1}"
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

test -z "${product_to_deploy}" &&
    usage "Specifying a product to deploy is required"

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

#Define docker config file locations based on different image registry providers
docker_config_hub_dir="$HOME/.docker-hub"
docker_config_default_dir="$HOME/.docker"

# Do PIPELINE_VERSIONS_JSON_OVERRIDE validation
_getSprintTagIfAvailable

versions_to_deploy=$(_getAllVersionsToDeployForProduct "${product_to_deploy}")
banner "Deploying ${product_to_deploy}"
for version in ${versions_to_deploy}; do
    shims_to_deploy=$(_getShimsToDeployForProductVersion "${product_to_deploy}" "${version}")
    for shim in ${shims_to_deploy}; do
        shim_long_tag=$(_getLongTag "${shim}")
        jvms_to_deploy=$(_getJVMsToDeployForProductVersionShim "${product_to_deploy}" "${version}" "${shim}")
        for jvm in ${jvms_to_deploy}; do
            #Get the target registries for the specified product, version, shim, and jvm
            registry_list=$(_getTargetRegistriesForProductVersionShimJVM "${product_to_deploy}" "${version}" "${shim}" "${jvm}")
            for arch in $(_getAllArchsForJVM "${jvm}"); do
                banner "Processing ${product_to_deploy} ${shim} ${jvm} ${version} ${arch}"
                full_tag="${version}-${shim_long_tag}-${jvm}-${CI_TAG}-${arch}"
                case "${arch}" in
                    x86_64) platform="linux/amd64" ;;
                    aarch64) platform="linux/arm64" ;;
                    *) echo_red "Unsupported architecture: ${arch}" && exit 1 ;;
                esac
                # BuildKit source tags are OCI indexes (image + provenance); select
                # the target arch explicitly when deploying from an x86 runner.
                docker --config "${docker_config_default_dir}" pull --platform "${platform}" "${FOUNDATION_REGISTRY}/${product_to_deploy}:${full_tag}"
                for target_registry in ${registry_list}; do
                    target_registry=$(toLower "${target_registry}")
                    case "${target_registry}" in
                        "artifactory")
                            target_registry_url="${ARTIFACTORY_REGISTRY}"
                            ;;
                        "dockerhub")
                            target_registry_url="${DOCKER_HUB_REGISTRY}"
                            ;;
                        "fedramp")
                            target_registry_url="${FEDRAMP_REGISTRY}"
                            ;;
                        *)
                            target_registry_url="${target_registry}"
                            ;;
                    esac
                    banner "Publishing ${product_to_deploy} ${shim} ${jvm} ${version} to ${target_registry}"
                    tag_and_push "${version}-${shim_long_tag}-${jvm}-${arch}-edge"
                done # iterating over target registries to deploy to
                docker image rm -f "${FOUNDATION_REGISTRY}/${product_to_deploy}:${full_tag}"
            done # iterating over architectures
        done     # iterating over JVMS
    done         # iterating over shims
done             # iterating over versions
exit 0
