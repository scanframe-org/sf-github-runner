#!/usr/bin/env bash

set -euo pipefail

script_dir="$(cd "$(dirname "${0}")" && pwd)"
script_name="$(basename "${BASH_SOURCE[0]}")"

zip_name="runner-externals.zip"

# Hack to get this script top create a zip file when this script replaces the entrypoint.
if [[ -f /.dockerenv ]]; then
	if cd /actions-runner && [[ -d externals ]]; then
		zip -qr "/export/${zip_name}" externals
		ls -la "/export/${zip_name}"
		exit 0
	fi
	exit 1
fi

base_img="myoung34/github-runner"
base_img_tag="2.338.0"
runner_version="$(tr -d '[:space:]' <"${script_dir}/actions-runner/src/runnerversion")"
img_name="github-runner"
img_tag="${runner_version}"
platform="amd64"
local_image="${platform}/${img_name}:${img_tag}"
docker_file="${script_dir}/runner/Dockerfile"
docker_context="${script_dir}/actions-runner"
credentials_file=".credentials"
runner_hook="${script_dir}/runner/job-started.sh"
mount_dir="/tmp/runner-externals"
zip_dir="/tmp"
runner_suffix=""

function show_help {
	cat <<EOF
Usage: ${script_name} [--help] <command> [arguments]

Build, publish, and operate the custom GitHub Actions runner image.
Image: ${local_image}

Commands:
  clean         Remove runner build outputs and the _layout, _dotnetsdk and _downloads directories
  runner        Builds/assembles actions-runner binaries and files for the image in the '_layout' directory by
                passing the arguments to 'dev.sh' script which allows to use 3 arguments:
                  1: Command build(b), test(t), layout(l), package(p), or format(f)
                  2: Built type 'Release' or 'Debug' as second argument.
                  3: Platform 'linux-64' or 'linux-x86' or 'linux-arm64'.
                Defaults to 'layout Release linux-x64'
  image         Build the Docker image and tag it for the private registry.
  imagex        Build with Docker 'buildx' and load it locally.
  zip-file      Creates a zip-file in directory '${zip_dir}' when it does not exist yet.
  zip-mount     Fuse mount the externals directory.
  zip-umount    Fuse unmount the externals directory.
  run           Run the organization runner in the foreground (stops after one job).
  start         Start the organization runner in the background.
  remove        Removes a container started with 'start'.
  stop          Stop the named runner container.
  kill          Kill the named runner container.
  status        Show the named runner container.
  attach        Open a Bash shell in the runner container.
  exec          Execute a command in the container using a bash shell.
  push          Push the image to the private registry.
  pull          Pull the image from the private registry.
  docker-push   Push the versioned image to Docker Hub.
  docker-latest Push the image to Docker Hub with the latest tag.

Combi-commands:
  build-image   Execute command runner and image sequentially.
  do-run        Executes zip-file, zip-mount and finally run in a loop.
  do-start      Executes zip-file, zip-mount and start for background operation.
  do-status     Executes status command in a loop.

Runner settings are read from ${credentials_file}. Required runner values:
  GITHUB_PAT, GITHUB_ORG, GITHUB_RUNNER_NAME
Optional values:
  RUNNER_LABELS (defaults to 'sf-build')
Registry settings:
  NEXUS_REPOSITORY (private registry), DOCKER_USER (Docker Hub)

Examples:
  Build runner only:
    ./${script_name} runner build Release linux-x64
  From scratch:
    ./${script_name} runner
    ./${script_name} image
    ./${script_name} push
    ./${script_name} zip-file
    ./${script_name} zip-mount
    ./${script_name} start
EOF
}

if [[ $# -eq 0 || "$1" == "-h" || "$1" == "--help" ]]; then
	show_help
	exit 0
fi

cmd="$1"
shift

if [[ ! -r "${script_dir}/${credentials_file}" ]]; then
	echo "Credentials file is required and created: ${credentials_file}" >&2
	cat <<EOD > "${script_dir}/${credentials_file}"
# Include for scripts needing credentials for scripts automating access.
NEXUS_SERVER_URL="https://nexus.example.com"
NEXUS_REPOSITORY="nexus.example.com"
NEXUS_USER="nexus-user"
NEXUS_PASSWORD="nexus-password"
NEXUS_REPO_NAME="docker"

DOCKER_USER="my-name"

GITHUB_ORG="scanframe-org"
GITHUB_PAT="github_pat_???????????????"
GITHUB_RUNNER_NAME="sf-build"

EOD
	exit 1
fi
# shellcheck source=/dev/null
source "${script_dir}/${credentials_file}"

container_name="${GITHUB_RUNNER_NAME}${runner_suffix}"
runner_workdir="/tmp/runner${runner_suffix}"

function require_setting {
	local name="$1"
	if [[ -z "${!name:-}" ]]; then
		echo "Required setting '${name}' is missing from: ${credentials_file}" >&2
		exit 1
	fi
}

function require_registry {
	require_setting NEXUS_REPOSITORY
	registry_image="${NEXUS_REPOSITORY%/}/${platform}/${img_name}:${img_tag}"
}

function prepare_runner {
	require_setting GITHUB_PAT
	require_setting GITHUB_ORG
	require_setting GITHUB_RUNNER_NAME
	if [[ ! "${container_name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
		echo "Runner name produces an invalid Docker container name: ${container_name}" >&2
		exit 1
	fi
	if [[ ! -x "${runner_hook}" ]]; then
		echo "Runner job-started hook is not executable: ${runner_hook}" >&2
		exit 1
	fi
}

function ensure_container_does_not_exist {
	if docker container inspect "${container_name}" >/dev/null 2>&1; then
		echo "Container '${container_name}' already exists; stop/remove it before creating another." >&2
		exit 1
	fi
}

function do_command {
	local cmd="$1"
	shift
	case "${cmd}" in

	clean)
		echo 'Removing runner build binaries and added directories.'
		pushd "${script_dir}/actions-runner" >/dev/null
		find . -type d -regextype posix-extended \
			-regex '^\./(_layout|_downloads|_dotnetsdk|src/(Runner\.(Common|Listener|Worker|PluginHost|Sdk|Plugins)|Test)/(bin|obj))$' \
			-print -exec rm -r {} +
		popd >/dev/null
		;;

	runner)
		pushd "${script_dir}/actions-runner/src" >/dev/null
		./dev.sh "${1:-layout}" "${2:-Release}" "${3:-linux-x64}"
		popd >/dev/null
		;;

	image | imagex)
		require_registry
		if [[ "${base_img_tag}" != "${runner_version}" ]]; then
			echo "Dockerfile base version '${base_img_tag}' does not match src/runnerversion '${runner_version}'" >&2
			exit 1
		fi
		layout_missing=()
		for item in bin config.sh env.sh externals run-helper.cmd.template run-helper.sh.template run.sh safe_sleep.sh; do
			if [[ ! -e "${docker_context}/_layout/${item}" ]]; then
				layout_missing+=("${item}")
			fi
		done
		if [[ ${#layout_missing[@]} -gt 0 ]]; then
			echo "Runner layout is incomplete; missing: ${layout_missing[*]}" >&2
			echo "Build it with: ${script_name} runner" >&2
			exit 1
		fi
		build_args+=("BASE_IMG=${base_img}:${base_img_tag}")
		build_command=(docker build)
		if [[ "${cmd}" == "buildx" ]]; then
			build_command=(docker buildx build)
			build_command+=(--load)
		fi
		build_command+=(--progress plain)
		build_command+=(--platform "linux/${platform}")
		build_command+=(--file "${docker_file}")
		build_command+=(--tag "${local_image}")
		build_command+=(--network host)
		for arg in "${build_args[@]}"; do
			build_command+=(--build-arg "${arg}")
		done
		build_command+=("${docker_context}")
		"${build_command[@]}"
		docker image tag "${local_image}" "${registry_image}"
		;;

	push)
		require_registry
		docker image push "${registry_image}"
		;;

	pull)
		require_registry
		docker image pull "${registry_image}"
		docker image tag "${registry_image}" "${local_image}"
		;;

	docker-push | docker-latest)
		require_setting DOCKER_USER
		dockerhub_image="${DOCKER_USER}/${platform}-${img_name}"
		if [[ "${cmd}" == "docker-push" ]]; then
			dockerhub_tag="${img_tag}"
		else
			dockerhub_tag="latest"
		fi
		docker image tag "${local_image}" "${dockerhub_image}:${dockerhub_tag}"
		docker image push "${dockerhub_image}:${dockerhub_tag}"
		;;

	run | start)
		prepare_runner
		#
		docker_command=(docker run)
		docker_command+=(--name "${container_name}")
		docker_command+=(--network host)
		docker_command+=(--privileged)
		docker_command+=(--security-opt label:disable)
		mkdir -p "${runner_workdir}/data"
		#docker_command+=(--env "CONFIGURED_ACTIONS_RUNNER_FILES_DIR=${runner_workdir}/data")
		docker_command+=(--env "DISABLE_AUTOMATIC_DEREGISTRATION=true")
		# Enable debugging on container.
		docker_command+=(--env "DEBUG_OUTPUT=true")
		# Enable debugging on the action runner.
		docker_command+=(--env "ACTIONS_RUNNER_DEBUG=true")
		docker_command+=(--env "ACCESS_TOKEN=${GITHUB_PAT}")
		docker_command+=(--env "RUNNER_SCOPE=org")
		docker_command+=(--env "ORG_NAME=${GITHUB_ORG}")
		docker_command+=(--env "RUNNER_NAME=${container_name}")
		docker_command+=(--env "RUNNER_WORKDIR=${runner_workdir}/work")
		docker_command+=(--env "LABELS=${RUNNER_LABELS:-sf-build}")
		docker_command+=(--env "EPHEMERAL=true")
		docker_command+=(--env "UNSET_CONFIG_VARS=true")
		docker_command+=(--env "DISABLE_AUTO_UPDATE=true")
		docker_command+=(--env "ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/runner-hooks/job-started.sh")
		docker_command+=(--env "RUN_AS_ROOT=false")
		# Check if the externals is mounted.
		if mountpoint -q "${mount_dir}"; then
			externals_host_path="${mount_dir}/externals"
			echo "Using mounted externals at: ${externals_host_path}"
			docker_command+=(--volume "${externals_host_path}:${externals_host_path}")
		# Check if the mount directory is empty.
		elif [[ -z "$(ls -A "${mount_dir}/externals")" ]]; then
			externals_host_path="${mount_dir}/externals"
			docker_command+=(--volume "${mount_dir}:${mount_dir}")
		# Check if the original directory exists.
		elif [[ -d "/actions-runner/externals" ]]; then
			externals_host_path="/actions-runner/externals"
			echo "Using externals at: ${externals_host_path}"
			docker_command+=(--volume "${externals_host_path}:${externals_host_path}")
		# Report and suggest.
		else
			echo "Missing directory: zip mount directory '${mount_dir}' or original '/actions-runner/externals'!"
			echo "Consider mounting the '${zip_name}' using command: $0 zip-mount"
			exit 1
		fi
		docker_command+=(--env "RUNNER_EXTERNALS_HOST_PATH=${externals_host_path}")
		echo "RUNNER_EXTERNALS_HOST_PATH passed to runner: ${externals_host_path}"
		if [[ -x "${externals_host_path}/node24/bin/node" ]]; then
			echo "Node runtime verified at: ${externals_host_path}/node24/bin/node"
		else
			echo "WARNING: Node runtime not found/executable at: ${externals_host_path}/node24/bin/node" >&2
		fi
		docker_command+=(--volume /var/run/docker.sock:/var/run/docker.sock)
		docker_command+=(--volume "${runner_workdir}:${runner_workdir}")
		docker_command+=(--volume "${runner_hook}:/opt/runner-hooks/job-started.sh:ro")
		# Run the container.
		if [[ "${cmd}" == "run" ]]; then
			ensure_container_does_not_exist
			docker_command+=(--rm)
			docker_command+=(--interactive)
			docker_command+=(--tty)
			"${docker_command[@]}" "${local_image}" "$@"
		# Start the container.
		else
			if docker container inspect "${container_name}" >/dev/null 2>&1; then
				if [[ "$(docker container inspect --format '{{.State.Running}}' "${container_name}")" == "true" ]]; then
					echo "Container %s is already running: ${container_name}" >&2
					exit 1
				fi
				docker container start "${container_name}"
			else
				docker_command+=(--detach)
				#docker_command+=(--rm)
				docker_command+=(--restart unless-stopped)
				"${docker_command[@]}" "${local_image}" "$@"
			fi
		fi
		return $?
		;;

	remove)
		docker container remove "${container_name}"
		return $?
		;;

	stop | kill)
		if ! docker container inspect "${container_name}" >/dev/null 2>&1; then
			echo "Container does not exist: ${container_name}"
		elif [[ "$(docker container inspect --format '{{.State.Running}}' "${container_name}")" != "true" ]]; then
			echo "Container is not running: ${container_name}"
		else
			docker container "${cmd}" "${container_name}"
			return $?
		fi
		;;

	status)
		docker ps --filter name="${container_name}"
		#docker container ls --all --filter "name=${container_name}"
		;;

	attach)
		docker exec --interactive --tty "${container_name}" bash
		return $?
	;;

	exec)
		docker exec "${container_name}" bash -c "${*}"
		return $?
		;;

	inspect)
		docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${container_name}" | sed -n '/^RUNNER_EXTERNALS_HOST_PATH=/p'
		docker inspect --format '{{json .Mounts}}' "${container_name}" | jq
		;;

	zip-file)
		# Create a zip file from the containers '/actions-runner/externals' directory in the designated directory.
		# Check if the file already exists.
		if [[ -f "${zip_dir}/${zip_name}" ]]; then
			echo "Zip file already exists at: ${zip_dir}/${zip_name}"
		else
			require_registry
			docker_command=(docker run)
			docker_command+=(--network host)
			docker_command+=(--rm)
			docker_command+=(--hostname exporter)
			docker_command+=(--user "$(id -u):$(id -g)")
			docker_command+=(--volume "${zip_dir}:/export")
			# Override the entrypoint script.
			docker_command+=(--volume "${script_dir}/${script_name}:/entrypoint.sh")
			docker_command+=(--workdir "/actions-runner")
			docker_command+=("${registry_image}")
			if ! "${docker_command[@]}"; then
				echo "Zipping failed of: /actions-runner/externals"
				return $?
			fi
		fi
		;;

	zip-mount)
		if ! command -v fuse-zip; then
			echo "Missing command: fuse-zip"
		fi
		if mountpoint -q "${mount_dir}"; then
			echo "Already mounted: ${mount_dir}"
		elif [[ ! -f "${zip_dir}/${zip_name}" ]]; then
			echo "Missing file: ${zip_dir}/${zip_name}"
			echo "Run first: ./${script_name} zip-file"
		else
			echo "Mounting: ${mount_dir}"
			mkdir --parents "${mount_dir}"
			fuse-zip "${zip_dir}/${zip_name}" "${mount_dir}" -o nonempty,rw,allow_other
		fi
		;;

	zip-umount)
		if ! mountpoint -q "${mount_dir}"; then
			echo "Is NOT mounted: ${mount_dir}"
		else
			echo "Unmounting: ${mount_dir}"
			fusermount -u "${mount_dir}"
		fi
		;;

	*)
		echo "Unknown command: ${cmd}" >&2
		show_help >&2
		exit 1
		;;
	esac
}

case "${cmd}" in
	build-image)
		do_command runner
		do_command image
		;;

	do-run)
		do_command zip-file
		do_command zip-mount
		while do_command run; do
			echo "Re-running..."
		done
		;;

	do-start)
		do_command zip-file
		do_command zip-mount
		do_command start
		;;

	do-status)
		while sleep 1; do
			do_command status
		done
		;;

	*)
		do_command "${cmd}" "${@}"
		;;
esac
