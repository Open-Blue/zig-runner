# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# The published default image with Ubuntu's updates as one more layer (image-updates.yml).
ARG BASE
# hadolint ignore=DL3006
FROM ${BASE}
ARG SCRIPT
# 10: nothing to update (set_up.zig, `up_to_date_code`).
RUN sh -c "$SCRIPT" || [ $? = 10 ]
