# EDEN: network labs for a whole class, from one server

EDEN gives every student a private Windows VM with Huawei eNSP installed. Students connect over Remote Desktop (RDP) and need nothing on their laptop except an RDP client. One server runs everything, using Kubernetes, KubeVirt and Cilium.

A lab is a small settings file. You create it, apply it, and delete it after class. Every VM starts from the same image and **resets to it whenever it stops**.

- [What you need](#what-you-need)
- [Quick start](#quick-start)
- [Running a class](#running-a-class)
- [Choosing how students connect](#choosing-how-students-connect)
- [Changing a lab](#changing-a-lab)
- [Fixing a student's seat](#fixing-a-students-seat)
- [Watching traffic with Hubble](#watching-traffic-with-hubble)
- [Script reference](#script-reference)
- [Versions](#versions)
- [Troubleshooting](#troubleshooting)
- [Removing everything](#removing-everything)
- [Security](#security)

## What you need

| | |
|---|---|
| **Server** | x86_64 with VT-x or AMD-V, and nested virtualization turned on |
| **Operating system** | openEuler 24.03 or Ubuntu 24.04. RHEL, Rocky, Alma 9 and Debian 12 or newer should work but are untested. |
| **cgroup v2** | Required. Kubernetes 1.35 and newer will not start on cgroup v1. Some openEuler releases still start on v1; setup can switch it. |
| **Memory** | About 8.5 GiB per seat at the default size, plus 4 GiB or more for the server |
| **Disk** | 80 GiB free or more where `/var/lib/containerd` lives |
| **Internet** | For setup only. Classes run without it. |
| **Access** | Root on the server |

You do not have to check these by hand. This tests them all and changes nothing:

```bash
./setup.sh --check
```

If the server is on cgroup v1, `./setup.sh` offers to switch it to v2. Reboot when it tells you to, then run it again.

## Quick start

Run everything as root. On Ubuntu, start with `sudo -i`. On a minimal openEuler, install Git first with `dnf install -y git`.

```bash
git clone https://github.com/victor-akande/AIDEN.git
cd AIDEN
./setup.sh --check     # test the server, change nothing
./setup.sh             # install everything
lab/create.sh          # describe a lab
lab/apply.sh ensp-lab  # start it
```

`setup.sh` turns off swap and the firewall (firewalld or ufw), sets SELinux to permissive where it is used, and records the original settings so `teardown.sh` can put them back. It is safe to run again: finished steps are skipped.

### The Windows image

The image is about 21 GB and holds one file, the Windows disk with eNSP installed. Setup downloads it once, in several pieces at a time, and marks it so Kubernetes never deletes it. Every seat on the server shares that one copy.

To set up another server without downloading it again, save it to a file on a server that has it:

```bash
ctr -n k8s.io images export --platform linux/amd64 aiden-image.tar docker.io/victhedev/aiden:latest
```

Copy the file over, then run setup with it:

```bash
./setup.sh --image-file /path/to/aiden-image.tar
```

## Running a class

**1. Create the lab.** Answer the questions, or pass the answers:

```bash
lab/create.sh ccna-monday --seats 20 --memory 8Gi --cores 2 --access l2
```

This only writes files to `labs/ccna-monday/`:

| File | What it is |
|---|---|
| `lab.env` | Your settings. Edit this one. |
| `manifests/` | One VM file and one Service file per seat, generated from `lab.env` |
| `endpoints` | The address or port each seat keeps |
| `connections.csv` | What to hand out to students (written by `apply.sh`) |

KubeVirt creates each running instance (VMI) from its VM, so there is no separate VMI file.

**2. See what would happen.**

```bash
lab/apply.sh ccna-monday --dry-run
```

**3. Start it.** The script waits until Windows itself answers RDP on each seat, which takes a few minutes, then prints the connections.

```bash
lab/apply.sh ccna-monday
```

**4. During class,** see every seat and whether RDP answers:

```bash
lab/status.sh ccna-monday
```

**5. After class.** This erases the VMs and keeps the settings, so next week is just `lab/apply.sh ccna-monday` again.

```bash
lab/delete.sh ccna-monday
```

## Choosing how students connect

| | `nodeport` | `l2` |
|---|---|---|
| Students type | `SERVER-IP:PORT` | An IP address |
| LAN addresses needed | None | One per seat |
| Prepare first | Nothing | Reserve addresses on the router |
| Works across routers | Yes | Only on the server's own network segment |

### Setting up addresses for `l2`

1. On your router, reserve a group of addresses **outside the DHCP range**.
2. Give them to Cilium, as a range or a whole block:

```bash
network/configure-l2.sh --range 10.1.1.12-10.1.1.17
network/configure-l2.sh --cidr 10.1.1.32/27
```

A block's first and last addresses are left unused, so a `/27` gives 30 seats.

The script stops if the addresses are outside the server's network, include the server or router, overlap another pool, belong to a running seat you would cut off, or are already in use. It cannot see devices that are switched off.

All labs share this pool. Only services labelled `l2-announce: "true"` receive an address, so nothing else is exposed by accident.

`l2` uses ARP to announce addresses. BGP is not set up by these scripts.

## Changing a lab

Run `lab/create.sh NAME` again, or edit `labs/NAME/lab.env` and regenerate:

```bash
lab/create.sh ccna-monday --regenerate
lab/apply.sh ccna-monday
```

**Running seats are never restarted without your say-so**, because a restart erases the student's work:

| You changed | What `apply.sh` does |
|---|---|
| Nothing | Leaves every seat alone |
| Added seats | Creates only the new ones |
| Memory, cores or image | Lists the affected seats and leaves them. Add `--recreate` to rebuild them. |
| Fewer seats | Lists the extra ones and leaves them. Add `--prune` to delete them. |
| `nodeport` to `l2`, or back | Replaces the addresses. VMs keep running, but students must reconnect. |

If there is not enough memory, or an address is taken, it stops before creating any seat.

## Fixing a student's seat

A restart gives a clean copy of Windows and erases what was on the seat. Its address stays the same.

```bash
virtctl -n eden-ccna-monday restart seat-07
```

Each lab lives in its own namespace, called `eden-` plus the lab's name.

## Watching traffic with Hubble

**In a browser.** Hubble UI has no login, so it is not published on the network. On the server, run:

```bash
kubectl -n kube-system port-forward svc/hubble-ui 12000:80
```

Then, on your own computer, run this and open <http://localhost:12000>:

```bash
ssh -N -L 12000:localhost:12000 root@SERVER-IP
```

**In the terminal:**

```bash
cilium hubble port-forward &
hubble observe --namespace eden-ccna-monday --follow
```

## Script reference

Every script has `--help`. Run them as root.

| Script | What it does |
|---|---|
| `setup.sh` | Runs the four install steps, then offers to set up `l2` |
| `install/01-prepare-host.sh` | Checks and prepares the server, installs containerd |
| `install/02-install-kubernetes.sh` | Creates the single-node cluster, without kube-proxy |
| `install/03-install-cilium.sh` | Installs Cilium, Hubble (CLI and UI) and L2 announcements. On an existing Cilium, turns on only what is missing. |
| `install/04-install-kubevirt.sh` | Installs KubeVirt and virtctl, downloads the Windows image |
| `network/configure-l2.sh` | Sets the LAN addresses seats may use. `--show` lists them. |
| `lab/create.sh` | Writes a lab's settings and manifests |
| `lab/apply.sh` | Starts or updates a lab |
| `lab/status.sh` | Shows seats, addresses and RDP state |
| `lab/delete.sh` | Deletes a lab. `--purge` also deletes its settings. |
| `teardown.sh` | Removes everything `setup.sh` added |
| `tests/run.sh` | Tests the scripts' logic with a fake cluster |

To run without questions, for example from automation, pass the options and `--yes`:

```bash
./setup.sh --interface eno1 --l2 10.1.1.32/27 --yes
```

### Settings in `lab.env`

| Setting | Meaning |
|---|---|
| `SEATS`, `MEMORY`, `CORES` | Number of VMs, and the size of each |
| `ACCESS` | `nodeport` or `l2` |
| `NODEPORT_START` | First port to try, from 30000 to 32767 |
| `IP_START` | First address to try in the pool. Empty means the first free one. |
| `CPU_MODEL` | Keep `host-passthrough`: eNSP needs nested virtualization |
| `IMAGE`, `IMAGE_PATH` | The Windows image, and the disk's path inside it |

## Versions

Every version is set in [`versions.env`](versions.env):

| Component | Version |
|---|---|
| Kubernetes | 1.37.4 |
| containerd | 2.2.4 |
| Cilium | 1.20.2 (CLI 0.20.1, Hubble CLI 1.20.2) |
| KubeVirt and virtctl | 1.9.0 |

A routine system update will not change Kubernetes or containerd. The install scripts never downgrade anything, and never change the version of a running Cilium. After editing `KUBEVIRT_VERSION`, use `install/04-install-kubevirt.sh --upgrade`.

Before changing versions, check that Kubernetes, Cilium and KubeVirt support each other, and try it on a spare machine.

The Windows image is set to `:latest`, so a new download can bring a different image. Use a fixed tag in `LAB_IMAGE` if you need every class to be identical.

## Troubleshooting

| Problem | What to do |
|---|---|
| `cgroup v1` check fails | Let `setup.sh` switch it, reboot, and run it again |
| Nested virtualization check fails | Put `options kvm_intel nested=1` (AMD: `kvm_amd`) in `/etc/modprobe.d/kvm.conf` and reboot |
| Setup is slow or downloads time out | Check the internet line: `ping -c 50 1.1.1.1` should lose nothing. Then run `./setup.sh` again; it carries on where it stopped. |
| Every new connection takes 15 seconds | Your router may not answer IPv6 lookups. Point the server at another DNS server, such as `1.1.1.1`. |
| `dnf` is very slow on openEuler | Use a nearer mirror from [openeuler.org/en/mirror/list](https://www.openeuler.org/en/mirror/list/) in `/etc/yum.repos.d/openEuler.repo` |
| "clashes with containerd.io" | Remove the distribution's own `containerd` or `docker.io` package first |
| `kubeadm init` failed part-way | Run `kubeadm reset -f`, then `./setup.sh` again |
| "Only N fit" | Use fewer seats or less memory, or delete another lab. VMs outside Kubernetes also use memory. |
| A seat is not answering | Windows may still be starting. Run `lab/status.sh NAME`, then `kubectl -n eden-NAME describe vmi seat-01` |
| A seat never starts | `kubectl -n eden-NAME get events --sort-by=.lastTimestamp` |
| `l2` address unreachable | The student must be on the same network segment. Check `network/configure-l2.sh --show` and `cilium status`. |
| "Manifests do not match lab.env" | Run `lab/create.sh NAME --regenerate` |
| "Already used by" another service | Run `lab/create.sh NAME --regenerate` to pick another address |

## Removing everything

```bash
./teardown.sh --dry-run   # see what would go
./teardown.sh
```

This deletes the cluster and **every lab**. It asks you to type the server's name first, and refuses to run on a cluster that `setup.sh` did not build. Containerd stays if it was there before, or if Docker uses it. Reboot afterwards.

## Security

- **Every seat has the same Windows login**, built into the image. Anyone who can reach a seat can sign in to it, including other students. Use EDEN in a supervised class on a trusted network.
- Setup turns the firewall off and SELinux to permissive.
- `--admin-user` gives that person full control of the cluster.
- `labs/` is ignored by Git because it holds internal addresses.

## Folders

```
setup.sh  teardown.sh  versions.env
install/   the four setup steps
network/   LAN addresses for seats
lab/       create, apply, status, delete
labs/      your labs (created by lab/create.sh)
lib/       shared code
tests/     logic tests
parked/    multi-node scripts, on hold and not part of this guide
```
