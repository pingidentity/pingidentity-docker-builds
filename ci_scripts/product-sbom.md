# Product SBOM publication (PDI-2571)

Controlled rollout: `pingtoolkit` only. The GitHub workflow sets
`PRODUCT_SBOM_ENABLED=true` for that product's build and deploy matrix jobs.

## Generation

`build_product.sh` adds BuildKit's native SPDX scanner, pinned as
`docker.io/docker/buildkit-syft-scanner:stable-1@sha256:a190379321cf51fba8c284a1834555b55e7bf58d577d574db23370461defc430`.
This uses existing BuildKit functionality; no Syft CLI, runtime, or OS package
is installed. The normal image export is retained, with a temporary OCI export
added for SBOM extraction.

`product_sbom.sh export` selects the predicate by
`https://spdx.dev/Document`, independent of layer order. It requires SPDX 2.3,
binds it to the platform image digest, and verifies the image's `release` label
against the source revision. The resulting per-architecture JSON (predicate,
image/config/layer digests, source image and revision) is a private workflow
artifact retained for one day. OCI tarballs are deleted after extraction.

## Composition and identity

Aggregate creation remains unchanged: exactly one Linux image child is selected
from each per-architecture source index, using canonical `repository@digest`
references. Before composing, deployment compares each published child's config
and ordered layer-digest list with its SBOM artifact. A mismatch is fatal. This
also reconciles registry manifest conversion: source and final manifest digests
may differ, but the image config and content layers must not.

After pushing each new aggregate digest, deployment reads the aggregate back
from its registry, resolves exactly one Linux child per architecture from that
published index, and repeats config/layer verification against those immutable
child references. The SPDX uses those post-aggregation descriptor digests — not
pre-aggregation tag digests. The repeat read also detects unexpected extra or
missing platforms before signing.

`product_sbom.sh compose` requires exactly one amd64 and one arm64 artifact and
at least one package with a package URL. It emits a composed SPDX 2.3 document:

- one aggregate container package, described by the document, whose download
  location is the final immutable `registry/repository@digest` reference;
- one child container package per architecture, recording final digest, source
  digest, config digest and source revision;
- all native child packages, with SPDX IDs namespaced by architecture. Duplicate
  names/versions/PURLs across architectures are intentionally retained as
  separate packages. Within each child, original SPDX IDs and package-to-package
  relationships are preserved under that namespace. Package metadata is copied
  with `filesAnalyzed=false` because the separate file inventory is not copied;
- `CONTAINS` relationships linking aggregate → architecture images → components.
  Syft file inventories and file-only relationships are not copied.

The document records the source SHA and both child mappings in annotations.
No registry configuration, access token, KMS material or other secret is added.

The composed predicate may differ between registries because its immutable
subject references identify that registry. This does not imply image-content
drift; child config/layers are reconciled independently.

## Signing and verification

After pushing an aggregate and resolving its digest, deployment runs Cosign
`attest --type spdxjson` against the immutable reference with the established
production KMS key and signing configuration. Aliases resolving to the same
registry digest share the attestation, just as they share the normal Cosign
signature. Cosign v3 does not expose custom annotation flags for `attest`; the
normal image signature continues to carry `signer.key.label` and
`signer.key.fingerprint.sha256` annotations. `SIGNING_ENABLED=false` disables
both signing and attestation.

Independent verification uses only the public key:

```sh
cosign verify --key "$PROD_PUBLIC_KEY" --insecure-ignore-tlog \
  -a signer.key.label=alias/product-container-image-production-signing-key \
  "$IMAGE@$DIGEST"
cosign verify-attestation --type spdxjson \
  --key "$PROD_PUBLIC_KEY" --insecure-ignore-tlog \
  "$IMAGE@$DIGEST"
```

Run both commands against the final Docker Hub and Artifactory digest references.
For Artifactory, use the normal authenticated registry config without printing
its contents.

## Cleanup and reruns

Temporary per-architecture edge tags are deleted from both registries after
successful aggregate publication. Artifactory cleanup deletes only
`artifactory/docker-builds/<product>/<tag>/list.manifest.json` and verifies that
a subsequent GET returns 404. The Docker delete-by-tag API can return success
without removing tags whose child manifests are shared by an aggregate; it is
not used as cleanup evidence. For the controlled SBOM path, an exit trap
also removes already-processed temporary tags when aggregate generation,
verification, signing or attestation fails. A failed run remains failed. A rerun
must include the build stage so new per-arch tags and same-run SBOM artifacts are
available; deploy cannot silently reuse stale or cross-run SBOMs.
