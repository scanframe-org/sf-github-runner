# Build from the repository root after running ./actions-runner/src/dev.sh layout Release linux-x64.
ARG BASE_IMG="myoung34/github-runner"
FROM ${BASE_IMG}
RUN ls -la
RUN rm -rf /actions-runner
COPY --chown=runner _layout/ /actions-runner/
