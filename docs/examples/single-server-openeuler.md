# Example: one server, 30 students, openEuler

This example takes one empty server to a running class of 30 students, each with a private Windows seat with eNSP. It uses openEuler 24.03 LTS. There is also [an example for Ubuntu](single-server-ubuntu.md) and [one for several servers](multi-server.md).

Output is shortened, and the times in it are only examples. Replace the names and addresses with your own.

## The plan

| | |
|---|---|
| **Class** | `ccna-monday`, 30 students |
| **Each seat** | 8 GiB of memory, 2 cores |
| **Server** | 32 cores (64 threads), 384 GB of memory, 1 TB SSD |
| **Server address** | `192.168.10.10`, router `192.168.10.1` |
| **Seat addresses** | `192.168.10.101` to `192.168.10.130`, one per student |

**Why 384 GB?** Each seat takes 8.5 GiB: its own 8 GiB, plus a little for running it. 30 seats take 255 GiB. EDEN also keeps 4 GiB free for the server, and Kubernetes needs a few more. That makes about 265 GiB, so 384 GB leaves room for spare seats.

## Before class day

### 1. Prepare the server and the network

In the server's BIOS, turn on virtualization: **Intel VT-x** or **AMD-V** (also called SVM).

On your router, reserve `192.168.10.101` to `192.168.10.130` so that DHCP never gives them to another device.

### 2. Install openEuler

Install openEuler 24.03 LTS with the default options, using the whole disk. A minimal install is enough. Set a password for `root`. Then give the server a name and a fixed address.

Sign in as `root`:

```bash
hostnamectl set-hostname eden-main
ip -br addr
nmcli connection show
```

Note the name of the network card and its connection, here both `eno1`. If the installer did not set a fixed address, set it now. If you are connected over SSH, sign in again at the new address.

```bash
nmcli connection modify eno1 ipv4.method manual ipv4.addresses 192.168.10.10/24 \
  ipv4.gateway 192.168.10.1 ipv4.dns "1.1.1.1 8.8.8.8"
nmcli connection up eno1
```

### 3. Download EDEN

```bash
dnf install -y git
git clone https://github.com/victor-akande/AIDEN.git
cd AIDEN
```

This can take several minutes, because the default openEuler package server is slow. EDEN picks a faster one for its own installs.

### 4. Check the server

This changes nothing:

```bash
./setup.sh --check
```

```
==> Checking this machine
    OK  x86_64 processor
    OK  openEuler 24.03 (LTS-SP4)
    FAIL  cgroup v1. Kubernetes 1.37.4 will not start on it (1.35 and newer need cgroup v2).
    OK  Hardware virtualization
    OK  Nested virtualization (needed by eNSP)
    OK  377 GiB of memory
    OK  850 GiB free for images and seats (/var/lib)
    OK  Can reach https://pkgs.k8s.io
    ...
    OK  Cluster networks do not overlap existing routes
```

The cgroup line is normal on some openEuler releases, and step 5 fixes it. If any other line says `FAIL`, fix that first. The README has more under [Troubleshooting](../../README.md#troubleshooting).

### 5. Install everything

One command installs it all and sets the seat addresses:

```bash
./setup.sh --interface eno1 --l2 192.168.10.101-192.168.10.130 --yes
```

`--yes` accepts the defaults, so setup does not stop to ask questions. Setup turns off swap, opens the firewall (firewalld) for the cluster and Remote Desktop, and sets SELinux to permissive. It remembers the old settings, so they can be put back later.

**If the check found cgroup v1,** setup switches it to v2 and stops there:

```
cgroup v2 is set. Reboot, then run this script again.
```

Restart the server, sign in again, and run the same command once more:

```bash
reboot
```

```bash
cd AIDEN
./setup.sh --interface eno1 --l2 192.168.10.101-192.168.10.130 --yes
```

```
Step 1 of 4: prepare the host
Step 2 of 4: Kubernetes
Step 3 of 4: Cilium and Hubble
Step 4 of 4: KubeVirt
==> Checking 192.168.10.101 - 192.168.10.130 (30 addresses)
    OK  No conflict with other pools or running seats
    OK  Nothing on the network answers for the free addresses (devices that are off cannot be seen)

Ready. Create a lab with: lab/create.sh --access l2

EDEN is ready. Create a lab with: lab/create.sh
```

In our tests this took about 20 minutes. Most of that depends on your internet line, because the Windows image is about 10 GB. If the line drops, run the same command again and it carries on.

Check that the server is ready:

```bash
kubectl get nodes
```

```
NAME        STATUS   ROLES           AGE   VERSION
eden-main   Ready    control-plane   18m   v1.37.4
```

### 6. Create the lab

```bash
cd ~/AIDEN
lab/create.sh ccna-monday --seats 30 --memory 8Gi --cores 2 --access l2
```

```
Created labs/ccna-monday: 30 seats, 2 cores and 8Gi each, l2 access.
Nothing is deployed yet. Next:
  lab/apply.sh ccna-monday --dry-run     see what would happen
  lab/apply.sh ccna-monday               deploy it
```

Then check the plan. This starts nothing:

```bash
lab/apply.sh ccna-monday --dry-run
```

```
==> Plan for lab 'ccna-monday' (namespace eden-ccna-monday)
    Create (30): seat-01 seat-02 seat-03 ... seat-30
    OK  Room for 30 new seats (up to 43 fit)
    OK  Addresses are free

Dry run. Nothing was changed.
```

## Class day

### 7. Start the seats

Start them well before class. The more seats start at once, the longer each one takes, so this allows up to 30 minutes:

```bash
cd ~/AIDEN
lab/apply.sh ccna-monday --timeout 1800
```

```
==> Deploying
service/seat-01-rdp created
...
==> Waiting for Windows to answer RDP (up to 1800s)
    seat-04  ready after 95s
    seat-11  ready after 102s
    ...
==> Connections (also in labs/ccna-monday/connections.csv)
    seat-01  192.168.10.101
    seat-02  192.168.10.102
    ...
    seat-30  192.168.10.130
```

The first time, start the lab a day early. You will know how long your server takes, and you can try a seat yourself.

### 8. Give each student a seat

`labs/ccna-monday/connections.csv` has one line per seat. Open it in a spreadsheet, add the students' names, and hand it out:

```
seat,address,port
seat-01,192.168.10.101,3389
seat-02,192.168.10.102,3389
```

### 9. Students connect

Students' laptops must be on the same network as the server. Each student:

1. Opens **Remote Desktop Connection** on Windows, or the **Windows App** on a Mac.
2. Types their seat's address, such as `192.168.10.101`.
3. Signs in with the Windows login you give them.

eNSP opens by itself, and the student can start building the lab.

### 10. During class

See every seat, and whether it answers:

```bash
lab/status.sh ccna-monday
```

```
ccna-monday
  SEAT       STATE                  ADDRESS                RDP        SERVER
  seat-01    Running                192.168.10.101:3389    answers    eden-main
  seat-02    Running                192.168.10.102:3389    answers    eden-main
  ...
```

If a student's seat is broken, restart it. **This erases everything on that seat** and gives a clean one at the same address:

```bash
virtctl -n eden-ccna-monday restart seat-07
```

If a late student needs a seat, first add an address, by reserving `192.168.10.131` on your router and running `network/configure-l2.sh --range 192.168.10.101-192.168.10.131`. Then raise the number of seats and apply it. Seats that are running are not touched:

```bash
lab/create.sh ccna-monday --seats 31 --yes
lab/apply.sh ccna-monday
```

### 11. After class

Tell students to copy anything they want to keep off their seat first. Then delete the seats, which **erases everything on them**:

```bash
lab/delete.sh ccna-monday
```

Your settings are kept. For the next group, or next week, start the same lab again with clean seats and the same addresses:

```bash
lab/apply.sh ccna-monday --timeout 1800
```

## When you no longer need EDEN

This deletes every lab and puts the server back to how it was before setup. It asks you to type the main server's name, `eden-main`, to confirm:

```bash
./teardown.sh --dry-run   # see what would go
./teardown.sh
```

Restart the server afterwards.
