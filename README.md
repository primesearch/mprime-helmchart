# mprime Helm chart

Runs [mprime](https://www.mersenne.org/download/) as a StatefulSet, using the image from
[mprime-kubernetes-image](https://github.com/primesearch/mprime-kubernetes-image).

    helm install mprime oci://ghcr.io/primesearch/charts/mprime --set userID=yourname

`userID` (your PrimeNet user name) is required; the chart refuses to install without it. From a checkout:
`helm install mprime ./mprime -f my-values.yaml`. See `mprime/values.yaml` for every option.

## How it behaves

- **Uses what it is given.** With no limits, each pod uses all physical cores it can see (no hyperthreads) and
  starts one worker per NUMA node. With `resources.limits.cpu` it uses that many cores. Configured
  `NumWorkers`/`CoresPerWorker`/`Memory` are clamped to what is available. Memory is capped at the limit
  minus 500MB. Lowering memory on a running node will most likely restart P-1/P+1 stage 2.
- **Lowest priority.** Pods use a PriorityClass below the default (`mprime-lowest`, `preemptionPolicy: Never`),
  a tiny CPU request (so a tiny CPU weight) and a memory limit. Other pods win CPU contention, and mprime
  never preempts anything. Preemption only evicts mprime if a pod doesn't fit by *requests*; to have mprime
  evicted (and rescheduled where its storage allows) when something more important needs the node,
  set CPU `requests` = `limits` to whole CPUs.
- **One pod per node** (`onePodPerNode`), because each pod claims every core. Keep `replicaCount` at or
  below the number of nodes you want to use: with local storage, a surplus pod can take the node of a restarting
  pod, which then cannot return to its data.
- **Follows resource changes inside the pod.** Kubernetes does not move running pods when a node's
  resources change. What the pod does itself: it re-checks its cpuset, CPU limit and memory limit every
  `recheckSeconds`; after a change (for example an in-place pod resize, or a changed CPU manager allocation)
  mprime is stopped gracefully and restarted with a matching config, without a container restart.
  Moving the pod to another node on node-level changes needs the
  [descheduler](https://github.com/kubernetes-sigs/descheduler) or preemption (above).
- **Interrupt-safe.** mprime stops within about a second of SIGTERM and writes its save files. The work
  directory persists (below), and `terminationGracePeriodSeconds` gives it time.

## Storage

| Goal | Settings |
| --- | --- |
| Network storage; work can resume on any node | `persistence.storageClassName=<networked class>` |
| Local storage; a run stays on one machine and you can follow it in the logs | a local class (local-path, TopoLVM, local PVs). The volume pins the pod to its node. |
| Node directory, no provisioner | `persistence.hostPath=/var/lib/mprime` plus a `nodeSelector` |
| A claim you made (one replica) | `persistence.existingClaim=<name>` |
| No persistence | `persistence.enabled=false` (work restarts whenever the pod is recreated) |

PVCs are kept when the release is deleted (`persistence.retention`), so reinstalling resumes the work.

## Mixed clusters

Memory, CPU and disk are per release, and mprime sizes its work to them (P-1 stage 2 especially), so run
one release per kind of node and select the nodes with `nodeSelector`. See `examples/`:

- `high-memory-nodes.yaml`: P-1 stage 2 on a high-memory pool, memory request = limit.
- `small-local-nodes.yaml`: 8 GB nodes that also run other workloads.

Do not lower the memory of a running release: it will most likely restart stage 2.

## Where mprime writes

Everything mprime writes (`prime.txt`, `local.txt`, `worktodo.txt`, save files, results and logs, PRP residues
and proofs) goes to the work volume mounted at `/mnt/mprime`: the image runs mprime with `-w/mnt/mprime`,
and the container's root filesystem is read-only, so a write anywhere else would fail instead of
silently filling the node. The PRP residues file is preallocated at the start of each PRP test.

## Proof files and uploads

For a normal PRP test the proof file is created once, when the test finishes (the large residues file is
deleted afterwards). The exception is when the disk budget is too small for the proof power mprime wants:
it then simulates the higher power with several smaller proofs (`PRP proof using power=7x2` in the log) and
writes a partial proof at each 1/M of the run. Proofs are uploaded in the background at `UploadRateLimit`
(default 1.0 megabit/s); mprime does not wait for an upload before starting the next test, but the next test's
residues file is allocated up front, so the volume must hold it plus any proofs still waiting to upload. The
image keeps 600 MB free for save files and pending proofs (`MPRIME_DISK_RESERVE_MB`), enough for one pending
proof of the largest size below. Uploads and proof generation resume if the pod restarts.

## Sizing the work volume

Two different things use disk:

- **Save files (checkpoints)** are small: about `exponent / 8` bytes (measured: 2.5 MB for a 20M exponent),
  kept twice. That is 25 MB at 100M and about 125 MB at 250M. P-1 stage 2 and ECM saves can be larger.
  1-2 GiB is plenty if you only run P-1, factoring or ECM.
- **PRP proof residues** are what fills a volume, per worker. mprime picks the proof power from the exponent
  and from `WorkerDiskSpace`, which the image sets to fit the volume. Measured with the real binary:

  | Exponent | Proof power | Temp disk | Proof file uploaded |
  | --- | --- | --- | --- |
  | 100M | 8 | 3.2 GB | 113 MB |
  | 150M | 8 | 4.8 GB | 169 MB |
  | 150M | 7 x2 | 2.4 GB | 300 MB |
  | 200M | 8 | 6.4 GB | 225 MB |
  | 200M | 7 x2 | 3.2 GB | 400 MB |
  | 250M | 8 | 8.0 GB | 281 MB |
  | 250M | 7 x2 | 4.0 GB | 500 MB |

  "7 x2" is two power 7 proofs, one for each half of the run: the same checking strength as power 8 with half
  the disk, at the cost of a larger upload. Below about 106M a plain power 7 is chosen when disk is short;
  with even less disk mprime drops to 6 x2 and 5 x3, and it generates no proof below power 5.

Largest exponent that gets each proof power with one worker (volume minus the 600 MB reserve):

| Volume | Power 8 | Power 7 x2 (or plain 7 below 106M) |
| --- | --- | --- |
| 2 GiB | 47M | 94M |
| 4 GiB | 114M | 229M |
| 5 GiB | 148M | 296M |
| 6 GiB | 181M | 363M |
| 8 GiB | 248M | 496M |
| 10 GiB (chart default) | 316M | 632M |

So for exponents up to 250M with proof power 8, use at least 9 GiB per worker; 5 GiB reaches
power 7 x2 up to about 290M. Several workers (several NUMA nodes) split the volume, so multiply.

What PrimeNet accepts: mprime's readme calls power 8 or higher desirable and 7 acceptable, and its
own code never goes below power 5 (no proof below that). The server's acceptance rule is not in the
client source, so check the PrimeNet documentation before relying on anything below power 7 x2.

Work preferences without proofs (P-1, factoring, ECM, LL) need only the save files.
Memory is the resource that matters for P-1 (see the warning in `values.yaml`).

## Distribution notes

- **EKS / kops (AWS):** the default storage class is EBS, which needs the EBS CSI driver on EKS. EBS
  volumes belong to an availability zone, not a machine, so a restarted pod may land on another node of
  that zone. For "follow a run on one machine" use a local-storage class. The image is amd64 only, so
  Graviton nodes need an arm64 image.
- **Talos:** the root filesystem is read-only and `/var` is the writable part. There is no default storage
  class, and its default Pod Security level (baseline) rejects `hostPath` volumes.
  - Recommended: a [`UserVolumeConfig`](https://docs.siderolabs.com/talos/v1.15/reference/configuration/block/uservolumeconfig)
    (mounted at `/var/mnt/<name>`) served by
    [local-path-provisioner](https://github.com/rancher/local-path-provisioner) with its path set to
    that directory. Then the default PVC mode works with no special namespace labels, and the volume pins the
    pod to its node.
  - Alternative: `persistence.hostPath=/var/mnt/<name>`, with the namespace labelled
    `pod-security.kubernetes.io/enforce=privileged` (the permission-fixing init container runs as root).
  - On a small system disk, remember that EPHEMERAL (`/var`: container images, logs, etcd on control-plane
    nodes) grows to fill all remaining space by default and system volumes are provisioned before user
    volumes. Give EPHEMERAL an explicit `maxSize` so the user volume has room
    ([disk layout](https://www.talos.dev/v1.12/talos-guides/configuration/disk-management/layout/),
    [user volumes](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/storage-and-disk-management/disk-management/user)).
    Check the field names against your Talos version.
- **Rackspace Spot:** see the CPU notes in `values.yaml`: using every vCPU can crash a node, and whether SMT
  is visible to the guest decides what `limits.cpu` should be. 5-20 Gi volumes are supported by its default
  class.
- **Pod Security:** the default install meets the "restricted" profile. `persistence.hostPath` does not
  (hostPath volume, root init container).
- **Cluster Autoscaler:** pods below priority -10 are treated as expendable, so a Pending mprime pod will
  not trigger a scale-up, and mprime does not stop a node from scaling down.

## Naming

`computerID` is what mprime reports as the computer name: `pod` (stable), `node` (the machine, so results
show which machine they ran on), or `pod-node`. `ComputerGUID` lives in the work directory, so a run's identity
follows its data.

## Versions

`appVersion` in `Chart.yaml` is the exact image tag the chart runs: `31.07b02-1` is mprime 31.07 build 2, first
image revision (see the image repo). The chart pins it and never uses a moving tag such as `main`, because
mprime builds can differ meaningfully even at the patch level. Every new mprime build, and every new image
revision, gets a new chart version:

1. Release the image tag first (`v31.07b02-1` in the image repo).
2. Set `appVersion` to that tag and bump `version` in `Chart.yaml`, merge, and push the tag `vX.Y.Z`.

This happens automatically: `update-chart.yaml` runs daily, an hour after the image repository's own update.
When a newer image release exists it sets `appVersion`, bumps the chart's patch version, runs CI (including a
kind install of that image), merges, tags `vX.Y.Z` and publishes. The chart version is deliberately independent
of the mprime version (the mprime version does not fit a semver slot next to image revisions and chart-only
fixes), and `helm install` without `--version` picks the newest chart, hence the newest mprime. Minor and major
bumps (template or values changes) stay manual. The workflow needs permission to push to the default branch and
push tags; if the branch is protected, allow GitHub Actions to bypass it.

To run something else, such as your own experimental build, set `image.repository` / `image.tag`.

To always run the newest published mprime instead of the pinned build, use the image's floating `latest` tag:
`--set image.tag=latest --set image.pullPolicy=Always`. A pod only picks up a new image when it restarts, and a
restart resumes from its save files, but a new mprime build mid-run is your call, which is why the default is pinned.

## CI

`ci.yaml`: `ct lint` (including the chart version bump check), rendering every storage mode through kubeconform,
a negative test for the invalid combination, actionlint, and `ct install` in a kind cluster for each
`mprime/ci/*-values.yaml`. Pushing a tag `vX.Y.Z` matching `Chart.yaml` publishes the chart to
`oci://ghcr.io/<owner>/charts`.

Bump `version` in `Chart.yaml` with any chart change.
