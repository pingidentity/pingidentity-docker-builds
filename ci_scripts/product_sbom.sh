#!/usr/bin/env bash
# Copyright © 2026 Ping Identity Corporation
# Export native BuildKit product SBOMs and compose a multi-platform SPDX 2.3
# document. No standalone SBOM generator or additional runtime is required.

usage() {
    cat << END_USAGE
Usage:
  ${0} export --archive OCI_TAR --output JSON --arch ARCH \
      --source-image REF --source-revision SHA --build-revision REV
  ${0} compose --input-dir DIR --output JSON --product NAME \
      --version VERSION --variant SHIM_JVM --source-revision SHA \
      --aggregate-reference REF --final-digest ARCH=DIGEST ...
END_USAGE
    test -n "${*}" && printf 'ERROR: %s\n' "${*}" >&2
    exit 99
}

fail() {
    printf 'ERROR: %s\n' "${*}" >&2
    exit 1
}

docker_arch() {
    case "${1}" in
        x86_64 | amd64) printf 'amd64\n' ;;
        aarch64 | arm64) printf 'arm64\n' ;;
        *) fail "Unsupported architecture: ${1}" ;;
    esac
}

read_blob() {
    tar -xOf "${archive}" "blobs/sha256/${1#sha256:}"
}

export_sbom() {
    test -f "${archive}" || fail "OCI archive not found: ${archive}"
    test -n "${output}" || usage "--output is required"
    test -n "${arch}" || usage "--arch is required"
    test -n "${source_image}" || usage "--source-image is required"
    test -n "${source_revision}" || usage "--source-revision is required"
    test -n "${build_revision}" || usage "--build-revision is required"
    arch=$(docker_arch "${arch}")

    local index_digest root_index image_digest attestation_digest layer_digest
    local statement_path predicate_path tmp_output
    index_digest=$(tar -xOf "${archive}" index.json | jq -er '
        .manifests | if length == 1 then .[0].digest else empty end') || fail "Expected one root OCI index in ${archive}"
    root_index=$(read_blob "${index_digest}") || fail "Unable to read root OCI index"
    image_digest=$(printf '%s\n' "${root_index}" | jq -er --arg arch "${arch}" '
        [.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)] |
        if length == 1 then .[0].digest else empty end') || fail "Expected one linux/${arch} image manifest"

    # BuildKit places SPDX and SLSA predicates in the same attestation manifest.
    # Select by predicate type, never by layer ordering.
    layer_digest=""
    while IFS= read -r attestation_digest; do
        test -n "${attestation_digest}" || continue
        while IFS= read -r candidate; do
            test -n "${candidate}" || continue
            test -z "${layer_digest}" || fail "Multiple SPDX predicates found for linux/${arch}"
            layer_digest="${candidate}"
        done < <(read_blob "${attestation_digest}" | jq -r '
            .layers[] | select(.annotations["in-toto.io/predicate-type"] == "https://spdx.dev/Document") | .digest')
    done < <(printf '%s\n' "${root_index}" | jq -r --arg image "${image_digest}" '.manifests[] |
        select(.platform.architecture == "unknown" and .platform.os == "unknown" and
            .annotations["vnd.docker.reference.type"] == "attestation-manifest" and
            .annotations["vnd.docker.reference.digest"] == $image) | .digest')
    test -n "${layer_digest}" || fail "No BuildKit SPDX predicate found for linux/${arch}"

    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/product-sbom.XXXXXX") || exit 1
    statement_path="${work_dir}/statement.json"
    predicate_path="${work_dir}/predicate.json"
    read_blob "${layer_digest}" > "${statement_path}" || fail "Unable to read SPDX statement"
    jq -er 'select(._type == "https://in-toto.io/Statement/v1" and
        .predicateType == "https://spdx.dev/Document") | .predicate |
        select(.spdxVersion == "SPDX-2.3" and (.packages | length) > 0)' \
        "${statement_path}" > "${predicate_path}" || fail "Invalid or empty BuildKit SPDX 2.3 predicate"
    # A tagged Docker export names the image in the in-toto statement; an OCI-only
    # export may leave it empty, where the enclosing attestation descriptor's
    # vnd.docker.reference.digest supplies the binding (checked above).
    jq -e --arg digest "${image_digest#sha256:}" '
        (.subject | length == 0) or (.subject | any(.digest.sha256 == $digest))' \
        "${statement_path}" > /dev/null || fail "SPDX subject does not match linux/${arch} image digest"

    manifest_path="${work_dir}/manifest.json"
    config_path="${work_dir}/config.json"
    read_blob "${image_digest}" > "${manifest_path}" || fail "Unable to read image manifest"
    config_digest=$(jq -er '.config.digest' "${manifest_path}") || fail "Image config digest missing"
    read_blob "${config_digest}" > "${config_path}" || fail "Unable to read image config"
    jq -e --arg revision "${build_revision}" '.config.Labels.release == $revision' \
        "${config_path}" > /dev/null || fail "Image release label does not match build revision ${build_revision}"

    mkdir -p "$(dirname "${output}")" || fail "Unable to create SBOM output directory"
    tmp_output=$(mktemp "${output}.XXXXXX") || exit 1
    # File inputs avoid exec argv limits on full product SBOMs.
    jq -n \
        --slurpfile spdx_document "${predicate_path}" \
        --slurpfile image_manifest "${manifest_path}" \
        --arg architecture "${arch}" \
        --arg sourceImage "${source_image}" \
        --arg sourceRevision "${source_revision}" \
        --arg buildRevision "${build_revision}" \
        --arg imageDigest "${image_digest}" \
        --arg configDigest "${config_digest}" \
        '{schemaVersion: 1, architecture: $architecture, sourceImage: $sourceImage,
          sourceRevision: $sourceRevision, buildRevision: $buildRevision,
          imageDigest: $imageDigest, configDigest: $configDigest,
          layerDigests: [$image_manifest[0].layers[].digest], spdx: $spdx_document[0]}' > "${tmp_output}" || fail "Unable to compose SBOM artifact"
    mv "${tmp_output}" "${output}" || fail "Unable to write ${output}"
    rm -rf "${work_dir}"
    printf 'Native BuildKit SPDX exported: %s (linux/%s, %s)\n' "${output}" "${arch}" "${image_digest}"
}

compose_sbom() {
    test -d "${input_dir}" || usage "--input-dir must name an existing directory"
    test -n "${output}" || usage "--output is required"
    test -n "${product}" || usage "--product is required"
    test -n "${version}" || usage "--version is required"
    test -n "${variant}" || usage "--variant is required"
    test -n "${source_revision}" || usage "--source-revision is required"
    test -n "${aggregate_reference}" || usage "--aggregate-reference is required"
    test -n "${final_digests}" || usage "at least one --final-digest is required"

    local work_dir input_list spec arch repo_arch digest input enriched tmp_output
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/product-sbom-compose.XXXXXX") || exit 1
    input_list="${work_dir}/inputs"
    : > "${input_list}"
    for spec in ${final_digests}; do
        arch=${spec%%=*}
        digest=${spec#*=}
        test "${arch}" != "${spec}" && test -n "${digest}" || fail "Invalid final digest: ${spec}"
        printf '%s' "${digest}" | grep -Eq '^sha256:[0-9a-f]{64}$' || fail "Invalid final digest: ${spec}"
        repo_arch=${arch}
        test "${arch}" = "amd64" && repo_arch=x86_64
        test "${arch}" = "arm64" && repo_arch=aarch64
        input="${input_dir}/${product}-${version}-${variant}-${repo_arch}.json"
        test -f "${input}" || fail "Required SBOM artifact missing: ${input}"
        jq -e --arg arch "${arch}" --arg revision "${source_revision}" '
            .schemaVersion == 1 and .architecture == $arch and
            .sourceRevision == $revision and .spdx.spdxVersion == "SPDX-2.3" and
            (.imageDigest | test("^sha256:[0-9a-f]{64}$")) and
            (.spdx.packages | length > 0)' "${input}" > /dev/null || fail "Invalid/stale SBOM artifact: ${input}"
        enriched="${work_dir}/${repo_arch}.json"
        jq --arg finalDigest "${digest}" '. + {finalDigest: $finalDigest}' "${input}" > "${enriched}" || fail "Unable to read ${input}"
        printf '%s\n' "${enriched}" >> "${input_list}"
    done

    # Slurp in deterministic argument order. Architecture names in SPDX IDs keep
    # duplicate components distinct; package relationships are retained where
    # both endpoints are packages (Syft file inventories are not duplicated).
    # shellcheck disable=SC2046
    jq -s --arg product "${product}" \
        --arg version "${version}" \
        --arg variant "${variant}" \
        --arg revision "${source_revision}" \
        --arg aggregate "${aggregate_reference}" '
        def scoped($arch): "SPDXRef-Package-" + ($arch | ascii_upcase) + "-" +
            (. | sub("^SPDXRef-Package-"; "") | sub("^SPDXRef-"; ""));
        def imagePackage($arch; $digest): {
            name: ($product + "-" + $version + "-linux-" + $arch),
            SPDXID: ("SPDXRef-Package-" + ($arch | ascii_upcase) + "-IMAGE"),
            versionInfo: $version,
            downloadLocation: "NOASSERTION",
            filesAnalyzed: false,
            licenseConcluded: "NOASSERTION",
            licenseDeclared: "NOASSERTION",
            copyrightText: "NOASSERTION",
            primaryPackagePurpose: "CONTAINER"
        };
        (sort_by(.architecture) | map(select(.architecture == "amd64" or .architecture == "arm64")) |
            map(.architecture)) as $architectures |
        if $architectures != ["amd64", "arm64"] then
            error("Expected exactly one amd64 and one arm64 SBOM")
        else . end |
        (map(.spdx.creationInfo.created) | max) as $created |
        (map(.spdx.creationInfo.creators[]) | unique) as $childCreators |
        {
            spdxVersion: "SPDX-2.3",
            dataLicense: "CC0-1.0",
            SPDXID: "SPDXRef-DOCUMENT",
            name: ($product + "-" + $version + "-" + $variant + "-multi-platform"),
            documentNamespace: ("https://spdx.org/spdxdocs/" +
                ($aggregate | gsub("[^A-Za-z0-9.-]"; "-"))),
            comment: ("Composed from native BuildKit SBOMs for both final child images. " +
                "Components are architecture-scoped and are not deduplicated across architectures. " +
                "Source revision: " + $revision + "."),
            creationInfo: {
                created: $created,
                creators: ($childCreators + ["Tool: pingidentity-product_sbom.sh-1"] | unique)
            },
            annotations: [.[] | {
                annotationDate: .spdx.creationInfo.created,
                annotationType: "OTHER",
                annotator: "Tool: pingidentity-product_sbom.sh-1",
                comment: ("linux/" + .architecture + " source digest " + .imageDigest +
                    "; final child digest " + .finalDigest + "; config " + .configDigest)
            }],
            documentDescribes: ["SPDXRef-Package-AGGREGATE-IMAGE"],
            packages: ([{
                name: ($product + "-" + $version),
                SPDXID: "SPDXRef-Package-AGGREGATE-IMAGE",
                versionInfo: $version,
                downloadLocation: $aggregate,
                filesAnalyzed: false,
                licenseConcluded: "NOASSERTION",
                licenseDeclared: "NOASSERTION",
                copyrightText: "NOASSERTION",
                primaryPackagePurpose: "CONTAINER",
                sourceInfo: ("Final aggregate digest reference; source revision " + $revision)
            }] + [.[] | . as $input | (.architecture | ascii_upcase) as $archPrefix |
                ([imagePackage($input.architecture; $input.finalDigest) +
                    {sourceInfo: ("Source image: " + $input.sourceImage +
                        "; source child digest: " + $input.imageDigest +
                        "; final child digest: " + $input.finalDigest +
                        "; source revision: " + $input.sourceRevision)}] +
                 [$input.spdx.packages[] | . + {
                    SPDXID: (.SPDXID | scoped($input.architecture)),
                    filesAnalyzed: false
                 } | del(.hasFiles, .packageVerificationCode)])] | flatten),
            relationships: ([
                {spdxElementId: "SPDXRef-Package-AGGREGATE-IMAGE",
                 relationshipType: "CONTAINS",
                 relatedSpdxElement: "SPDXRef-Package-AMD64-IMAGE"},
                {spdxElementId: "SPDXRef-Package-AGGREGATE-IMAGE",
                 relationshipType: "CONTAINS",
                 relatedSpdxElement: "SPDXRef-Package-ARM64-IMAGE"}
            ] + [.[] | . as $input |
                # Link every retained package to its final architecture image.
                [$input.spdx.packages[] | {
                    spdxElementId: ("SPDXRef-Package-" + ($input.architecture | ascii_upcase) + "-IMAGE"),
                    relationshipType: "CONTAINS",
                    relatedSpdxElement: (.SPDXID | scoped($input.architecture))
                }] +
                # Preserve package-to-package relationships; omit file-only edges.
                [([$input.spdx.packages[].SPDXID]) as $ids |
                 ($input.spdx.relationships // [])[] |
                 select((.spdxElementId as $id | $ids | index($id)) and
                     (.relatedSpdxElement as $id | $ids | index($id))) | {
                    spdxElementId: (.spdxElementId | scoped($input.architecture)),
                    relationshipType: .relationshipType,
                    relatedSpdxElement: (.relatedSpdxElement | scoped($input.architecture))
                }]
            ] | flatten | unique_by([.spdxElementId, .relationshipType, .relatedSpdxElement]))
        }' $(cat "${input_list}") > "${work_dir}/aggregate.spdx.json" || fail "Unable to compose aggregate SPDX"

    jq -e '
        .spdxVersion == "SPDX-2.3" and .documentDescribes == ["SPDXRef-Package-AGGREGATE-IMAGE"] and
        ([.packages[].SPDXID] | length == (unique | length)) and
        ([.packages[] | select(.externalRefs[]?.referenceType == "purl")] | length > 0) and
        ([.annotations[].comment | contains("final child digest sha256:")] | all) and
        ([.relationships[].relatedSpdxElement] - [.packages[].SPDXID] | length == 0)' \
        "${work_dir}/aggregate.spdx.json" > /dev/null || fail "Aggregate SPDX failed content validation"
    tmp_output=$(mktemp "${output}.XXXXXX") || exit 1
    if ! cp "${work_dir}/aggregate.spdx.json" "${tmp_output}" || ! mv "${tmp_output}" "${output}"; then
        fail "Unable to write ${output}"
    fi
    rm -rf "${work_dir}"
    printf 'Aggregate SPDX composed: %s (linux/amd64 + linux/arm64)\n' "${output}"
}

command="${1:-}"
test -n "${command}" || usage
shift
while test -n "${1:-}"; do
    case "${1}" in
        --archive | --output | --arch | --source-image | --source-revision | --build-revision | \
            --input-dir | --product | --version | --variant | --aggregate-reference | --final-digest)
            option="${1}"
            shift
            test -n "${1:-}" || usage "${option} requires a value"
            case "${option}" in
                --archive) archive="${1}" ;;
                --output) output="${1}" ;;
                --arch) arch="${1}" ;;
                --source-image) source_image="${1}" ;;
                --source-revision) source_revision="${1}" ;;
                --build-revision) build_revision="${1}" ;;
                --input-dir) input_dir="${1}" ;;
                --product) product="${1}" ;;
                --version) version="${1}" ;;
                --variant) variant="${1}" ;;
                --aggregate-reference) aggregate_reference="${1}" ;;
                --final-digest) final_digests="${final_digests:+${final_digests} }${1}" ;;
            esac
            ;;
        *) usage "Unrecognized option: ${1}" ;;
    esac
    shift
done

case "${command}" in
    export) export_sbom ;;
    compose) compose_sbom ;;
    *) usage "Unrecognized command: ${command}" ;;
esac
