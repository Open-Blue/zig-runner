# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# The default job image with the runner's packages installed: what the runner provisions every
# new machine with (set_up.zig, `provisionScript`), built once here
# and pulled instead (runner/src/steps/provisioned.zig). It holds no copy of that script: the
# "provisioned image" workflow gets the base image, the script and the fingerprint from the runner's
# code (`provisioned-pin.sh fingerprints`) and passes them in. By hand, the runner prints them:
#
#   docker build -f runner/provisioned.Dockerfile \
#     --build-arg BASE="$(runner --provisioned-image=26.04-root | cut -d' ' -f1)" \
#     --build-arg SCRIPT="$(runner --provision-script=26.04-root)" \
#     --build-arg VARIANT=26.04-root --build-arg FINGERPRINT=... <empty directory>
#
# No build context: nothing is copied in.

# hadolint ignore=DL3006
ARG BASE
# The default image, by digest, from the runner.
# hadolint ignore=DL3006
FROM ${BASE}
ARG SCRIPT
ARG VARIANT
ARG FINGERPRINT
# What provisioned-pin.sh checks the registry's copy against: the pin's tag.
LABEL dev.zig-runner.provision-fingerprint="${FINGERPRINT}-${VARIANT}" \
      org.opencontainers.image.source="https://github.com/Open-Blue/zig-runner" \
      org.opencontainers.image.description="The runner's default job image, provisioned (${VARIANT})"
# The runner's own script, run as the runner runs it: `sh -c`, as root.
RUN sh -c "$SCRIPT"
