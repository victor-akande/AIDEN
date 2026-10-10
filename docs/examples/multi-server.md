# Example: four servers, 50 students

This example takes four empty servers to a running class of 50 students, each with a private Windows seat with eNSP. One server is the **main server** and three are **workers**. With fewer workers the steps are the same: leave the extra ones out. There are also single-server examples for [Ubuntu](single-server-ubuntu.md) and [openEuler](single-server-openeuler.md).

Output is shortened, and the times in it are only examples. Replace the names and addresses with your own.

## The plan

| Server | Address | System | Signs in as |
|---|---|---|---|
| `eden-main` (main server) | `192.168.10.10` | openEuler 24.03 LTS | `root` |
| `eden-w1` (worker) | `192.168.10.11` | openEuler 24.03 LTS | `root` |
| `eden-w2` (worker) | `192.168.10.12` | openEuler 24.03 LTS | `root` |
| `eden-w3` (worker) | `192.168.10.13` | Ubuntu Server 24.04 | `eden` |

The systems are mixed to show both. You can use the same one everywhere.

| | |
|---|---|
| **Class** | `ccnp-friday`, 50 students |
| **Each seat** | 8 GiB of memory, 2 cores |
| **Each server** | 16 cores (32 threads), 192 GB of memory, 1 TB SSD |
| **Seat addresses** | `192.168.10.101` to `192.168.10.150`, one per student |

**Why 192 GB each?** Each seat takes 8.5 GiB: its own 8 GiB, plus a little for running it. A server this size holds about 21 seats, so four hold over 80. If one fails, the other three still have room for all 50.

**Bigger seats:** these four servers also have room for 50 seats of 12 GiB, for larger topologies. Use `--memory 12Gi` in step 8. If a server fails then, the other three cannot hold all 50.

## Before class day

### 1. Prepare the servers and the network

In each server's BIOS, turn on virtualization: **Intel VT-x** or **AMD-V** (also called SVM).

Connect all four servers to the same network. A fast switch helps, because the main server sends the 10 GB Windows image to each worker.

On your router, reserve `192.168.10.101` to `192.168.10.150` so that DHCP never gives them to another device.

### 2. Install the operating systems

Install each server with the default options, using the whole disk. On openEuler, a minimal install is enough; set a password for `root`. On Ubuntu, create the user `eden` and choose **Install OpenSSH server** when asked.

Then give each server its name and fixed address from the plan. **On openEuler,** as `root`, for example on `eden-w1`:

```bash
hostnamectl set-hostname eden-w1
nmcli connection modify eno1 ipv4.method manual ipv4.addresses 192.168.10.11/24 \
  ipv4.gateway 192.168.10.1 ipv4.dns "1.1.1.1 8.8.8.8"
nmcli connection up eno1
```

Here `eno1` is the network card's connection. See yours with `nmcli connection show`.

**On Ubuntu,** on `eden-w3`, create `/etc/netplan/90-eden.yaml`:

```yaml
network:
  version: 2
  ethernets:
    eno1:
      dhcp4: false
      addresses: [192.168.10.13/24]
      routes:
        - to: default
          via: 192.168.10.1
      nameservers:
        addresses: [1.1.1.1, 8.8.8.8]
```

```bash
sudo hostnamectl set-hostname eden-w3
sudo chmod 600 /etc/netplan/90-eden.yaml
sudo netplan apply
```

### 3. Let `eden` use sudo without a password (Ubuntu workers only)

The main server signs in to Ubuntu workers as this user. On `eden-w3`:

```bash
echo 'eden ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/90-eden
sudo chmod 440 /etc/sudoers.d/90-eden
```

### 4. Let the main server sign in to the workers

Run everything from here on **on the main server only**, as `root`. Each `ssh-copy-id` asks for that worker's password once:

```bash
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519
ssh-copy-id root@192.168.10.11
ssh-copy-id root@192.168.10.12
ssh-copy-id eden@192.168.10.13
```

### 5. Download EDEN

```bash
dnf install -y git
git clone https://github.com/victor-akande/AIDEN.git
cd AIDEN
```

The first command can take several minutes, because the default openEuler package server is slow. EDEN picks a faster one for its own installs.

### 6. Check the main server

This changes nothing:

```bash
./setup.sh --check
```

If it says `FAIL  cgroup v1`, that is normal on some openEuler releases, and step 7 fixes it. If any other line says `FAIL`, fix that first. Setup checks the workers itself.

### 7. Install everything

One command installs all four servers and sets the seat addresses:

```bash
./setup.sh --interface eno1 --l2 192.168.10.101-192.168.10.150 --reboot-workers --yes \
  --workers 192.168.10.11,192.168.10.12,eden@192.168.10.13
```

`--yes` accepts the defaults, so setup does not stop to ask questions. `--reboot-workers` lets setup restart a worker that has to switch to cgroup v2. On every server, setup turns off swap, opens the firewall for the cluster and Remote Desktop, and sets SELinux to permissive on openEuler. It remembers the old settings, so they can be put back later.

**If the main server uses cgroup v1,** setup switches it to v2 and stops. Restart the server with `reboot`, sign in again, and run the same command once more from the `AIDEN` folder.

The workers are prepared while the main server is installed. Then they join one after the other:

```
Step 1 of 4: prepare the host
Step 2 of 4: Kubernetes
Step 3 of 4: Cilium and Hubble
Step 4 of 4: KubeVirt

Adding the worker 192.168.10.11
    OK  eden-w1 is ready
    Copying the seat image to eden-w1 over your network. This takes a few minutes.
    OK  eden-w1 has the seat image and is open for seats
...
==> Checking 192.168.10.101 - 192.168.10.150 (50 addresses)
    OK  No conflict with other pools or running seats

EDEN is ready. Create a lab with: lab/create.sh
```

In our tests, a main server and two workers took about 35 minutes. Allow 5 to 10 minutes more for each extra worker. If a worker fails, the rest still works. Fix the problem and add it again, for example with `cluster/add-worker.sh 192.168.10.11`.

Check that all four are ready:

```bash
kubectl get nodes
```

```
NAME        STATUS   ROLES           AGE   VERSION
eden-main   Ready    control-plane   41m   v1.37.4
eden-w1     Ready    <none>          19m   v1.37.4
eden-w2     Ready    <none>          13m   v1.37.4
eden-w3     Ready    <none>          6m    v1.37.4
```

### 8. Create the lab

```bash
cd ~/AIDEN
lab/create.sh ccnp-friday --seats 50 --memory 8Gi --cores 2 --access l2
```

Then check the plan. This starts nothing:

```bash
lab/apply.sh ccnp-friday --dry-run
```

```
==> Plan for lab 'ccnp-friday' (namespace eden-ccnp-friday)
    Create (50): seat-01 seat-02 seat-03 ... seat-50
    OK  Room for 50 new seats (up to 87 fit)
    OK  Addresses are free

Dry run. Nothing was changed.
```

EDEN spreads the seats over all four servers, about 12 or 13 on each. You do not have to choose.

## Class day

### 9. Start the seats

Start them well before class. The more seats start at once, the longer each one takes, so this allows up to 30 minutes:

```bash
cd ~/AIDEN
lab/apply.sh ccnp-friday --timeout 1800
```

```
==> Deploying
service/seat-01-rdp created
...
==> Waiting for Windows to answer RDP (up to 1800s)
    seat-04  ready after 95s
    seat-11  ready after 102s
    ...
==> Connections (also in labs/ccnp-friday/connections.csv)
    seat-01  192.168.10.101
    seat-02  192.168.10.102
    ...
    seat-50  192.168.10.150
```

The first time, start the lab a day early. You will know how long your servers take, and you can try a seat yourself.

### 10. Give each student a seat

`labs/ccnp-friday/connections.csv` has one line per seat. Open it in a spreadsheet, add the students' names, and hand it out:

```
seat,address,port
seat-01,192.168.10.101,3389
seat-02,192.168.10.102,3389
```

### 11. Students connect

Students' laptops must be on the same network as the servers. Each student:

1. Opens **Remote Desktop Connection** on Windows, or the **Windows App** on a Mac.
2. Types their seat's address, such as `192.168.10.101`.
3. Signs in with the Windows login you give them.

eNSP opens by itself, and the student can start building the lab.

### 12. During class

See every seat, and whether it answers:

```bash
lab/status.sh ccnp-friday
```

```
ccnp-friday
  SEAT       STATE                  ADDRESS                RDP        SERVER
  seat-01    Running                192.168.10.101:3389    answers    eden-main
  seat-02    Running                192.168.10.102:3389    answers    eden-w1
  seat-03    Running                192.168.10.103:3389    answers    eden-w2
  seat-04    Running                192.168.10.104:3389    answers    eden-w3
  ...
```

If a student's seat is broken, restart it. **This erases everything on that seat** and gives a clean one at the same address:

```bash
virtctl -n eden-ccnp-friday restart seat-07
```

If a late student needs a seat, first add an address, by reserving `192.168.10.151` on your router and running `network/configure-l2.sh --range 192.168.10.101-192.168.10.151`. Then raise the number of seats and apply it. Seats that are running are not touched:

```bash
lab/create.sh ccnp-friday --seats 51 --yes
lab/apply.sh ccnp-friday
```

**If a worker fails,** its students lose their connection and anything they had not saved elsewhere. Make sure the server is really switched off, then tell EDEN it is gone:

```bash
cluster/remove-worker.sh eden-w2 --gone
```

Its seats start again, clean, on the other three servers and keep their addresses. Three servers have room for all 50 seats. Once the server is repaired and switched on, add it back:

```bash
cluster/add-worker.sh 192.168.10.12
```

### 13. After class

Tell students to copy anything they want to keep off their seat first. Then delete the seats, which **erases everything on them**:

```bash
lab/delete.sh ccnp-friday
```

Your settings are kept. For the next group, or next week, start the same lab again with clean seats and the same addresses:

```bash
lab/apply.sh ccnp-friday --timeout 1800
```

## When you no longer need EDEN

This deletes every lab and puts the servers back to how they were before setup. It asks you to type the main server's name, `eden-main`, to confirm:

```bash
./teardown.sh --dry-run   # see what would go
./teardown.sh
```

Restart the servers afterwards.
