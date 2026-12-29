# containerdiag

This repository builds a container image available at [quay.io/ibm/containerdiag](https://quay.io/repository/ibm/containerdiag?tab=tags) that helps perform diagnostics on running containers using [worker node debug pods](https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/#node-shell-session). This requires cluster administrator privileges (see [Ephemeral container mode](#ephemeral-container-mode-no-cluster-administrator-required) for an alternative). For additional details, see <https://www.ibm.com/support/pages/mustgather-performance-hang-or-high-cpu-issues-websphere-application-server-linux-containers>

## Motivation

The main issue today in remoting into running containers and debugging them is that you are limited to the diagnostic tools baked into the container image (until [ephemeral debug containers](https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/#ephemeral-container) become more widely available, although they may have some limits). A general best practice is to build images with minimal utilities, so administrators are often lacking even basic tools like `top -H`, `pstack`, `netstat`, etc.

This `containerdiag` image may be used to run a worker node debug pod with the diagnostic tools that you want. This image contains commonly used diagnostic tools and shell scripts that help perform key functions such as mapping a pod name to a worker node process ID to target diagnostic tools at it or getting its ephemeral filesystem to gather files from the container. For example, to get per-thread CPU usage for 10 seconds given a pod name and then gather the `/logs` directory:

`oc debug node/$NODE -t --image=quay.io/ibm/containerdiag -- run.sh sh -c 'top -b -H -d 2 -n 5 -p $(podinfo.sh -p $POD) > top.txt && podfscp.sh -s -p $POD /logs'`

## Examples

For details, see <https://www.ibm.com/support/pages/mustgather-performance-hang-or-high-cpu-issues-websphere-application-server-linux-containers>

## Ephemeral container mode (no cluster administrator required)

By default, `containerdiag.sh` runs in a privileged debug pod on the worker node. Alternatively, `containerdiag.sh -m ephemeral` adds an [ephemeral container](https://kubernetes.io/docs/concepts/workloads/pods/ephemeral-containers/) to the target pod, sharing the process namespace of the target container (`--target`). For example:

```
./containerdiag.sh -m ephemeral -n $NAMESPACE -p $POD -c $CONTAINER javathreaddumps.sh
```

### Requirements

* `kubectl` on the `PATH` (`oc debug` does not create ephemeral containers) and a cluster that supports ephemeral containers (Kubernetes 1.25 or later).
* Permission to update `pods/ephemeralcontainers` in the namespace (for example, `oc auth can-i create pods/ephemeralcontainers`). Cluster administrator is not required.
* To download the archive automatically (the default; see Behavior), permission to create `pods/exec` in the namespace, which `kubectl cp` also needs. With `-M`, you run `kubectl cp` yourself.
* To also find and download javacores written outside `/output` (see Behavior), permission to get `pods/log` and to create `pods/exec` in the namespace. Without them, only `/output/javacore*` is collected and a message says so.
* `containerdiag.sh` only. `containerdiag.bat` does not support `-m ephemeral`.
* To signal a Java process (for example, `javathreaddumps.sh` uses `kill -3`), the ephemeral container must run as the same user as that process.

### Behavior

* `-c CONTAINER` selects the container to target. The default is the first container of the pod.
* The Java process is not assumed to be PID 1 because entrypoint wrappers (for example, shell scripts, `tini`, or `dumb-init`) are common. `podinfo.sh` scans `/proc` for Java processes, ignoring `logViewer`. `-j` returns **all** Java PIDs (so `javathreaddumps.sh` dumps every JVM), and the lowest Java PID is used for the root filesystem (`/proc/$PID/root`). If no Java process is found, PID 1 is used.
* Each run adds a new ephemeral container named `containerdiag-<timestamp>`. Ephemeral containers cannot be removed from a pod; they stay in a terminated state until the pod is deleted.
* When data collection completes, `containerdiag.sh` downloads the archive (`containerdiag.<random>.tar.gz`) to the current directory with `kubectl cp --retries`, checks it with `gzip -t`, and then ends the ephemeral container. You do not need to type anything. This needs `tar` in the ephemeral container, which the default image has. If the download fails, the error and a `kubectl cp ... --container=...` command are printed and the ephemeral container is left running: run the command and **only then** type `OK`. Typing `OK` deletes the archive and ends the ephemeral container, after which `kubectl cp` fails with `container not found`.
* With `-M`, `containerdiag.sh` does not download the archive. `run.sh` prints the `kubectl cp ... --container=...` command instead. Run it in another window and **only then** type `OK`. Use this if `kubectl cp` cannot be run from the machine where you run `containerdiag.sh`.
* `javathreaddumps.sh` collects javacores from `/output/javacore*` by default. If the JVM writes them elsewhere, use `-c` to specify the paths, for example `-c "/output/javacore* /opt/ol/wlp/output/second/javacore*"`.
* Unless `-c` is specified, `containerdiag.sh` also finds where the JVM wrote javacores by reading the target container's log (`kubectl logs`) for the `JVMDUMP010I` or `JVMDUMP013I` messages. While the ephemeral container waits for the download, it copies those javacores out of the same ephemeral container into `javacores.containerdiag-<timestamp>.tar.gz` in the current directory and deletes them from the pod. This happens before the archive is downloaded. With `-M`, wait for the `Downloaded javacores...` message (or `No javacore paths found...`) before typing `OK`. Paths with characters other than letters, digits, `.`, `_`, `-`, and `/` are skipped with a warning; use `-c` for those. This requires that the JVM logs to stdout/stderr, which is the norm for containers. The wait for the archive to be ready uses a temporary local copy of the console output, so it does not repeatedly query the cluster; the copy is removed when the script ends, including on Ctrl-C.

### Limitations

Ephemeral containers run without host access or elevated capabilities, so the following are not available: `tcpdump.sh` and `perf.sh`, host-level information (`journalctl`, `systemctl`, `systemd-cgls`, `systemd-cgtop`), and the container's stdout/stderr log file (use `kubectl logs`). Container cgroup files are collected from the target's own cgroup (cgroup v2).

## Support

This image is provided as is without any warranty or support but we will do our best to respond to [issues reported in GitHub](https://github.com/IBM/containerdiag/issues) as time permits.

## Development

### Steps to publish a new image to Quay

1. Update the date in the `VERSION=` line in `run.sh`
1. On macOS using `podman`, for the first time using a `podman machine`, install `qemu-user-static` for cross-compilation:
   ```
   podman machine ssh "sudo rpm-ostree install qemu-user-static; sudo systemctl reboot"
   ```
1. Create the manifest (error if it exists is okay):
   ```
   podman manifest create quay.io/ibm/containerdiag:latest
   ```
1. Remove any existing manifest images:
   ```
   for i in $(podman manifest inspect quay.io/ibm/containerdiag:latest | jq '.manifests[].digest' | tr '\n' ' ' | sed 's/"//g'); do podman manifest remove quay.io/ibm/containerdiag:latest $i; done
   ```
1. Check that the manifest has no images:
   ```
   podman manifest inspect quay.io/ibm/containerdiag:latest
   ```
1. Build the images:
   ```
   podman build --platform linux/amd64,linux/ppc64le,linux/s390x,linux/arm64 --jobs=1 --manifest quay.io/ibm/containerdiag:latest .
   ```
1. Check that the manifest looks good:
   ```
   podman manifest inspect quay.io/ibm/containerdiag:latest
   ```
1. Log into Quay:
   ```
   podman login quay.io
   ```
1. If testing is needed:
    1. The debug node command pulls `:latest`, so to test under a different tag, make the tag unique, e.g.:
       ```
       podman manifest push --all quay.io/ibm/containerdiag:latest docker://quay.io/ibm/containerdiag:test$(date +%Y%m%d)
       ```
    1. The image pull policy is `IfNotPresent` for tags other than `latest`, so a node that already pulled a tag will reuse its cached copy. Use a new tag every time you rebuild, or you may unknowingly test the old scripts.
    1. Then test with that image, for examples:
       ```
       ./containerdiag.sh -i quay.io/ibm/containerdiag:test$(date +%Y%m%d) -d $DEPLOYMENT -n $NAMESPACE test.sh
       ./containerdiag.sh -i quay.io/ibm/containerdiag:test$(date +%Y%m%d) -p $POD -n $NAMESPACE run.sh sh -c 'top -b -d 1 -n 1 > top.txt'
       ./containerdiag.sh -i quay.io/ibm/containerdiag:test$(date +%Y%m%d) -p $POD -n $NAMESPACE libertyperf.sh -s 60
       ```
    1. Delete the test tag from <https://quay.io/repository/ibm/containerdiag?tab=tags>
1. Push to the latest tag:
   ```
   podman manifest push --all quay.io/ibm/containerdiag:latest docker://quay.io/ibm/containerdiag:latest
   ```

### Steps to publish new builds of containerdiag.sh and/or containerdiag.bat

1. Update the date in the `VERSION` variable at the top of the script(s)
1. `git commit -a -s -S -m "$DESCRIPTION"`
1. `git push`
1. `git tag 0.1.$(date +%Y%m%d)`
1. `git push --tags`
1. Wait for the [release action](https://github.com/IBM/containerdiag/actions) to complete and find the download links at <https://github.com/IBM/containerdiag/releases/latest>
1. Update <https://www.ibm.com/support/pages/mustgather-performance-hang-or-high-cpu-issues-websphere-application-server-linux-containers>
    1. Update the link to `containerdiag.sh` and `containerdiag.bat` to include the tag name
    1. Update the revision history
