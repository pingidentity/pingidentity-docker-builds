#!/usr/bin/env bash
# Copyright © 2026 Ping Identity Corporation

#
# Ping Identity DevOps - CI scripts
#
# This script creates and pushes multi-arch image manifests to registries based on the
# registries listed in the product's versions.json file
#
test "${VERBOSE}" = "true" && set -x

# Usage printing function
usage() {
    cat << END_USAGE
Usage: ${0} {options}
    where {options} include:

    -p, --product
        The name of the product for which to build a manifest
    --help
        Display general usage information
END_USAGE
    test -n "${*}" && echo "${*}"
    exit 99
}

product_sbom_artifact() {
    printf '%s/%s-%s-%s-%s.json\n' "${PRODUCT_SBOM_DIR:-${RUNNER_TEMP:-/tmp}/product-sbom}" \
        "${product_to_deploy}" "${version}" "${shim_long_tag}-${jvm}" "${1}"
}

verify_product_sbom_image() {
    local arch="${1}" ref="${2}" artifact actual_manifest actual_config actual_layers
    artifact=$(product_sbom_artifact "${3}")
    actual_manifest=$(docker --config "${docker_config_dir}" manifest inspect --verbose "${ref}") || return 1
    actual_config=$(printf '%s\n' "${actual_manifest}" | jq -r '
        (if type == "array" then .[0] else . end) as $m |
        ($m.SchemaV2Manifest // $m.OCIManifest // $m).config.digest // empty')
    actual_layers=$(printf '%s\n' "${actual_manifest}" | jq -c '
        (if type == "array" then .[0] else . end) as $m |
        [($m.SchemaV2Manifest // $m.OCIManifest // $m).layers[].digest]')
    jq -e --arg arch "${arch}" --arg config "${actual_config}" --argjson layers "${actual_layers}" '
        .architecture == $arch and .configDigest == $config and .layerDigests == $layers' \
        "${artifact}" > /dev/null || {
        echo_red "SBOM/image identity mismatch for ${ref} (${arch}); refusing aggregate attestation"
        return 1
    }
}

verify_pushed_aggregate_for_sbom() {
    local ref="${1}" aggregate_manifest repo_arch docker_arch child_digest
    aggregate_manifest=$(docker --config "${docker_config_dir}" manifest inspect "${ref}") || return 1
    printf '%s\n' "${aggregate_manifest}" | jq -e 'has("manifests")' > /dev/null || {
        echo_red "Published aggregate is not a manifest list/index: ${ref}"
        return 1
    }
    child_final_digests=""
    for repo_arch in x86_64 aarch64; do
        docker_arch=amd64
        test "${repo_arch}" = "aarch64" && docker_arch=arm64
        child_digest=$(printf '%s\n' "${aggregate_manifest}" | jq -r --arg arch "${docker_arch}" '
            [.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)] |
            if length == 1 then .[0].digest else empty end')
        test -n "${child_digest}" || {
            echo_red "Published aggregate must contain exactly one linux/${docker_arch} child: ${ref}"
            return 1
        }
        child_ref="${target_registry_url}/${product_to_deploy}@${child_digest}"
        # Re-read the child through the published registry after aggregation;
        # registry media-type normalization may have changed its digest.
        verify_product_sbom_image "${docker_arch}" "${child_ref}" "${repo_arch}" || return 1
        child_final_digests="${child_final_digests:+${child_final_digests} }${docker_arch}=${child_digest}"
    done
}

authenticate_to_dockerhub() {
    local http_response_code
    http_response_code=$(curl --silent --request "POST" --write-out '%{http_code}' --output "/tmp/dockerhub.api.out" --header "Content-Type: application/json" --data '{"username": "'"${DOCKER_USERNAME}"'", "password": "'"${DOCKER_ACCESS_TOKEN}"'"}' "https://hub.docker.com/v2/users/login/")
    test "${http_response_code}" -eq 200 || return 1
    dockerhub_auth_token=$(jq -r .token "/tmp/dockerhub.api.out")
    echo "Successfully Retrieved Login Auth Token from DockerHub"
}

delete_dockerhub_tag() {
    local tag="${1}" http_response_code
    test -n "${dockerhub_auth_token}" || authenticate_to_dockerhub || return 1
    http_response_code=$(curl --silent --request "DELETE" --write-out '%{http_code}' --output "/dev/null" --header "Authorization: Bearer ${dockerhub_auth_token}" "https://hub.docker.com/v2/repositories/pingidentity/${product_to_deploy}/tags/${tag}")
    case "${http_response_code}" in
        204 | 404) echo "Successfully deleted image tag: ${tag}" ;;
        *)
            echo_red "${http_response_code}: Unable to delete image tag: ${tag}"
            return 1
            ;;
    esac
}

delete_artifactory_tag() {
    local tag="${1}" http_response_code tag_manifest
    tag_manifest="${ARTIFACTORY_SHORT_URL}/artifactory/docker-builds/${product_to_deploy}/${tag}/list.manifest.json"
    # Artifactory's Docker delete-by-tag endpoint returns success without
    # un-tagging shared child manifests. Delete only the tag's metadata file;
    # digest-addressed children must remain available to the final aggregate.
    http_response_code=$(curl --silent --show-error --request "DELETE" --write-out '%{http_code}' --output "/dev/null" --header "Authorization: Bearer ${ARTIFACTORY_AUTH_TOKEN}" "${tag_manifest}")
    case "${http_response_code}" in
        200 | 202 | 204 | 404) ;;
        *)
            echo_red "${http_response_code}: Unable to delete Artifactory tag: ${tag}"
            return 1
            ;;
    esac
    # A successful DELETE status alone is not evidence of tag removal.
    http_response_code=$(curl --silent --show-error --write-out '%{http_code}' --output "/dev/null" --header "Authorization: Bearer ${ARTIFACTORY_AUTH_TOKEN}" "${tag_manifest}")
    if test "${http_response_code}" != "404"; then
        echo_red "Artifactory tag still present after deletion: ${tag} (GET ${http_response_code})"
        return 1
    fi
    echo "Successfully deleted Artifactory tag: ${tag}"
}

# Invoked indirectly by the EXIT trap.
# shellcheck disable=SC2329
cleanup_failed_deploy() {
    local result=${?} entry registry tag
    trap - EXIT
    if test "${result}" -ne 0 && test "${PRODUCT_SBOM_ENABLED:-false}" = "true" && test -n "${temporary_arch_tags}"; then
        for entry in ${temporary_arch_tags}; do
            registry=${entry%%|*}
            tag=${entry#*|}
            case "${registry}" in
                dockerhub) delete_dockerhub_tag "${tag}" || echo_red "Failure cleanup could not delete ${registry} ${tag}" ;;
                artifactory) delete_artifactory_tag "${tag}" || echo_red "Failure cleanup could not delete ${registry} ${tag}" ;;
            esac
        done
    fi
    exit "${result}"
}

# Creates and Publishes Multi-Arch Image Manifests
# Signs the Resulting Manifest with Cosign
create_manifest_and_push_and_sign() {
    local target_manifest_name="${1}"
    local ref="${target_registry_url}/${product_to_deploy}:${target_manifest_name}"

    LAST_PUSHED_DIGEST=""
    create_manifest_and_push "${target_manifest_name}"

    local dedup_key="${target_registry_url}::${LAST_PUSHED_DIGEST}"

    if test -n "${LAST_PUSHED_DIGEST}" && test "${_signed_digests["${dedup_key}"]+_}" = "_"; then
        echo "INFO: digest ${LAST_PUSHED_DIGEST} already signed for ${target_registry_url}; skipping sign of ${target_manifest_name}"
        return 0
    fi

    if test "${PRODUCT_SBOM_ENABLED:-false}" = "true"; then
        test -n "${LAST_PUSHED_DIGEST}" || {
            echo_red "Cannot attach product SBOM without the pushed aggregate digest for ${ref}"
            exit 1
        }
        immutable_ref="${target_registry_url}/${product_to_deploy}@${LAST_PUSHED_DIGEST}"
        verify_pushed_aggregate_for_sbom "${immutable_ref}" || exit 1
        local predicate_id predicate_path spec compose_cmd
        predicate_id=$(printf '%s' "${target_registry_url}-${target_manifest_name}" | sed 's/[^A-Za-z0-9._-]/_/g')
        predicate_path="${RUNNER_TEMP:-/tmp}/product-sbom/aggregate-${predicate_id}.spdx.json"
        compose_cmd=("${CI_SCRIPTS_DIR}/product_sbom.sh" compose
            --input-dir "${PRODUCT_SBOM_DIR:-${RUNNER_TEMP:-/tmp}/product-sbom}"
            --output "${predicate_path}"
            --product "${product_to_deploy}"
            --version "${version}"
            --variant "${shim_long_tag}-${jvm}"
            --source-revision "${CI_COMMIT_SHA}"
            --aggregate-reference "${target_registry_url}/${product_to_deploy}@${LAST_PUSHED_DIGEST}")
        for spec in ${child_final_digests}; do
            compose_cmd+=(--final-digest "${spec}")
        done
        "${compose_cmd[@]}" || exit 1
        cosign_attest_sbom "${immutable_ref}" "${predicate_path}" "${docker_config_dir}" || {
            echo_red "cosign SBOM attestation failed for ${immutable_ref}"
            exit 1
        }
    fi

    # Record digest only on sign success — a transient failure should not suppress retries
    # on subsequent tags for the same digest. Also skip recording when signing is disabled
    # (cosign_sign_image returns 0 but no signature is written).
    local sign_rc
    cosign_sign_image "${ref}" "${docker_config_dir}"
    sign_rc=${?}
    if test "${sign_rc}" -eq 0; then
        echo "Successfully signed manifest: ${ref}"
        test -n "${LAST_PUSHED_DIGEST}" &&
            test "${SIGNING_ENABLED:-true}" = "true" &&
            _signed_digests["${dedup_key}"]=1
    else
        echo_red "cosign sign failed for ${ref}"
        exit "${sign_rc}"
    fi
}

create_manifest_and_push() {
    local target_manifest_name="${1}"
    local ref="${target_registry_url}/${product_to_deploy}:${target_manifest_name}"

    # Word-split is expected behavior for $images_list. Disable shellcheck.
    # shellcheck disable=SC2086
    exec_cmd_or_fail docker --config "${docker_config_dir}" manifest create "${ref}" ${images_list}

    # $() subshell is limited to the push command only so that rc-check and exit
    # run in the main shell (fail-fast preserved). Do not wrap the whole function in $().
    local push_out
    push_out=$(docker --config "${docker_config_dir}" manifest push --purge "${ref}")
    local push_rc=${?}
    if test "${push_rc}" -ne 0; then
        echo_red "The following command resulted in an error: docker manifest push --purge ${ref}"
        exit "${push_rc}"
    fi

    echo "${push_out}"
    echo "Successfully created and pushed manifest: ${ref}"

    # Extract the pushed OCI index digest. grep | head exit status is intentionally ignored —
    # this script does not set pipefail. head -1 takes the pushed digest; --purge delete-
    # confirmation tokens appear after it.
    LAST_PUSHED_DIGEST=$(printf '%s\n' "${push_out}" | grep -Eo 'sha256:[0-9a-f]{64}' | head -1)
    test -z "${LAST_PUSHED_DIGEST}" &&
        echo_yellow "WARN: no sha256 digest found in push output for ${ref}; dedup signing guard disabled for this tag"
}

publish_manifest_to_redhat_registry() {
    target_manifest_name="${1}"
    # Redhat preflight binary filename
    preflight_filename="/usr/local/bin/preflight"

    # Set openshift project id
    if test "${product_to_deploy}" == "pingaccess"; then
        openshift_project_id="${PA_OPENSHIFT_PROJECT_ID}"
    elif test "${product_to_deploy}" == "pingfederate"; then
        openshift_project_id="${PF_OPENSHIFT_PROJECT_ID}"
    fi

    # Download Redhat's preflight tool
    if test ! -f "${preflight_filename}"; then
        echo "INFO: Downloading latest preflight version for Linux"

        # Download the latest version of preflight for linux amd64(x86_64) from GitHub.
        preflight_download_url=$(curl --silent https://api.github.com/repos/redhat-openshift-ecosystem/openshift-preflight/releases/latest | jq -r '.assets[] | select(.name|test("linux-amd64")) | .browser_download_url')
        test -z "${preflight_download_url}" && echo "Error: Failed to retrieve preflight download URL" && exit 1
        curl --location --silent --output "${preflight_filename}" "${preflight_download_url}"
        test $? -ne 0 && echo "Error: Failed to retrieve preflight binary from GitHub" && exit 1

        # Give execute permissions to shellcheck
        chmod +x "${preflight_filename}"
        test $? -ne 0 && echo "Error: Failed to exit execute permissions on preflight binary" && exit 1
    fi

    # Run preflight on redhat manifests
    echo "Running redhat preflight check on manifest: ${product_to_deploy}:${target_manifest_name}"
    exec_cmd_or_fail preflight check container "${DOCKER_HUB_REGISTRY}/${product_to_deploy}:${target_manifest_name}" --submit --certification-component-id="${openshift_project_id}" --docker-config="${docker_config_dir}/config.json" --pyxis-api-token="${PYXIS_API_TOKEN}"
    echo "Successfully pushed manifest: ${target_registry_url}/${product_to_deploy}:${target_manifest_name}"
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
# shellcheck source=./cosign_sign.sh
. "${CI_SCRIPTS_DIR}/cosign_sign.sh"

# Grab the YYMM sprint tag from current commit if present
# If PIPELINE_VERSIONS_JSON_OVERRIDE is set, grab most recent
# tag on current git branch.
sprint="$(_getSprintTagIfAvailable)"

#Define docker config file locations based on different image registry providers
docker_config_hub_dir="$HOME/.docker-hub"
#docker_config_default_dir="$HOME/.docker"

# Tracks digests already signed this run to prevent duplicate cosign signatures
# when multiple tags resolve to the same OCI index digest.
declare -A _signed_digests=()
LAST_PUSHED_DIGEST=""
temporary_arch_tags=""
trap cleanup_failed_deploy EXIT
if test "${PRODUCT_SBOM_ENABLED:-false}" = "true"; then
    test -n "${CI_COMMIT_SHA}" || {
        echo_red "CI_COMMIT_SHA is required for product SBOM attestations"
        exit 1
    }
fi

versions_to_deploy=$(_getAllVersionsToDeployForProduct "${product_to_deploy}")
latest_version=$(_getLatestVersionForProduct "${product_to_deploy}")

banner "Running deploy_manifests_to_registry for Product: ${product_to_deploy}"
for version in ${versions_to_deploy}; do
    shims_to_deploy=$(_getShimsToDeployForProductVersion "${product_to_deploy}" "${version}")
    default_shim=$(_getDefaultShimForProductVersion "${product_to_deploy}" "${version}")
    for shim in ${shims_to_deploy}; do
        shim_long_tag=$(_getLongTag "${shim}")
        jvms_to_deploy=$(_getJVMsToDeployForProductVersionShim "${product_to_deploy}" "${version}" "${shim}")
        default_jvm=$(_getPreferredJVMForProductVersionShim "${product_to_deploy}" "${version}" "${shim}")
        for jvm in ${jvms_to_deploy}; do
            registry_list=$(_getTargetRegistriesForProductVersionShimJVM "${product_to_deploy}" "${version}" "${shim}" "${jvm}")
            for target_registry in ${registry_list}; do
                target_registry=$(toLower "${target_registry}")
                case "${target_registry}" in
                    "artifactory")
                        target_registry_url="${ARTIFACTORY_REGISTRY}"
                        # docker_config_default_dir is set by ci_tools.lib.sh.
                        # shellcheck disable=SC2154
                        docker_config_dir="${docker_config_default_dir}"
                        ;;
                    "dockerhub")
                        target_registry_url="${DOCKER_HUB_REGISTRY}"
                        docker_config_dir="${docker_config_hub_dir}"
                        ;;
                    "fedramp")
                        echo_yellow "Registry ${target_registry} is not implemented in deploy_manifests.sh"
                        continue
                        ;;
                    *)
                        echo_red "Registry ${target_registry} is not implemented in deploy_manifests.sh" && exit 1
                        ;;
                esac

                # Create a list of images that can be combined into a
                # multi-arch manifest for the provided product, shim, jvm, and version
                images_list=""
                child_final_digests=""
                banner "Verifying Images From ${target_registry} for: ${product_to_deploy} ${shim} ${jvm} ${version}"
                for arch in $(_getAllArchsForJVM "${jvm}"); do
                    arch_tag="${version}-${shim_long_tag}-${jvm}-${arch}-edge"
                    current_image="${target_registry_url}/${product_to_deploy}:${arch_tag}"
                    platform_digest=""
                    if test "${PRODUCT_SBOM_ENABLED:-false}" = "true"; then
                        temporary_arch_tags="${temporary_arch_tags:+${temporary_arch_tags} }${target_registry}|${arch_tag}"
                    fi
                    #Verify the image exists on the target_registry
                    image_manifest=$(docker --config "${docker_config_dir}" manifest inspect "${current_image}") || exit $?
                    printf '%s\n' "${image_manifest}"
                    # BuildKit arch tags are OCI indexes (image + provenance). The legacy
                    # manifest CLI requires their platform image digest, not the index.
                    if printf '%s\n' "${image_manifest}" | jq -e 'has("manifests")' > /dev/null; then
                        case "${arch}" in
                            x86_64) docker_arch="amd64" ;;
                            aarch64) docker_arch="arm64" ;;
                            *) echo_red "Unsupported architecture: ${arch}" && exit 1 ;;
                        esac
                        platform_digest=$(printf '%s\n' "${image_manifest}" | jq -r --arg arch "${docker_arch}" \
                            '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)] | if length == 1 then .[0].digest else empty end')
                        test -z "${platform_digest}" && echo_red "Expected one ${docker_arch} image manifest in ${current_image}" && exit 1
                        # Use repository@digest; tag@digest still resolves the tagged index.
                        current_image="${target_registry_url}/${product_to_deploy}@${platform_digest}"
                    elif test "${PRODUCT_SBOM_ENABLED:-false}" = "true"; then
                        platform_digest=$(docker --config "${docker_config_dir}" manifest inspect --verbose "${current_image}" | jq -r '.Descriptor.digest // empty')
                        test -n "${platform_digest}" || {
                            echo_red "No immutable image digest found for ${current_image}"
                            exit 1
                        }
                        docker_arch="${arch}"
                        test "${arch}" = "x86_64" && docker_arch=amd64
                        test "${arch}" = "aarch64" && docker_arch=arm64
                        current_image="${target_registry_url}/${product_to_deploy}@${platform_digest}"
                    fi
                    if test "${PRODUCT_SBOM_ENABLED:-false}" = "true"; then
                        verify_product_sbom_image "${docker_arch}" "${current_image}" "${arch}" || exit 1
                        child_final_digests="${child_final_digests:+${child_final_digests} }${docker_arch}=${platform_digest}"
                    fi
                    images_list="${images_list:+${images_list} }${current_image}"
                    echo "Image verified: ${current_image}"
                done # iterating over architectures

                #This builds pushes manifests to the target registry that contain the images in $images_list
                banner "Creating Multi-Arch Manifests in ${target_registry} for: ${product_to_deploy} ${shim} ${jvm} ${version}"
                if test -n "${PIPELINE_VERSIONS_JSON_OVERRIDE}"; then
                    create_manifest_and_push_and_sign "${sprint}-${version}"
                else
                    if test -n "${sprint}"; then
                        create_manifest_and_push_and_sign "${sprint}-${version}-${shim_long_tag}-${jvm}"
                        if [[ "${shim_long_tag}" == "redhat"* ]]; then
                            publish_manifest_to_redhat_registry "${sprint}-${version}-${shim_long_tag}-${jvm}"
                        else
                            create_manifest_and_push_and_sign "${version}-${shim_long_tag}-${jvm}-latest"
                        fi
                        if test "${shim}" = "${default_shim}" && test "${jvm}" = "${default_jvm}"; then
                            create_manifest_and_push_and_sign "${version}-latest"
                            create_manifest_and_push_and_sign "${sprint}-${version}"
                            if test "${version}" = "${latest_version}"; then
                                create_manifest_and_push_and_sign "latest"
                                create_manifest_and_push_and_sign "${sprint}"
                            fi
                        fi
                    fi
                    if test "${shim}" = "${default_shim}" && test "${jvm}" = "${default_jvm}"; then
                        create_manifest_and_push_and_sign "${version}-edge"
                        if test "${version}" = "${latest_version}"; then
                            create_manifest_and_push_and_sign "edge"
                        fi
                    fi
                    if [[ "${shim_long_tag}" != "redhat"* ]]; then
                        create_manifest_and_push_and_sign "${version}-${shim_long_tag}-${jvm}-edge"
                    fi
                fi

                # Delete images of type ${version}-${shim_long_tag}-${jvm}-${arch}-edge from target registry
                # These images are no longer needed, as they should be accessible in multi-arch manifest images formed above
                banner "Deleting Non-Multi-Arch Images in ${target_registry} for: ${product_to_deploy} ${shim} ${jvm} ${version}"
                case "${target_registry}" in
                    "dockerhub" | "artifactory")
                        for arch in $(_getAllArchsForJVM "${jvm}"); do
                            arch_tag="${version}-${shim_long_tag}-${jvm}-${arch}-edge"
                            if test "${target_registry}" = "dockerhub"; then
                                delete_dockerhub_tag "${arch_tag}" || exit 1
                            else
                                delete_artifactory_tag "${arch_tag}" || exit 1
                            fi
                        done # iterating over architectures
                        # Failure cleanup covers only the currently incomplete
                        # registry; this target's temporary tags are now gone.
                        temporary_arch_tags=""
                        ;;
                    *)
                        echo_yellow "Tag Deletion for Registry ${target_registry} is not implemented in deploy_manifests_to_registry.sh"
                        ;;
                esac
            done # iterating over target registries
        done     # iterating over JVMS
    done         # iterating over shims
done             # iterating over versions
exit 0
