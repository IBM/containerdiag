# /*******************************************************************************
#  * (c) Copyright IBM Corporation 2026.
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
#
# This is the Windows (PowerShell 5.1 or later) counterpart of containerdiag.sh. The options
# are the same. There is intentionally no param() block so that COMMANDS and their own
# options (for example, javathreaddumps.sh -c /dir) are passed through unchanged.
#
# Unlike containerdiag.sh, this script supports only the default (node debug pod) mode so far.
# See https://github.com/IBM/containerdiag/issues/14 for -m ephemeral.
#
# Security notes: oc/kubectl are always run with an argument array (never through
# Invoke-Expression or a command string), so values from the command line or the cluster
# are not interpreted by a shell. diag.log is written to the current directory and, like
# containerdiag.sh, contains the output of COMMANDS, which may include sensitive information.
#
# Run it with: powershell -NoProfile -ExecutionPolicy Bypass -File containerdiag.ps1 [options] COMMANDS...

$ErrorActionPreference = 'Stop'

$VERSION = '0.1.20230301'
$SCRIPTNAME = Split-Path -Leaf $PSCommandPath
$LOGFILE = 'diag.log'

function Show-Usage {
  Write-Host "Usage: $SCRIPTNAME [options] [-d DEPLOYMENT] [-p POD] COMMANDS..."
  Write-Host @'
             -c CONTAINER: Reserved for -m ephemeral, which is not yet supported (ignored)
             -d DEPLOYMENT: Run COMMANDS on all pods in the specified DEPLOYMENT
             -i IMAGE: The image used for the debug pod (default quay.io/ibm/containerdiag)
             -k: By default, this script uses oc if available. This option forces the use of kubectl
             -m MODE: node (default): run in a privileged debug pod on the worker node (requires cluster-admin)
                      ephemeral: not yet supported by containerdiag.ps1
             -M: Reserved for -m ephemeral, which is not yet supported (ignored)
             -n NAMESPACE: Namespace (optional; defaults to current namespace)
             -p POD: Run COMMANDS on the specified POD
             -q: Do not append the pod name to COMMANDS
             -v: verbose output

             COMMANDS will be passed to oc debug node along with the pod name at the end
             (unless -q is specified in which case the pod name is not appended)
'@
  exit 22
}

# Write-Host (rather than Write-Output) is intentional throughout: this is an interactive
# console script and output from a function must not become part of its return value.
function Write-DiagLog([string]$Message) {
  $line = "[{0}] {1}: {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz'), $SCRIPTNAME, $Message
  Write-Host $line
  Add-Content -Path $LOGFILE -Value $line -Encoding UTF8
}

# Run the oc or kubectl command with the specified argument array and return its
# standard output as one string per line. Standard error goes to the console.
function Invoke-Ctl([string[]]$CtlArgs) {
  return @(& $script:CTL @CtlArgs)
}

$NAMESPACE = ''
$VERBOSE = $false
$APPEND = $true
$CTL = 'oc'
$CTL_DEBUG_FLAGS = @('-t')
$IMAGE = 'quay.io/ibm/containerdiag:latest'
$TARGETDEPLOYMENT = ''
$TARGETPOD = ''
$MODE = 'node'
$FORCEKUBECTL = $false

# Parse options like getopts: stop at the first argument that is not an option or at --
$i = 0
while ($i -lt $args.Count) {
  $arg = [string]$args[$i]
  if ($arg -ceq '--') { $i++; break }
  if ($arg -cin @('-h', '-?', '/?', '--help')) { Show-Usage }
  if ($arg -cin @('-c', '-d', '-i', '-m', '-n', '-p')) {
    if ($i + 1 -ge $args.Count) {
      Write-Host "ERROR: Option $arg requires an argument"
      Show-Usage
    }
    $value = [string]$args[$i + 1]
    switch ($arg) {
      '-c' { }  # Only used with -m ephemeral
      '-d' { $TARGETDEPLOYMENT = $value }
      '-i' { $IMAGE = $value }
      '-m' { $MODE = $value }
      '-n' { $NAMESPACE = $value }
      '-p' { $TARGETPOD = $value }
    }
    $i += 2
  } elseif ($arg -ceq '-k') { $FORCEKUBECTL = $true; $i++ }
  elseif ($arg -ceq '-M') { $i++ }  # Only used with -m ephemeral
  elseif ($arg -ceq '-q') { $APPEND = $false; $i++ }
  elseif ($arg -ceq '-v') { $VERBOSE = $true; $i++ }
  else { break }
}

$COMMANDS = @()
if ($i -lt $args.Count) { $COMMANDS = @($args[$i..($args.Count - 1)] | ForEach-Object { [string]$_ }) }

if ($MODE -cne 'node' -and $MODE -cne 'ephemeral') {
  Write-Host "ERROR: Unknown mode $MODE. Specify node or ephemeral"
  Show-Usage
}

if ($MODE -ceq 'ephemeral') {
  Write-Host "ERROR: -m ephemeral is not yet supported by $SCRIPTNAME (see https://github.com/IBM/containerdiag/issues/14)"
  exit 1
}

$hasOc = [bool](Get-Command oc -ErrorAction SilentlyContinue)
$hasKubectl = [bool](Get-Command kubectl -ErrorAction SilentlyContinue)

if ($FORCEKUBECTL -and -not $hasKubectl) {
  Write-Host 'ERROR: Could not find the command kubectl on PATH'
  exit 1
}

if (-not $hasOc -and -not $hasKubectl) {
  Write-Host 'ERROR: Could not find the command oc or kubectl on PATH'
  exit 1
} elseif ($FORCEKUBECTL -or -not $hasOc) {
  $CTL = 'kubectl'
  $CTL_DEBUG_FLAGS = @('-it')
}

if ($TARGETDEPLOYMENT -eq '' -and $TARGETPOD -eq '') {
  Write-Host 'ERROR: Either -d DEPLOYMENT or -p POD must be specified'
  Show-Usage
}

if ($COMMANDS.Count -eq 0) {
  Write-Host 'ERROR: Missing COMMANDS'
  Show-Usage
}

# Run COMMANDS in a node debug pod on the worker node of the specified pod, appending the pod
# name to COMMANDS unless -q was specified.
function Invoke-Pod([string]$Pod, [string]$Worker) {
  $debugArgs = @('debug', "node/$Worker") + $CTL_DEBUG_FLAGS + @("--image=$IMAGE", '--') + $COMMANDS
  if ($APPEND) { $debugArgs += $Pod }
  Write-DiagLog "Processing: $CTL $($debugArgs -join ' ')"
  # Write the output to the console and diag.log (like tee -a diag.log). Standard error is not captured.
  & $CTL @debugArgs | ForEach-Object {
    Write-Host $_
    Add-Content -Path $LOGFILE -Value $_ -Encoding UTF8
  }
}

Write-DiagLog "Script version $VERSION started with $CTL and $IMAGE"

if ($VERBOSE) { Write-DiagLog "Commands: $($COMMANDS -join ' ')" }

# We'll need the namespace, so if they haven't specified it get the current one
if ($NAMESPACE -eq '') {
  $NAMESPACE = (Invoke-Ctl @('config', 'view', '--minify', '--output', 'jsonpath={..namespace}') | Select-Object -First 1) -as [string]
  if ([string]::IsNullOrWhiteSpace($NAMESPACE)) { $NAMESPACE = 'default' }
}

if ($TARGETDEPLOYMENT -ne '') {
  Write-DiagLog "Querying replicas for deployment $TARGETDEPLOYMENT in namespace $NAMESPACE"

  # Let's check if the deployment has any active pods
  $replicas = (Invoke-Ctl @('get', 'deployment', $TARGETDEPLOYMENT, "--namespace=$NAMESPACE", '--output=jsonpath={.status.replicas}') | Select-Object -First 1) -as [string]
  if ($LASTEXITCODE -ne 0) {
    Write-DiagLog "Error $LASTEXITCODE getting deployment information (see previous output). Ensure you specify the right namespace with -n NAMESPACE"
    exit $LASTEXITCODE
  }

  if ([string]::IsNullOrWhiteSpace($replicas)) {
    Write-DiagLog 'Error getting deployment information. Ensure you specify the right namespace with -n NAMESPACE'
    exit 1
  }

  if ([int]$replicas -eq 0) {
    Write-DiagLog 'Error: There are 0 replicas for this deployment'
    exit 1
  }

  Write-DiagLog "There are $replicas replicas"

  Write-DiagLog 'Querying deployment selector label'

  # We need to find the selector for the pods
  # https://github.com/kubernetes/kubernetes/issues/72794#issuecomment-483502617
  $selectorRaw = (Invoke-Ctl @('get', '--raw', "/apis/apps/v1/namespaces/$NAMESPACE/deployments/$TARGETDEPLOYMENT/scale")) -join "`n"
  if ($LASTEXITCODE -ne 0) {
    Write-DiagLog "Error $LASTEXITCODE getting scale information (see previous output)."
    exit $LASTEXITCODE
  }

  $selector = ''
  # If the response is not valid JSON, leave the selector empty and report it below
  try { $selector = ($selectorRaw | ConvertFrom-Json).status.selector } catch { $selector = '' }
  if ([string]::IsNullOrWhiteSpace($selector)) {
    Write-DiagLog "Error getting scale selector from: $selectorRaw"
    exit 1
  }

  Write-DiagLog "Selector labels are $selector"

  Write-DiagLog 'Getting pods by selector'

  # Now that we have the selector, we can get the pods
  $podLines = Invoke-Ctl @('get', 'pods', '--namespace', $NAMESPACE, '--selector', $selector, '--output', "jsonpath={range .items[*]}{.metadata.name}{' '}{.spec.nodeName}{'\n'}{end}")
  if ($LASTEXITCODE -ne 0) {
    Write-DiagLog "Error $LASTEXITCODE getting pod information (see previous output)."
    exit $LASTEXITCODE
  }

  Write-DiagLog "Found the following pods:`n$($podLines -join "`n")"

  foreach ($line in $podLines) {
    $fields = @(([string]$line).Trim() -split '\s+' | Where-Object { $_ -ne '' })
    if ($fields.Count -eq 0) { continue }
    if ($fields.Count -lt 2) {
      Write-DiagLog "Could not find the worker node of pod $($fields[0]); skipping it (is it scheduled?)"
      continue
    }
    Invoke-Pod $fields[0] $fields[1]
  }
} else {
  # We just need to find the worker node
  Write-DiagLog "Querying worker node for pod $TARGETPOD in namespace $NAMESPACE"
  $worker = (Invoke-Ctl @('get', 'pod', $TARGETPOD, '--namespace', $NAMESPACE, '--output', 'jsonpath={.spec.nodeName}') | Select-Object -First 1) -as [string]

  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($worker)) {
    Write-DiagLog "Error $LASTEXITCODE getting pod information (see previous output). Ensure you specify the right namespace with -n NAMESPACE"
    exit 1
  }

  Invoke-Pod $TARGETPOD $worker
}

Write-DiagLog 'Finished'
