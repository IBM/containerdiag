#!/bin/sh
# /*******************************************************************************
#  * (c) Copyright IBM Corporation 2023.
#  *
#  * Licensed under the Apache License, Version 2.0 (the "License");
#  * you may not use this file except in compliance with the License.
#  * You may obtain a copy of the License at
#  *
#  *    https://www.apache.org/licenses/LICENSE-2.0
#  *
#  * Unless required by applicable law or agreed to in writing, software
#  * distributed under the License is distributed on an "AS IS" BASIS,
#  * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  * See the License for the specific language governing permissions and
#  * limitations under the License.
#  *******************************************************************************/
# 
# Run specified COMMANDS on a specific pod or all pods of a deployment
# For details, see https://www.ibm.com/support/pages/mustgather-performance-hang-or-high-cpu-issues-websphere-application-server-linux-containers

usage() {
  printf "Usage: %s [options] [-d DEPLOYMENT] [-p POD] COMMANDS...\n" "$(basename "${0}")"
  cat <<"EOF"
             -c CONTAINER: With -m ephemeral, the container in the pod to target (default: first container of the pod)
             -d DEPLOYMENT: Run COMMANDS on all pods in the specified DEPLOYMENT
             -i IMAGE: The image used for the debug pod (default quay.io/ibm/containerdiag)
             -k: By default, this script uses oc if available. This options forces the use of kubectl
             -m MODE: node (default): run in a privileged debug pod on the worker node (requires cluster-admin)
                      ephemeral: run in an ephemeral container in the pod itself (requires kubectl and
                                 permission to update pods/ephemeralcontainers and create pods/exec; does not
                                 require cluster-admin)
             -M: With -m ephemeral, do not download the archive automatically. Instead, print the kubectl cp
                 command and wait for you to run it and then type OK
             -n NAMESPACE: Namespace (optional; defaults to current namespace)
             -p POD: Run COMMANDS on the specified POD
             -q: Do not append the pod name to COMMANDS
             -v: verbose output to stderr

             COMMANDS will be passed to oc debug node along with the pod name at the end
             (unless -q is specified in which case the pod name is not appended)
EOF
  exit 22
}

VERSION="0.1.20230301"
NAMESPACE=""
VERBOSE=0
APPEND=1
CTL="oc"
CTL_DEBUG_FLAGS="-t"
IMAGE="quay.io/ibm/containerdiag:latest"
TARGETDEPLOYMENT=""
TARGETPOD=""
MODE="node"
TARGETCONTAINER=""
AUTODOWNLOAD=1

use_kubectl() {
  CTL="kubectl"
  CTL_DEBUG_FLAGS="-it"
}

command_exists() {
  command -v "${1}" >/dev/null 2>&1
}

OPTIND=1
while getopts "c:d:hi:kMm:n:p:qv?" opt; do
  case "$opt" in
    c)
      TARGETCONTAINER="${OPTARG}"
      ;;
    d)
      TARGETDEPLOYMENT="${OPTARG}"
      ;;
    h|\?)
      usage
      ;;
    i)
      IMAGE="${OPTARG}"
      ;;
    k)
      if ! command_exists kubectl ; then
        echo "ERROR: Could not find the command kubectl on PATH"
        exit 1
      fi
      use_kubectl
      ;;
    M)
      AUTODOWNLOAD=0
      ;;
    m)
      MODE="${OPTARG}"
      if [ "${MODE}" != "node" ] && [ "${MODE}" != "ephemeral" ]; then
        echo "ERROR: Unknown mode ${MODE}. Specify node or ephemeral"
        usage
      fi
      ;;
    n)
      NAMESPACE="${OPTARG}"
      ;;
    p)
      TARGETPOD="${OPTARG}"
      ;;
    q)
      APPEND=0
      ;;
    v)
      VERBOSE=1
      ;;
  esac
done

shift $((OPTIND-1))

if [ "${1:-}" = "--" ]; then
  shift
fi

if ! command_exists oc && ! command_exists kubectl ; then
  echo "ERROR: Could not find the command oc or kubectl on PATH"
  exit 1
elif ! command_exists oc ; then
  use_kubectl
fi

# oc debug does not create ephemeral containers, so ephemeral mode requires kubectl
if [ "${MODE}" = "ephemeral" ]; then
  if ! command_exists kubectl ; then
    echo "ERROR: -m ephemeral requires the command kubectl on PATH"
    exit 1
  fi
  CTL="kubectl"
fi

if [ "${TARGETDEPLOYMENT}" = "" ] && [ "${TARGETPOD}" = "" ]; then
  echo "ERROR: Either -d DEPLOYMENT or -p POD must be specified"
  usage
fi

if [ "${#}" -eq 0 ]; then
  echo "ERROR: Missing COMMANDS"
  usage
fi

printInfo() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S %Z')] $(basename "${0}"): ${*}" | tee -a diag.log
}

printVerbose() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S %Z')] $(basename "${0}"): ${*}" | tee -a diag.log
}

printInfo "Script version ${VERSION} started with ${CTL} and ${IMAGE}"

[ "${VERBOSE}" -eq "1" ] && printVerbose "Commands: ${*}"

# We'll need the namespace, so if they haven't specified it
# get the current one

if [ "${NAMESPACE}" = "" ]; then
  NAMESPACE="$("${CTL}" config view --minify --output 'jsonpath={..namespace}')"
  if [ "${NAMESPACE}" = "" ]; then
    NAMESPACE="default"
  fi
fi

# While kubectl debug -it is attached, the terminal is in raw mode where a newline
# does not return the cursor to the first column, so messages printed from the
# background need an explicit carriage return.
printInfoRaw() {
  JC_MSG="[$(date '+%Y-%m-%d %H:%M:%S %Z')] $(basename "${0}"): ${*}"
  echo "${JC_MSG}" >> diag.log
  printf '\r%s\r\n' "${JC_MSG}"
}

# Wait for run.sh to report that its archive is ready by watching the console
# output that processPodEphemeral tees to a local file, which avoids repeatedly
# calling the API server for the log of the ephemeral container. The line matched
# below (CONTAINERDIAG_READY file=PATH) must stay in sync with run.sh. Wait until
# kubectl debug has ended, which creates ${1}.done. The end is checked before the
# file so that the last output is never missed. Sets READY_FILE to the path of the
# archive in the ephemeral container.
waitEphemeralReady() {
  WR_CONSOLE="${1}"
  while true; do
    WR_ENDED=0
    [ -f "${WR_CONSOLE}.done" ] && WR_ENDED=1
    READY_FILE="$(sed -n 's/.*CONTAINERDIAG_READY file=\([^[:space:]]*\).*/\1/p' "${WR_CONSOLE}" 2>/dev/null | tail -n 1)"
    if [ "${READY_FILE}" != "" ]; then
      return 0
    fi
    if [ "${WR_ENDED}" -eq 1 ]; then
      return 1
    fi
    sleep 2
  done
}

# javathreaddumps.sh collects javacores from /output/javacore* by default but the
# JVM may write them elsewhere. The JVM prints the path of every javacore
# (JVMDUMP010I or JVMDUMP013I, depending on the version) to its stderr, which is
# the container log that only the client can read. So, while the ephemeral
# container waits for the download, find the paths in the target's log, copy those
# javacores out of the same ephemeral container, and delete them from the pod.
# Javacores already collected from the default path are gone by then.
#
# Arguments: pod, target container, ephemeral container, start time (epoch seconds)
collectJavacoresEphemeral() {
  JC_POD="${1}"; JC_TARGET="${2}"; JC_EPH="${3}"; JC_START="${4}"

  # --since is relative to the node's clock so there are no client clock skew issues.
  # The extra 10 seconds are a margin for the time between starting and the first dump.
  JC_SECONDS=$(( $(date +%s) - JC_START + 10 ))
  if ! JC_LOG="$("${CTL}" logs "${JC_POD}" --namespace "${NAMESPACE}" --container "${JC_TARGET}" "--since=${JC_SECONDS}s" 2>/dev/null)"; then
    printInfoRaw "Could not read the log of container ${JC_TARGET} (requires permission to get pods/log); only /output/javacore* was collected"
    return 1
  fi
  JC_ALL="$(echo "${JC_LOG}" \
    | sed -n -e 's/.*JVMDUMP010I Java dump written to \(\/.*javacore[^/[:space:]]*\)[[:space:]]*$/\1/p' \
             -e 's/.*JVMDUMP013I Processed dump event "[^"]*", detail "[^"]*": \(\/.*javacore[^/[:space:]]*\)[[:space:]]*$/\1/p' | sort -u)"

  if [ "${JC_ALL}" = "" ]; then
    printInfoRaw "No javacore paths found in the log of container ${JC_TARGET}; only /output/javacore* was collected"
    return 0
  fi

  # These paths come from the target's output, which the application controls. They
  # are later put into a shell command in the ephemeral container and used to copy
  # and delete files, so only accept absolute paths of safe characters (no spaces,
  # quotes, ;, $, `, or globs). The files are only read and deleted within the
  # target container's own filesystem.
  JC_SAFE='^/[A-Za-z0-9._/-]+$'
  JC_PATHS="$(echo "${JC_ALL}" | grep -E "${JC_SAFE}")"
  if [ "$(echo "${JC_ALL}" | grep -vcE "${JC_SAFE}")" -gt 0 ]; then
    printInfoRaw "Warning: ignoring javacore paths with characters other than letters, digits, '.', '_', '-', and '/'. Use javathreaddumps.sh -c for those."
  fi
  if [ "${JC_PATHS}" = "" ]; then
    return 0
  fi
  JC_LIST="$(echo "${JC_PATHS}" | tr '\n' ' ')"
  JC_LIST="${JC_LIST% }"

  printInfoRaw "Found javacores in the log of container ${JC_TARGET}: ${JC_LIST}"
  printInfoRaw "Copying them from ${JC_EPH}. Wait for this to finish before typing OK."

  JC_OUT="javacores.${JC_EPH}.tar.gz"
  if ! "${CTL}" exec --namespace "${NAMESPACE}" "${JC_POD}" --container "${JC_EPH}" -- \
    sh -c "rm -rf /tmp/jc && mkdir -p /tmp/jc && cd /tmp/jc && podfscp.sh -p ${JC_POD} ${JC_LIST} >/dev/null 2>&1; tar -czf - ." > "${JC_OUT}"; then
    rm -f "${JC_OUT}"
    printInfoRaw "Could not copy the javacores from ${JC_EPH} (requires permission to create pods/exec)"
    return 1
  fi

  if tar -tzf "${JC_OUT}" 2>/dev/null | grep -q '/javacore'; then
    printInfoRaw "Downloaded ${JC_OUT}. Removing the javacores from the pod."
    "${CTL}" exec --namespace "${NAMESPACE}" "${JC_POD}" --container "${JC_EPH}" -- \
      sh -c "podfsrm.sh -p ${JC_POD} ${JC_LIST} >/dev/null 2>&1; rm -rf /tmp/jc"
  else
    rm -f "${JC_OUT}"
    printInfoRaw "The javacores in the log are no longer in the pod, so javathreaddumps.sh already collected them"
  fi
}

# Download the archive from the ephemeral container and then end the ephemeral
# container by creating ${DL_FILE}.downloaded, which run.sh is waiting for. If the
# download fails, the ephemeral container is left running so that the user can run
# the printed kubectl cp command and then type OK.
#
# Arguments: pod, ephemeral container, path of the archive in the ephemeral container
downloadArchiveEphemeral() {
  DL_POD="${1}"; DL_EPH="${2}"; DL_FILE="${3}"

  # The path comes from the output of the ephemeral container, so only accept
  # absolute paths of safe characters
  if ! echo "${DL_FILE}" | grep -qE '^/[A-Za-z0-9._/-]+\.tar\.gz$'; then
    printInfoRaw "Not downloading automatically because the archive path is unexpected: ${DL_FILE}. Download it with kubectl cp and then type OK."
    return 1
  fi

  DL_OUT="$(basename "${DL_FILE}")"
  printInfoRaw "Downloading ${DL_FILE} from ${DL_EPH} to ${DL_OUT}. Wait for this to finish."

  # Download to a temporary name so that a failed run never leaves a corrupt archive.
  # kubectl cp resumes a partial transfer with --retries; gzip -t catches a truncated file.
  DL_OK=0
  if DL_ERR="$("${CTL}" cp "${DL_POD}:${DL_FILE}" "${DL_OUT}.part" --container "${DL_EPH}" --namespace "${NAMESPACE}" --retries=10 2>&1)"; then
    if ! gzip -t "${DL_OUT}.part" 2>/dev/null; then
      DL_ERR="the downloaded file is not a complete gzip archive"
    elif ! mv "${DL_OUT}.part" "${DL_OUT}"; then
      DL_ERR="could not rename ${DL_OUT}.part to ${DL_OUT}"
    else
      DL_OK=1
    fi
  fi

  if [ "${DL_OK}" -eq 1 ]; then
    printInfoRaw "Downloaded ${DL_OUT}. Ending ${DL_EPH}."
    if ! "${CTL}" exec --namespace "${NAMESPACE}" "${DL_POD}" --container "${DL_EPH}" -- touch "${DL_FILE}.downloaded"; then
      printInfoRaw "Could not tell ${DL_EPH} that the download is complete (requires permission to create pods/exec). Type OK to end it."
      return 1
    fi
  else
    rm -f "${DL_OUT}.part"
    printInfoRaw "Error downloading ${DL_FILE} from ${DL_EPH}: $(echo "${DL_ERR}" | tr '\n' ' ')"
    printInfoRaw "${DL_EPH} is still running. Download the archive with the following command and then type OK:"
    printInfoRaw "  ${CTL} cp ${DL_POD}:${DL_FILE} ${DL_OUT} --container=${DL_EPH} --namespace=${NAMESPACE} --retries=999"
    return 1
  fi
}

# Run in the background while kubectl debug is attached. When run.sh reports that its
# archive is ready, collect any javacores found in the target's log (the ephemeral
# container must still be running) and then download the archive.
#
# Arguments: pod, target container, ephemeral container, start time (epoch seconds),
# a file containing the console output of the ephemeral container (see
# processPodEphemeral), whether to discover javacores (0 or 1), whether to download
# the archive (0 or 1)
watchEphemeral() {
  WE_POD="${1}"; WE_TARGET="${2}"; WE_EPH="${3}"; WE_START="${4}"; WE_CONSOLE="${5}"; WE_DISCOVER="${6}"; WE_DOWNLOAD="${7}"

  waitEphemeralReady "${WE_CONSOLE}" || return 1

  if [ "${WE_DISCOVER}" -eq 1 ]; then
    collectJavacoresEphemeral "${WE_POD}" "${WE_TARGET}" "${WE_EPH}" "${WE_START}"
  fi

  if [ "${WE_DOWNLOAD}" -eq 1 ]; then
    downloadArchiveEphemeral "${WE_POD}" "${WE_EPH}" "${READY_FILE}"
  fi
}

processPodEphemeral() {
  POD="${1}"; shift

  CONTAINER="${TARGETCONTAINER}"
  if [ "${CONTAINER}" = "" ]; then
    CONTAINER="$("${CTL}" get pod "${POD}" --namespace "${NAMESPACE}" --output "jsonpath={.spec.containers[0].name}")"
    if [ "${CONTAINER}" = "" ]; then
      printInfo "Error getting the container name for pod ${POD}. Specify one with -c CONTAINER"
      return 1
    fi
    printInfo "Using container ${CONTAINER} of pod ${POD} (specify -c CONTAINER to change)"
  fi

  # Ephemeral containers cannot be removed from a pod, so every run needs a unique name
  EPHEMERALNAME="containerdiag-$(date '+%Y%m%d%H%M%S')"

  if [ "${APPEND}" -eq 1 ]; then
    set -- "${@}" "${POD}"
  fi

  # Unless the user gave javathreaddumps.sh explicit paths with -c, find them from the target's log
  DISCOVER=0
  if [ "$(basename "${1}")" = "javathreaddumps.sh" ]; then
    DISCOVER=1
    for ARG in "${@}"; do
      [ "${ARG}" = "-c" ] && DISCOVER=0
    done
  fi

  # Unless -M was specified, download the archive automatically
  DOWNLOAD="${AUTODOWNLOAD}"

  JCPID=""
  JC_CONSOLE=""
  if [ "${DISCOVER}" -eq 1 ] || [ "${DOWNLOAD}" -eq 1 ]; then
    # A private (mode 600) copy of the console output, removed when we are done
    if JC_CONSOLE="$(mktemp)"; then
      watchEphemeral "${POD}" "${CONTAINER}" "${EPHEMERALNAME}" "$(date +%s)" "${JC_CONSOLE}" "${DISCOVER}" "${DOWNLOAD}" &
      JCPID="${!}"
      # If the user interrupts the script, stop the watcher and remove the temp files
      trap 'kill "${JCPID}" 2>/dev/null; rm -f "${JC_CONSOLE}" "${JC_CONSOLE}.done"' EXIT
      trap 'exit 130' INT
      trap 'exit 143' TERM
    else
      JC_CONSOLE=""
      DOWNLOAD=0
      printInfo "Warning: could not create a temporary file; the archive will not be downloaded automatically and only /output/javacore* will be collected. Use -c for other javacore paths."
    fi
  fi

  DOWNLOADMODE="manual"
  [ "${DOWNLOAD}" -eq 1 ] && DOWNLOADMODE="auto"

  printInfo "Processing: ${CTL} debug --namespace ${NAMESPACE} ${POD} -it --image=${IMAGE} --target=${CONTAINER} --container=${EPHEMERALNAME} -- ${@}"
  "${CTL}" debug --namespace "${NAMESPACE}" "${POD}" -it "--image=${IMAGE}" "--target=${CONTAINER}" "--container=${EPHEMERALNAME}" \
    "--env=CONTAINERDIAG_MODE=ephemeral" "--env=CONTAINERDIAG_POD=${POD}" "--env=CONTAINERDIAG_NAMESPACE=${NAMESPACE}" \
    "--env=CONTAINERDIAG_TARGET=${CONTAINER}" "--env=CONTAINERDIAG_CONTAINER=${EPHEMERALNAME}" \
    "--env=CONTAINERDIAG_DOWNLOAD=${DOWNLOADMODE}" \
    -- "${@}" | tee -a diag.log ${JC_CONSOLE:+"${JC_CONSOLE}"}

  if [ "${JCPID}" != "" ]; then
    touch "${JC_CONSOLE}.done"
    wait "${JCPID}"
    rm -f "${JC_CONSOLE}" "${JC_CONSOLE}.done"
    trap - EXIT INT TERM
  fi
}

processPod() {
  POD="${1}"; shift
  WORKER="${1}"; shift

  if [ "${MODE}" = "ephemeral" ]; then
    processPodEphemeral "${POD}" "${@}"
    return
  fi

  if [ "${APPEND}" -eq 1 ]; then
    printInfo "Processing: ${CTL} debug node/${WORKER} ${CTL_DEBUG_FLAGS} --image=${IMAGE} -- ${@} ${POD}"
    "${CTL}" debug "node/${WORKER}" ${CTL_DEBUG_FLAGS} "--image=${IMAGE}" -- "${@}" "${POD}" | tee -a diag.log
  else
    printInfo "Processing: ${CTL} debug node/${WORKER} ${CTL_DEBUG_FLAGS} --image=${IMAGE} -- ${@}"
    "${CTL}" debug "node/${WORKER}" ${CTL_DEBUG_FLAGS} "--image=${IMAGE}" -- "${@}" | tee -a diag.log
  fi
}

if [ "${TARGETDEPLOYMENT}" != "" ]; then
  printInfo "Querying replicas for deployment ${TARGETDEPLOYMENT} in namespace ${NAMESPACE}"

  # Let's check if the deployment has any active pods
  REPLICAS="$("${CTL}" get deployment "${TARGETDEPLOYMENT}" "--namespace=${NAMESPACE}" "--output=jsonpath={.status.replicas}")"
  RC="${?}"

  if [ ${RC} -ne 0 ]; then
    printInfo "Error ${RC} getting deployment information (see previous output). Ensure you specify the right namespace with -n NAMESPACE"
    exit ${RC}
  fi

  if [ "${REPLICAS}" = "" ]; then
    printInfo "Error getting deployment information. Ensure you specify the right namespace with -n NAMESPACE"
    exit 1
  fi

  if [ "${REPLICAS}" -eq 0 ]; then
    printInfo "Error: There are 0 replicas for this deployment"
    exit 1
  fi

  printInfo "There are ${REPLICAS} replicas"

  printInfo "Querying deployment selector label"

  # We need to find the selector for the pods
  # https://github.com/kubernetes/kubernetes/issues/72794#issuecomment-483502617
  SELECTORRAW="$("${CTL}" get --raw "/apis/apps/v1/namespaces/${NAMESPACE}/deployments/${TARGETDEPLOYMENT}/scale")"
  RC="${?}"

  if [ ${RC} -ne 0 ]; then
    printInfo "Error ${RC} getting scale information (see previous output)."
    exit ${RC}
  fi

  SELECTOR="$(echo "${SELECTORRAW}" | sed 's/.*"selector":"//g' | sed 's/".*//g')"
  if [ "${SELECTOR}" = "" ]; then
    printInfo "Error getting scale selector from: ${SELECTORRAW}"
    exit 1
  fi

  printInfo "Selector labels are ${SELECTOR}"

  printInfo "Getting pods by selector"

  # Now that we have the selector, we can get the pods
  PODS="$("${CTL}" get pods --namespace "${NAMESPACE}" --selector "${SELECTOR}" --output "jsonpath={range .items[*]}{.metadata.name}{' '}{.spec.nodeName}{'\n'}{end}")"
  RC="${?}"

  if [ ${RC} -ne 0 ]; then
    printInfo "Error ${RC} getting pod information (see previous output)."
    exit ${RC}
  fi

  printInfo "Found the following pods:\n${PODS}"

  OLDIFS="${IFS}"

  # Subshell strips newline so add a random character to the end (/) and then strip it
  IFS="$(printf '\n/')"
  IFS="${IFS%/}"

  for LINE in ${PODS}; do
    IFS="${OLDIFS}"
    processPod ${LINE} "${@}"
  done
elif [ "${TARGETPOD}" != "" ] && [ "${MODE}" = "ephemeral" ]; then

  # Ephemeral containers run inside the pod so the worker node isn't needed
  processPod "${TARGETPOD}" "" "${@}"
elif [ "${TARGETPOD}" != "" ]; then

  # We just need to find the worker node
  printInfo "Querying worker node for pod ${TARGETPOD} in namespace ${NAMESPACE}"
  WORKER="$("${CTL}" get pod "${TARGETPOD}" --namespace "${NAMESPACE}" --output "jsonpath={.spec.nodeName}")"
  RC="${?}"

  if [ ${RC} -ne 0 ] || [ "${WORKER}" = "" ]; then
    printInfo "Error ${RC} getting pod information (see previous output). Ensure you specify the right namespace with -n NAMESPACE"
    exit ${RC}
  fi

  processPod "${TARGETPOD}" "${WORKER}" "${@}"
fi

printInfo "Finished"
