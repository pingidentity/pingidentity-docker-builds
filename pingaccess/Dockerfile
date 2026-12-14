#- # Ping Identity DevOps Docker Image - `pingaccess`
#-
#- This docker image includes the Ping Identity PingAccess product binaries
#- and associated hook scripts to create and run both PingAccess Admin and
#- Engine nodes.
#-
#- ## Related Docker Images
#-
#- - `pingbase-java` (Ping-provided base image) - Parent Image

#################################################################################

# Top level ARGS used in all FROM commands
ARG ARCH
# Keep DEPS: the alpine product-staging stage downloads product bits through
# the deps pull-through registry.
ARG DEPS
# Base image adoption: CI passes BASE_IMAGE (+ JAVA_LINK for JVM
# products). Production CI fail-fasts on unmapped jvm ids before ever
# reaching here.
ARG BASE_IMAGE
ARG JAVA_LINK
ARG TARGETARCH

#################################################################################

# Always use alpine to download product bits (pinned here: the
# LATEST_ALPINE_VERSION build-arg was retired with the carrier-image
# mechanics — keep this pin in sync with build_foundation.sh
# and the alpine shim pins in the versions.json files).
FROM ${DEPS}alpine:3.24.4 AS product-staging

# ARGS used in get-product-bits.sh RUN command
ARG ARTIFACTORY_URL
ARG PRODUCT
ARG SNAPSHOT_URL
ARG VERBOSE
ARG VERSION

# Get libxml2-utils for get-product-bits.sh
RUN apk --no-cache --update add libxml2-utils

# Get Ping-wide common scripts from the build context (the old
# pingcommon carrier image is retired — plain build inputs now).
COPY ["runtime/common/get-product-bits.sh","/opt/get-product-bits.sh"]

# Get local filesystem product bits if present
COPY ["pingaccess/tmp/", "/tmp/"]

# Download the product bits
RUN /opt/get-product-bits.sh --product ${PRODUCT} --version ${VERSION} \
    && unzip -q /tmp/product.zip -d /tmp/ \
        -x pingaccess-*/sdk/* \
        -x *.bat \
        -x *.dll \
        -x *.exe \
    && mv /tmp/pingaccess-* /opt/server

#################################################################################

FROM ${BASE_IMAGE} AS final-staging

# Ping-provided base images end at USER 9031:0; staging RUN steps run as root.
USER 0:0
# Re-declared: top-level ARGs are not inherited into stage RUN scope.
ARG JAVA_LINK
# Multi-arch: buildx populates TARGETARCH per platform; used to
# resolve the arch-suffixed Bellsoft JVM dir in UBI bases when JAVA_LINK is
# unsuffixed. Re-declared: top-level ARGs are not inherited into stage scope.
ARG TARGETARCH
# Preserve the JAVA_HOME=/opt/java contract (pingbase env + PATH); the link
# target lives inside the Ping-provided base image. JAVA_LINK may be
# unsuffixed for multi-arch buildx or arch-suffixed for UBI bases
# (bellsoft-javaNN-lite.x86_64/.aarch64; alpine is suffix-free). With
# TARGETARCH set and the plain path missing, the arch suffix is appended.
# A wrong link still fails the build.
RUN if test -n "${JAVA_LINK}"; then \
        _link="${JAVA_LINK}"; \
        if ! test -d "${_link}" && test -n "${TARGETARCH}"; then \
            case "${TARGETARCH}" in \
                amd64) _suffix=x86_64 ;; \
                arm64) _suffix=aarch64 ;; \
                *) _suffix="${TARGETARCH}" ;; \
            esac; \
            test -d "${_link}.${_suffix}" && _link="${_link}.${_suffix}"; \
        fi; \
        if test -d "${_link}"; then \
            ln -s "${_link}" /opt/java; \
        else \
            echo "ERROR: JAVA_LINK target '${JAVA_LINK}' (or arch variant) not found in base image" >&2; exit 1; \
        fi; \
    fi

# get the product bits FIRST
COPY --from=product-staging ["/opt/","/opt/"]

# get Ping-wide common scripts
#   this needs to happen after the bits have been laid down
#   so they can be patched
COPY ["runtime/common/","/opt/"]

# apply product-specific hooks and patches
COPY ["pingaccess/opt","/opt"]

# add legal information in licenses directory
COPY --from=product-staging ["/opt/server/legal/","/licenses/"]

# Run build
RUN ["/opt/build.sh"]

#################################################################################

# The final image (Ping-provided base image — final-stage unification; the v1
# pingbase env-carrier stage is retired, so the env vars it used to supply
# to the hook framework are re-declared below).
FROM ${BASE_IMAGE}
# Image version and git revision, set by build process of the docker build
ARG IMAGE_VERSION="undefined"
ARG IMAGE_GIT_REV=""
ARG DATE
ARG LICENSE_VERSION
ARG VERSION

LABEL	name="Ping Identity Docker Image" \
        maintainer="devops_program@pingidentity.com" \
		license="Ping Identity Proprietary" \
		vendor="Ping Identity Corp."

# If an env variable is needed to set other env variables, it must be
# set in a separate statement before it is needed (no line continuation)

# the image base /might/ be changed at build-time but
# be aware that the entrypoint will have to be
# overridden to reflect the change
#-- Location of the top level directory where everything is located in
#-- image/container
ARG BASE
ENV BASE=${BASE:-/opt} \
#-- the default administrative user for PingData
    ROOT_USER="administrator" \
    JAVA_HOME=/opt/java
#-- Path to the staging area where the remote and local server profiles
#-- can be merged
ENV STAGING_DIR=${BASE}/staging \
#-- Path to the runtime volume
    OUT_DIR=${BASE}/out
#-- Path from which the runtime executes
ENV SERVER_ROOT_DIR=${OUT_DIR}/instance
#-- Location of a local server-profile volume
ENV IN_DIR=${BASE}/in \
#-- Path to the server bits
    SERVER_BITS_DIR=${BASE}/server \
#-- Path to a volume generically used to export or backup data
    BAK_DIR=${BASE}/backup \
#-- Path to a volume generically used for logging
    LOGS_DIR=${BASE}/logs \

# Legal requirement to explicitly accept the terms of the PingIdentity License
#-- Must be set to 'YES' for the container to start
    PING_IDENTITY_ACCEPT_EULA=NO \

#-- File name for devops-creds passed as a Docker secret
    PING_IDENTITY_DEVOPS_FILE=devops-secret \


#-- Path to a manifest of files expected in the staging dir on first image startup
    STAGING_MANIFEST=${BASE}/staging-manifest.txt \
#-- Whether to clean the staging dir when the image starts
    CLEAN_STAGING_DIR=false \
#-- Default path to the secrets
    SECRETS_DIR=/run/secrets \
#-- Path to the topology file
    TOPOLOGY_FILE=${STAGING_DIR}/topology.json \
#-- Path where all the hooks scripts are stored
    HOOKS_DIR=${STAGING_DIR}/hooks \
#-- Environment Property file use to share variables between scripts in container
    CONTAINER_ENV=${STAGING_DIR}/.env \

#-- Path where the remote server profile is checked out or cloned before
#-- being staged prior to being applied on the runtime
    SERVER_PROFILE_DIR=/tmp/server-profile \
#-- A valid git HTTPS URL (not ssh)
    SERVER_PROFILE_URL="" \
#-- When set to "true", the server profile git URL will not be printed to container output.
    SERVER_PROFILE_URL_REDACT=true \
#-- A valid git branch (optional)
    SERVER_PROFILE_BRANCH="" \
#-- The subdirectory in the git repo
    SERVER_PROFILE_PATH="" \
#-- Whether to update the server profile upon container restart
    SERVER_PROFILE_UPDATE="false" \

#-- Requires strict checks on security
    SECURITY_CHECKS_STRICT=false \
#-- Perform a check for filenames that may violate security (i.e. secret material)
    SECURITY_CHECKS_FILENAME="*.jwk *.pin" \

#-- If this is set to true, then the container will provide a hard warning and continue.
    UNSAFE_CONTINUE_ON_ERROR="" \
#-- License directory
    LICENSE_DIR="${SERVER_ROOT_DIR}" \
#-- PD License directory. Separating from above LICENSE_DIR to differentiate for different products
    PD_LICENSE_DIR="${STAGING_DIR}/pd.profile/server-root/pre-setup" \
#-- The command-line options to provide to the startup command when
#-- the container starts with the server in the foreground. This is the
#-- normal start flow for the container
    STARTUP_FOREGROUND_OPTS="" \
#-- The command-line options to provide to the startup command when
#-- the container starts with the server in the background. This is the
#-- debug start flow for the container
    STARTUP_BACKGROUND_OPTS="" \

    PING_IDENTITY_DEVOPS_KEY_REDACT=true \

#-- A whitespace separated list of log files to tail to the container
#-- standard output - DO NOT USE WILDCARDS like /path/to/logs/*.log
    TAIL_LOG_FILES="" \

#-- If 'true', the output logs will be colorized with GREENs and REDs,
#-- otherwise, no colorization will be done.  This is good for tools
#-- that monitor logs and colorization gets in the way.
    COLORIZE_LOGS=true \

#-- Location default value
#-- If PingDirectory is deployed in multi cluster mode, that is, 
#-- K8S_CLUSTER, K8S_CLUSTERS and K8S_SEED_CLUSTER are defined,
#-- LOCATION is ignored and K8S_CLUSTER is used as the location
    LOCATION=Docker \
#-- Validation toggle for LOCATION: true to require any string denoting a
#-- logical/physical location, false to disable the check
    LOCATION_VALIDATION=true \

#-- Heap size (for java products)
    MAX_HEAP_SIZE=384m \

    JVM_TUNING="AGGRESSIVE" \

#-- Percentage of the container memory to allocate to PingFederate JVM
#-- DO NOT set to 100% or your JVM will exit with OutOfMemory errors and the container will terminate
    JAVA_RAM_PERCENTAGE=75.0 \

#-- Triggers verbose messages in scripts using the set -x option.
    VERBOSE=false \

#-- Set the server in debug mode, with increased output
    PING_DEBUG=false \

#-- The name of Ping product, i.e. PingFederate, PingDirectory - must be a valid Ping product type.
#-- This variable should be overridden by child images. 
    PING_PRODUCT="" \
#-- Validation toggle for PING_PRODUCT: true to require a valid Ping product
#-- type (e.g. PingFederate,PingDirectory), false to disable the check
    PING_PRODUCT_VALIDATION=true \

#-- List of setup arguments passed to Ping Data setup-arguments.txt file
    ADDITIONAL_SETUP_ARGS="" \

#-- Port over which to communicate for LDAP
    LDAP_PORT=1389 \
#-- Port over which to communicate for LDAPS
    LDAPS_PORT=1636 \
#-- Port over which to communicate for HTTPS
    HTTPS_PORT=1443 \
#-- Port for monitoring over JMX protocol
    JMX_PORT=1689 \

#-- The type of orchestration tool used to run the container, normally
#-- set in the deployment (.yaml) file.  Expected values include:
#-- - compose
#-- - swarm
#-- - kubernetes
#-- Defaults to blank (i.e. No type is set)
    ORCHESTRATION_TYPE="" \

#-- Base DN for user data
    USER_BASE_DN=dc=example,dc=com \
#-- Variable with a literal value of '$', to avoid unwanted variable substitution
    DOLLAR='$' \
#-- PD (PingDirectory) public hostname that may be used in redirects
    PD_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PD (PingDirectory) private hostname
    PD_ENGINE_PRIVATE_HOSTNAME="pingdirectory" \
#-- PDP (PingDirectoryProxy) public hostname that may be used in redirects
    PDP_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PDP (PingDirectoryProxy) private hostname
    PDP_ENGINE_PRIVATE_HOSTNAME="pingdirectoryproxy" \
#-- PDS (PingDataSync) public hostname that may be used in redirects
    PDS_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PDS (PingDataSync) private hostname
    PDS_ENGINE_PRIVATE_HOSTNAME="pingdatasync" \
#-- PAZ (PingAuthorize) public hostname that may be used in redirects
    PAZ_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PAZ (PingAuthorize) private hostname
    PAZ_ENGINE_PRIVATE_HOSTNAME="pingauthorize" \
#-- PAZP (PingAuthorize-PAP) public hostname that may be used in redirects
    PAZP_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PAZP (PingAuthorize-PAP) private hostname
    PAZP_ENGINE_PRIVATE_HOSTNAME="pingauthorizepap" \
#-- PF (PingFederate) engine public hostname that may be used in redirects
    PF_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PF (PingFederate) engine private hostname
    PF_ENGINE_PRIVATE_HOSTNAME="pingfederate" \
#-- PF (PingFederate) admin public baseurl that may be used in redirects
    PF_ADMIN_PUBLIC_BASEURL="https://localhost:9999" \
#-- PF (PingFederate) admin public hostname that may be used in redirects
    PF_ADMIN_PUBLIC_HOSTNAME="localhost" \
#-- PF (PingFederate) admin private hostname
    PF_ADMIN_PRIVATE_HOSTNAME="pingfederate-admin" \
#-- PA (PingAccess) engine public hostname that may be used in redirects
    PA_ENGINE_PUBLIC_HOSTNAME="localhost" \
#-- PA (PingAccess) engine private hostname
    PA_ENGINE_PRIVATE_HOSTNAME="pingaccess" \
#-- PA (PingAccess) admin public hostname that may be used in redirects
    PA_ADMIN_PUBLIC_HOSTNAME="localhost" \
#-- PA (PingAccess) admin private hostname
    PA_ADMIN_PRIVATE_HOSTNAME="pingaccess-admin" \
#-- DN of the server root user
    ROOT_USER_DN="cn=${ROOT_USER}" \
    ENV="${BASE}/.profile" \

#-- Default shell prompt (i.e. productName:hostname:workingDir)
    PS1="\${PING_PRODUCT}:\h:\w\n> " \

#-- PATH used by the container
    PATH="${JAVA_HOME}/bin:${BASE}:${SERVER_ROOT_DIR}/bin:${PATH}"

# VOLUME [ "${BAK_DIR}" "${IN_DIR}" "${OUT_DIR}" "${LOGS_DIR}" ]
WORKDIR ${BASE}

# Embed license.txt in /license directory of container
COPY --from=final-staging "/licenses/" "/licenses/"
# Legal pointer (was shipped by the v1 pingbase carrier as /licenses/license.txt;
# re-homed to the build context for the Ping-provided base image, which ships no /licenses).
COPY ["legal/license.txt", "/licenses/license.txt"]

ENTRYPOINT [ "/sbin/tini", "--", "/opt/bootstrap.sh" ]
CMD [ "start-server" ]

#-- Exact container image build-variant identifier (<product-version>-<shim-long-tag>-<JVM-id>),
#-- automatically set at build time for image metadata and startup/reporting information;
#-- not used to configure the product version
ENV IMAGE_VERSION=${IMAGE_VERSION} \
    IMAGE_GIT_REV=${IMAGE_GIT_REV} \
    DATE=${DATE} \
    PING_PRODUCT_VERSION=${VERSION} \
#-- Ping product name
    PING_PRODUCT="PingAccess" \
#-- License directory
    LICENSE_DIR="${SERVER_ROOT_DIR}/conf" \
#-- Name of license file
    LICENSE_FILE_NAME=pingaccess.lic \
#-- Short name used when retrieving license from License Server
    LICENSE_SHORT_NAME=PA \
#-- Version used when retrieving license from License Server
    LICENSE_VERSION=${LICENSE_VERSION} \
#-- PA_RUN_PA_OPERATIONAL_MODE will override this value for PingAccess 7.3 and later.
    OPERATIONAL_MODE="STANDALONE" \
#-- Initial login handle for the FIRST-BOOT administrator only. PA 9.x seeds a
#-- fresh install's administrator with this product-internal default (the PA
#-- server reads neither PA_ADMIN_PASSWORD_INITIAL nor PING_IDENTITY_PASSWORD
#-- when creating the first-boot admin); hook 83-change-password uses it to
#-- authenticate once and immediately rotate the credential to
#-- PING_IDENTITY_PASSWORD (or PING_IDENTITY_PASSWORD_FILE - required, images
#-- ship no default administrator password). Deliberately retained while
#-- sibling defaults (2FederateM0re) are removed: this value is a public,
#-- documented product default (docs.pingidentity.com,
#-- pa_accessing_the_admin_console) that the container cannot change, not a
#-- configurable credential - it is never the end-state administrator password.
#-- If the PA product later removes or replaces its first-boot default, update
#-- this ENV and hook 83-change-password.sh together.
    PA_ADMIN_PASSWORD_INITIAL="2Access" \
#-- Administrator password for the admin API (or PING_IDENTITY_PASSWORD_FILE).
#-- Required: images ship no default password. Hook 83-change-password rotates
#-- the first-boot administrator (seeded with PA_ADMIN_PASSWORD_INITIAL above)
#-- to this value on every boot.
    PING_IDENTITY_PASSWORD= \
#-- The command that the entrypoint will execute in the foreground to
#-- instantiate the container
    STARTUP_COMMAND="${SERVER_ROOT_DIR}/bin/run.sh" \
#-- Files tailed once container has started
    TAIL_LOG_FILES=${SERVER_ROOT_DIR}/log/pingaccess.log \
#-- Default port for PA Admin API and console
#-- Ignored when using PingIdentity Helm charts
    PA_ADMIN_PORT=9000 \
#-- Default port when clustering PA primary administrative node
#-- Ignored when using PingIdentity Helm charts
    PA_ADMIN_CLUSTER_PORT=9090 \
#-- Percentage of the container memory to allocate to PingAccess JVM
#-- DO NOT set to 100% or your JVM will exit with OutOfMemory errors and the container will terminate
    JAVA_RAM_PERCENTAGE=60.0 \
#-- Turns on FIPS mode (currently with the Bouncy Castle FIPS provider)
#-- set to exactly "true" lowercase to turn on
#-- set to anything else to turn off
#-- PA_FIPS_MODE_PA_FIPS_MODE will override this for PingAccess 7.3 and later.
    FIPS_MODE_ON=false \

#-- Defines a variable to allow showing library versions in the output at startup
#-- default to true
    SHOW_LIBS_VER="true" \

#-- Defines a variable to allow showing library version prior to patches being applied
#-- default to false
#-- This is helpful to ensure that the patch process updates all libraries affected
    SHOW_LIBS_VER_PRE_PATCH="false" \     

# pingaccess comes ootb listening on 3000 but it is more natural for https traffic to be listened for on 443
    PA_ENGINE_PORT=3000 \

#-- wait-for timeout for 80-post-start.sh hook script
#-- How long to wait for the PA Admin console to be available
    ADMIN_WAITFOR_TIMEOUT=300

# the method by which the framework can assess whether the container is viable or not
HEALTHCHECK --interval=31s --timeout=29s --start-period=241s --retries=7 CMD [ "liveness.sh" ]

LABEL name="${PING_PRODUCT}" \
      version="${IMAGE_VERSION}" \
      release="${IMAGE_GIT_REV}" \
      date="${DATE}" \
      summary="PingAccess is an identity-enabled access management product that protects web applications and APIs by applying security policies to client requests." \
      description="PingAccess allows you to protect sites, APIs, and other resources using rules and other authentication criteria. It works in conjunction with PingFederate or other common token providers with the OAuth 2.0 and OpenID Connect (OIDC) protocols to integrate identity-based access management policies through a federated corporate identity store using open standards access protocols." \
      maintainer="support@pingidentity.com" \
      license="Ping Identity Proprietary" \
      vendor="Ping Identity Corp." \
      io.k8s.description="PingAccess allows you to protect sites, APIs, and other resources using rules and other authentication criteria. It works in conjunction with PingFederate or other common token providers with the OAuth 2.0 and OpenID Connect (OIDC) protocols to integrate identity-based access management policies through a federated corporate identity store using open standards access protocols." \
      io.k8s.display-name="${PING_PRODUCT}" \
      url="https://www.pingidentity.com"

EXPOSE ${PA_ADMIN_PORT} ${PA_ENGINE_PORT} ${HTTPS_PORT}
COPY --from=final-staging ["/opt","/opt"]
COPY --from=final-staging ["/etc/motd","/etc/motd"]

# RUN ["/opt/build.sh"]

# install_deps needs root (apk/yum); the Ping-provided base image ends at USER 9031:0,
# force root for the run.
USER 0:0
# The Ping-provided alpine base ships tini at /sbin/tini; the ubi9 base ships it at
# /usr/local/bin/tini. Normalize so the absolute
# ENTRYPOINT ["/sbin/tini",...] works on both (no-op on alpine).
RUN test -x /sbin/tini || ln -s /usr/local/bin/tini /sbin/tini

RUN ["/opt/install_deps.sh"]

# Switch to the default non-root user created in build.sh
USER 9031:0

#- ## Running a PingAccess container
#-
#- To run a PingAccess container:
#-
#- ```shell
#-   docker run \
#-            --name pingaccess \
#-            --publish 9000:9000 \
#-            --publish 443:1443 \
#-            --detach \
#-            --env SERVER_PROFILE_URL=https://github.com/pingidentity/pingidentity-server-profiles.git \
#-            --env SERVER_PROFILE_PATH=getting-started/pingaccess \
#-            --env PING_IDENTITY_ACCEPT_EULA=YES \
#-            --env PING_IDENTITY_PASSWORD=<choose-a-password> \
#-            --env PING_IDENTITY_DEVOPS_USER \
#-            --env PING_IDENTITY_DEVOPS_KEY \
#-            --tmpfs /run/secrets \
#-            pingidentity/pingaccess:edge
#- ```
#-
#- Follow Docker logs with:
#-
#- ```
#- docker logs -f pingaccess
#- ```
#-
#- If using the command above with the embedded [server profile](https://devops.pingidentity.com/reference/config/), log in with:
#-
#- - https://localhost:9000
#-   - Username: Administrator
#-   - Password: the PING_IDENTITY_PASSWORD value you supplied (the container fails to start without it)
