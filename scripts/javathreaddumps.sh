#!/bin/sh
# /*******************************************************************************
#  * (c) Copyright IBM Corporation 2022.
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

usage() {
  printf "Usage: %s [OPTIONS] [PODNAME]...\n" "$(basename "${0}")"
  cat <<"EOF"
             -c: Path to javacores (default /output/javacore*; in ephemeral mode, discovered from each Java process)
             -d: DELAY (for run.sh)
             -n: No download necessary (for run.sh)
             -v: verbose output to stderr
             -z: Skip statistics collection (for run.sh)
EOF
  exit 2
}

DELAY=""
NODOWNLOAD=""
SKIPSTATS=""
VERBOSE=""
JAVACORE_PATH=""

OPTIND=1
while getopts "c:d:nvz?" opt; do
  case "$opt" in
    c)
      JAVACORE_PATH="${OPTARG}"
      ;;
    d)
      DELAY="-d ${OPTARG}"
      ;;
    h|\?)
      usage
      ;;
    n)
      NODOWNLOAD="-n"
      ;;
    v)
      VERBOSE="-v"
      ;;
    z)
      SKIPSTATS="-z"
      ;;
  esac
done

shift $((OPTIND-1))

if [ "${1:-}" = "--" ]; then
  shift
fi

if [ "${#}" -eq 0 ]; then
  echo "ERROR: Missing PODNAMEs"
  usage
fi

PODARGS=""
for ARG in "${@}"; do
  PODARGS="${PODARGS} -p ${ARG}"
done

JAVAPIDS="$(podinfo.sh ${VERBOSE} -j -p ${@})"

KILLFAILED=""
if [ "${CONTAINERDIAG_MODE:-}" = "ephemeral" ]; then
  # Signaling another container's process requires the same UID (or CAP_KILL)
  KILLFAILED="|| echo 'ERROR: kill -3 failed. The ephemeral container must run as the same user as the target process.'"

  if [ "${JAVACORE_PATH}" = "" ]; then
    # The JVM writes javacores to IBM_JAVACOREDIR if set, otherwise to its
    # current working directory. Neither is knowable up front (e.g., multiple
    # Liberty servers each have their own output directory), so ask each JVM.
    # These paths are relative to the JVM's root filesystem, which is also
    # the root used by podfscp.sh and podfsrm.sh.
    #
    # The environment and working directory belong to the target container,
    # and JAVACORE_PATH is later expanded by a shell in this container, so
    # only accept absolute paths made of safe characters. Anything else
    # (spaces, quotes, ;, $, `, globs, etc.) is skipped; use -c for those.
    for JAVAPID in ${JAVAPIDS}; do
      JAVACOREDIR="$(tr '\0' '\n' 2>/dev/null < "/proc/${JAVAPID}/environ" | sed -n 's/^IBM_JAVACOREDIR=//p')"
      if [ "${JAVACOREDIR}" = "" ]; then
        JAVACOREDIR="$(readlink "/proc/${JAVAPID}/cwd" 2>/dev/null)"
      fi
      case "${JAVACOREDIR}" in
        "")
          ;;
        [!/]*|/*[!A-Za-z0-9._/-]*)
          echo "Warning: ignoring javacore directory of PID ${JAVAPID} because it is not an absolute path of letters, digits, '.', '_', '-', and '/'. Use -c to specify it." >> /dev/stderr
          ;;
        *)
          case " ${JAVACORE_PATH} " in
            *" ${JAVACOREDIR%/}/javacore* "*) ;;
            *) JAVACORE_PATH="${JAVACORE_PATH} ${JAVACOREDIR%/}/javacore*" ;;
          esac
          ;;
      esac
    done
    [ "${VERBOSE}" != "" ] && echo "Discovered javacore paths:${JAVACORE_PATH}" >> /dev/stderr
  fi
fi

if [ "${JAVACORE_PATH}" = "" ]; then
  JAVACORE_PATH="/output/javacore*"
fi

run.sh ${DELAY} ${NODOWNLOAD} ${VERBOSE} ${SKIPSTATS} sh -c "kill -3 ${JAVAPIDS} ${KILLFAILED}; sleep 2; podfscp.sh ${VERBOSE} -s ${PODARGS} ${JAVACORE_PATH} ; podfsrm.sh ${VERBOSE} ${PODARGS} ${JAVACORE_PATH}"
