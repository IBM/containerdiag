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
# Kubernetes debug pods are transient but we normally want to save output
# for download. The idea of this script is that we run the specified commands
# and then pause for download.
# Example:
# oc debug node/$NODE -t --image=quay.io/ibm/containerdiagsmall -- run.sh sh -c 'echo "Hello World"'

usage() {
  printf "Usage: %s [OPTIONS] COMMAND [ARGUMENTS]\n" "$(basename "${0}")"
  cat <<"EOF"
             -d: DELAY in seconds between checking command and download completion.
             -n: No download necessary
             -v: verbose output to stderr
             -z: Skip statistics collection
EOF
  exit 2
}

VERSION="0.1.20240520"
DESTDIR="/tmp"
VERBOSE=0
PASSVERBOSE=""
SKIPSTATS=0
DELAY=8
NODOWNLOAD=0
OUTPUTFILE="run_stdouterr.log"

echo "Started run.sh version ${VERSION}"

OPTIND=1
while getopts "d:hnvz?" opt; do
  case "$opt" in
    d)
      if [ "${OPTARG}" != "-1" ]; then
        DELAY="${OPTARG}"
      fi
      ;;
    h|\?)
      usage
      ;;
    n)
      NODOWNLOAD=1
      ;;
    v)
      VERBOSE=1
      PASSVERBOSE="-v"
      ;;
    z)
      SKIPSTATS=1
      ;;
  esac
done

shift $((OPTIND-1))

if [ "${1:-}" = "--" ]; then
  shift
fi

# Remove any trailing slash from $DESTDIR
DESTDIR="${DESTDIR%/}"

if [ ! -d "${DESTDIR}" ]; then
  echo "ERROR: Expecting a Kubernetes debug pod that has a mount at ${DESTDIR}"
  exit 1
fi

printVerbose() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): ${@}" >> /dev/stderr
}

printInfo() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): ${@}" | tee -a "${OUTPUTFILE}"
}

printError() {
  printVerbose "ERROR: " "${@}"
}

# In ephemeral mode (containerdiag.sh -m ephemeral) we run in an ephemeral container
# inside the pod rather than in a privileged node debug pod, so there is no /host.
EPHEMERAL=0
HOSTPREFIX="/host"
if [ "${CONTAINERDIAG_MODE:-}" = "ephemeral" ]; then
  EPHEMERAL=1
  HOSTPREFIX=""
fi

runOnHost() {
  # unshare -rR /host "${@}"
  if [ "${EPHEMERAL}" -eq "1" ]; then
    "${@}"
  else
    chroot /host "${@}"
  fi
}

if [ "${#}" -eq 0 ]; then
  echo "ERROR: Missing COMMAND"
  usage
fi

TARGETDIR="$(mktemp -d "${DESTDIR}/containerdiag.XXXXXXXXXX")"

if [ "${TARGETDIR}" = "" ]; then
  echo "ERROR: Failed to create a temporary directory in ${DESTDIR}"
  exit 1
fi

# Add a trailing slash to $TARGETDIR
TMPNAME="$(basename "${TARGETDIR}")"
TARGETDIR="${TARGETDIR}/"

echo "Writing to ${TARGETDIR}"

pushd "${TARGETDIR}" || exit 1

# Now we can finally start the execution
printInfo "started on $(hostname) ($(uname -m)) version ${VERSION}"

if [ "${EPHEMERAL}" -eq "1" ]; then
  # The launcher told us the pod, namespace, and our own container name
  DEBUGPODNAME="${CONTAINERDIAG_POD:-}"
  DEBUGPODNAMESPACE="${CONTAINERDIAG_NAMESPACE:-}"
  DEBUGCONTAINERNAME="${CONTAINERDIAG_CONTAINER:-}"
else
# First try to find the name of the debug pod because we'll need it later
# and it's pointless to continue if we can't find it.
# We touch a file in our temp directory which we'll then search for.
touch /tmp/${TMPNAME} || exit 1

[ "${VERBOSE}" -eq "1" ] && printVerbose "Touched /tmp/${TMPNAME}"

DEBUGPODINFO="$(podinfo.sh ${PASSVERBOSE} -n -f "/tmp/${TMPNAME}" -)"

[ "${VERBOSE}" -eq "1" ] && printVerbose "debug podinfo: ${DEBUGPODINFO}"

if [ "${DEBUGPODINFO}" = "" ]; then
  if [ "${VERBOSE}" -eq "1" ]; then
    printError "Could not find the name of the debug pod."
    exit 1
  else
    printError "Could not find the name of the debug pod. Please re-run with -v and report this issue with the output."
    exit 1
  fi
fi

DEBUGPODNAME="$(echo "${DEBUGPODINFO}" | awk '{print $2}')"
DEBUGPODNAMESPACE="$(echo "${DEBUGPODINFO}" | awk '{print $3}')"
fi

if [ "${DEBUGPODNAME}" = "" ] || [ "${DEBUGPODNAMESPACE}" = "" ] || [ "${DEBUGPODNAME}" = "null" ] || [ "${DEBUGPODNAMESPACE}" = "null" ]; then
  if [ "${VERBOSE}" -eq "1" ]; then
    printError "Could not find the name details of the debug pod."
    exit 1
  else
    printError "Could not find the name details of the debug pod. Please re-run with -v and report this issue with the output."
    exit 1
  fi
fi

if [ "${EPHEMERAL}" -eq "1" ]; then
  printInfo "ephemeral container '${DEBUGCONTAINERNAME}' in pod '${DEBUGPODNAME}' and namespace = '${DEBUGPODNAMESPACE}'"
else
  printInfo "debug node pod name = '${DEBUGPODNAME}' and namespace = '${DEBUGPODNAMESPACE}'"
fi

nodeInfo() {
  mkdir -p node/$1
  top -b -d 1 -n 2 &> node/$1/top.txt
  top -H -b -d 1 -n 2 &> node/$1/topthreads.txt
  ps -elfyww &> node/$1/ps.txt
  iostat -xm 1 2 &> node/$1/iostat.txt
  ip addr &> node/$1/ipaddr.txt
  ip -s link &> node/$1/iplink.txt
  ss --summary &> node/$1/sssummary.txt
  ss -amponeti &> node/$1/ssdetails.txt
  nstat -saz &> node/$1/nstat.txt
  netstat -i &> node/$1/netstati.txt
  netstat -s &> node/$1/netstats.txt
  netstat -anop &> node/$1/netstat.txt
  if [ "${EPHEMERAL}" -eq "0" ]; then
    runOnHost systemd-cgtop -b --depth=5 -d 1 -n 2 &> node/$1/cgtop.txt
  fi
  runOnHost cat /proc/loadavg &> node/$1/loadavg.txt
}

# Gather the first set of node info
if [ "${SKIPSTATS}" -eq "0" ]; then
  printInfo "gathering first set of system info."

  nodeInfo "stats_iteration1_$(date +"%Y%m%d_%H%M%S")"
fi

printInfo "executing command: ${@}"

# We can't just run the process directly because some kube/oc debug
# sessions will timeout if nothing happens for a while, so we put
# it in the background and then wait until it's done
( "${@}" 2>&1 | tee -a "${OUTPUTFILE}" ) &

BGPID="${!}"

printInfo "waiting for background commands (PID ${BGPID}) to finish..."

# Some scripts finish in a few seconds, so optimize for that case
sleep 5

if [ -d /proc/${BGPID} ]; then
  while true; do
    printInfo "waiting for script to complete"
    sleep ${DELAY}
    if [ ! -d /proc/${BGPID} ]; then
      break
    fi
  done
fi

printInfo "command completed."

if [ "${SKIPSTATS}" -eq "0" ]; then
  printInfo "gathering second set of system info."
  nodeInfo "stats_iteration2_$(date +"%Y%m%d_%H%M%S")"
fi

mkdir -p node/info
runOnHost date &> node/info/date.txt
runOnHost uname -a &> node/info/uname.txt
if [ "${EPHEMERAL}" -eq "0" ]; then
  runOnHost journalctl -b | head -2000 &> node/info/journalctl_head.txt
  runOnHost journalctl -b -n 2000 &> node/info/journalctl_tail.txt
  runOnHost journalctl -p warning -n 500 &> node/info/journalctl_errwarn.txt
fi
runOnHost sysctl -a &> node/info/sysctl.txt
runOnHost lscpu &> node/info/lscpu.txt
ulimit -a &> node/info/ulimit.txt
uptime &> node/info/uptime.txt
hostname &> node/info/hostname.txt
runOnHost cat /proc/cpuinfo &> node/info/cpuinfo.txt
runOnHost cat /proc/meminfo &> node/info/meminfo.txt
runOnHost cat /proc/version &> node/info/version.txt
cp -r ${HOSTPREFIX}/proc/pressure node/info/ 2>/dev/null
runOnHost cat /etc/*elease* &> node/info/release.txt
runOnHost df -h &> node/info/df.txt
if [ "${EPHEMERAL}" -eq "0" ]; then
  runOnHost systemctl list-units &> node/info/systemctlunits.txt
  runOnHost systemd-cgls &> node/info/cgroups.txt
fi
cp /opt/containerdiag_buildinfo.txt node/info/ 2>/dev/null
pstree -pT &> node/info/pstree.txt

# For cgroup v2, the output is cgroup2fs.
# For cgroup v1, the output is tmpfs.
stat -fc %T ${HOSTPREFIX}/sys/fs/cgroup/ &> node/info/cgrouptype.txt

chmod -R a+w node

printInfo "All data gathering complete."

if [ "${NODOWNLOAD}" -eq "0" ]; then
  printInfo "Packaging for download."

  # After we're done, we want to package everything up into a tgz
  # and show an example command of how to download it.
  TARFILE="${TARGETDIR%/}.tar.gz"
  tar -czf "${TARFILE}" -C "${TARGETDIR}" . || exit 1

  rm -rf "${TARGETDIR}"

  # Stop using printInfo since we're packaging that output
  echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Finished with output in ${TARFILE}"

  if [ "${EPHEMERAL}" -eq "1" ]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Ephemeral container is ${DEBUGCONTAINERNAME} in pod ${DEBUGPODNAME} in namespace ${DEBUGPODNAMESPACE}"
  else
    echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Debug pod is ${DEBUGPODNAME} in namespace ${DEBUGPODNAMESPACE}"
  fi

  ls -lh "${TARFILE}"

  # In ephemeral mode, containerdiag.sh watches this output for the line below (see
  # waitEphemeralReady), so keep it in sync if you change it. By default it then
  # downloads the archive and creates ${TARFILE}.downloaded to tell us that we may
  # exit (CONTAINERDIAG_DOWNLOAD=auto). Otherwise, the user downloads the archive
  # and types OK.
  AUTODOWNLOAD=0
  READPROMPT="After the download is complete, type OK and press ENTER: "
  if [ "${EPHEMERAL}" -eq "1" ]; then
    echo "CONTAINERDIAG_READY file=${TARFILE}"
    if [ "${CONTAINERDIAG_DOWNLOAD:-}" = "auto" ]; then
      AUTODOWNLOAD=1
      READPROMPT=""
      echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Waiting for containerdiag.sh to download the archive. If it reports an error, download the archive with the command it prints and then type OK."
    fi
  fi

  while true; do
    if [ "${AUTODOWNLOAD}" -eq "1" ]; then
      if [ -f "${TARFILE}.downloaded" ]; then
        break
      fi
    elif [ "${EPHEMERAL}" -eq "1" ]; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Files are ready for download using the following command in another window:"
      echo ""
      echo "  kubectl cp ${DEBUGPODNAME}:${TARFILE} $(basename "${TARFILE}") --container=${DEBUGCONTAINERNAME} --namespace=${DEBUGPODNAMESPACE} --retries=999"
      echo ""
    else
      echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Files are ready for download using one of the following commands in another window:"
      echo ""
      echo "  oc cp ${DEBUGPODNAME}:${TARFILE} $(basename "${TARFILE}") --namespace=${DEBUGPODNAMESPACE} --retries=999"
      echo ""
      echo "OR"
      echo ""
      echo "  kubectl cp ${DEBUGPODNAME}:${TARFILE} $(basename "${TARFILE}") --namespace=${DEBUGPODNAMESPACE} --retries=999"
      echo ""
    fi
    # We don't just allow a lone ENTER because admins often press ENTER during script execution
    # to visually space output, and those get queued up in the input buffer and would end up
    # immediately returning here before the admin had a chance to download the file.
    #
    # Ctrl^C also works but might cause issues with multi-node executions
    if read -p "${READPROMPT}" -t ${DELAY} READSTR; then
      if [ "${READSTR}" = "OK" ] || [ "${READSTR}" = "ok" ] || [ "${READSTR}" = "O" ] || [ "${READSTR}" = "o" ]; then
        break
      else
        echo "ENTER encountered without OK confirmation; continue waiting..."
      fi
    fi
    [ "${AUTODOWNLOAD}" -eq "1" ] || echo ""
  done

  echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): Processing finished. Deleting ${TARFILE}"

  rm -f "${TARFILE}" "${TARFILE}.downloaded"
fi

echo "[$(date '+%Y-%m-%d %H:%M:%S.%N %Z')] $(basename "${0}"): finished."
