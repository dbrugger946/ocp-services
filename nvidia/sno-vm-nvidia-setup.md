# NVIDIA GPU Passthrough for Single Node OpenShift on a Fedora VM

Set up GPU passthrough of an NVIDIA GeForce RTX 5060 Max-Q (Mobile) from a
Fedora laptop host into a KVM/libvirt virtual machine running a Single Node
OpenShift (SNO) cluster, then install the NVIDIA GPU Operator so workloads on
the cluster can consume the GPU.

**GPU:** NVIDIA GB206M [GeForce RTX 5060 Max-Q / Mobile] — PCI ID `10de:2d19`

## What you get

- PCI passthrough of the RTX 5060 from the Fedora host into the SNO VM
- NVIDIA GPU Operator deployed on the cluster (driver, device plugin, toolkit)
- GPU available as an allocatable resource (`nvidia.com/gpu`) for pods

## Prerequisites

- Fedora host (laptop) with an NVIDIA GeForce RTX 5060 Max-Q / Mobile
  (Lenovo, subsystem `17aa:3e2f`)
- IOMMU-capable CPU (Intel VT-d or AMD-Vi)
- A running SNO cluster inside a KVM/libvirt VM on the same host
- `oc` logged in as cluster-admin
- `virsh` available on the Fedora host with root or libvirt group access
- Secure Boot disabled in the host BIOS (required for VFIO driver binding)
- Laptop display must NOT rely on the NVIDIA GPU (this is a passthrough setup
  — the GPU will be fully handed to the VM and unavailable to the host desktop;
  the laptop's integrated GPU (Intel/AMD) must drive the display)

## Part 1 — Fedora Host Configuration


### Step 1: Enable IOMMU in the Kernel

Edit the GRUB configuration to enable IOMMU:

For Intel CPUs use:  
```bash
sudo grubby --update-kernel=ALL --args="intel_iommu=on iommu=pt"
```

For AMD CPUs use:

```bash
sudo grubby --update-kernel=ALL --args="amd_iommu=on iommu=pt"
```

Reboot the host:

```bash
sudo reboot
```

After reboot, verify IOMMU is active:

```bash
dmesg | grep -i -e DMAR -e IOMMU
```

You should see messages confirming IOMMU is enabled and translation is active.

### Step 2: Identify the GPU PCI Address and IOMMU Group

Find the PCI address of the RTX 5060:

```bash
lspci -nn | grep -i nvidia
```

For the RTX 5060 Max-Q on a Lenovo laptop you will see:

```
01:00.0 VGA compatible controller [0300]: NVIDIA Corporation GB206M [GeForce RTX 5060 Max-Q / Mobile] [10de:2d19] (rev a1)
01:00.1 Audio device [0403]: NVIDIA Corporation [10de:22f1] (rev a1)
```

Note the PCI addresses (`01:00.0` and `01:00.1`) and the vendor:device IDs
(`10de:2d19` for the GPU, `10de:22f1` for the audio function). Both must be
passed through together since they share an IOMMU group.

> **Laptop note:** Some laptop NVIDIA GPUs only expose the VGA function without
> a separate audio function. Run `lspci -nn | grep -i nvidia` and note all
> devices shown — pass through every one that shares the IOMMU group.

Verify the IOMMU group contains only these devices:

```bash
for d in /sys/kernel/iommu_groups/*/devices/*; do
  echo "IOMMU Group $(basename $(dirname $(dirname $d))): $(lspci -nns $(basename $d))";
done | grep -i nvidia
```

> **Important:** All devices in the same IOMMU group must be passed through
> together. If the IOMMU group includes other devices (a bridge, for example),
> you may need ACS override patches or a different PCIe slot.

### Step 3: Unbind the GPU from Host Drivers and Bind to VFIO

On Fedora, `nouveau` is built into the initramfs and can claim the GPU before
`vfio-pci` gets a chance. All three parts below are required — blacklisting
alone is not enough.

#### 3a. Blacklist all NVIDIA drivers

The `install <module> /bin/false` lines are essential — `blacklist` alone only
prevents autoloading and can be bypassed by explicit `modprobe` calls from
services or udev rules:

```bash
cat <<EOF | sudo tee /etc/modprobe.d/blacklist-nvidia.conf
blacklist nouveau
blacklist nvidia
blacklist nvidia_drm
blacklist nvidia_modeset
install nouveau /bin/false
install nvidia /bin/false
install nvidia_drm /bin/false
install nvidia_modeset /bin/false
EOF
```

#### 3b. Disable nvidia-modprobe (RPM Fusion / Fedora-specific)

If you have the proprietary NVIDIA driver installed (RPM Fusion `akmod-nvidia`
or `xorg-x11-drv-nvidia`), the package includes `/usr/sbin/nvidia-modprobe` —
a **setuid binary** that bypasses all modprobe blacklists by loading the kernel
module directly. No amount of modprobe configuration will prevent it from
claiming the GPU.

Check if it is installed:

```bash
rpm -q nvidia-modprobe
```

If installed, disable it and the associated services:

```bash
sudo chmod 000 /usr/sbin/nvidia-modprobe

sudo systemctl disable --now nvidia-powerd.service
sudo systemctl disable --now nvidia-persistenced.service
sudo systemctl mask nvidia-powerd.service nvidia-persistenced.service nvidia-fallback.service
```

> **Note:** This disables the NVIDIA driver on the host entirely. The laptop
> display must run on the integrated GPU (Intel/AMD). If you later want to use
> the NVIDIA GPU on the host instead of passing it through, reverse these
> changes: `sudo chmod 755 /usr/sbin/nvidia-modprobe` and
> `sudo systemctl unmask nvidia-powerd nvidia-persistenced nvidia-fallback`.

#### 3c. Configure VFIO to claim the GPU by PCI ID

```bash
echo "options vfio-pci ids=10de:2d19,10de:22f1" | sudo tee /etc/modprobe.d/vfio.conf
```

> If your laptop has no audio function at `01:00.1`, use only the GPU ID:
> `options vfio-pci ids=10de:2d19`

#### 3d. Remove the nvidia kernel module files from disk

If the nvidia driver still loads despite all blacklists (common with RPM Fusion
`kmod-nvidia` packages), the most reliable solution is to rename the module
files so the kernel cannot find them:

```bash
sudo find /usr/lib/modules/$(uname -r) -name "nvidia*.ko*" -exec mv {} {}.disabled \;
sudo depmod -a
```

To reverse later when you want the nvidia driver on the host again:

```bash
sudo find /usr/lib/modules/$(uname -r) -name "nvidia*.ko*.disabled" \
  | while read f; do sudo mv "$f" "${f%.disabled}"; done
sudo depmod -a
```

#### 3e. Force VFIO into the initramfs and exclude nvidia drivers

The dracut config must both **add** the VFIO modules and **remove** all NVIDIA
drivers from the initramfs:

```bash
cat <<EOF | sudo tee /etc/dracut.conf.d/vfio.conf
add_drivers+=" vfio vfio_iommu_type1 vfio_pci "
omit_drivers+=" nouveau nvidia nvidia_drm nvidia_modeset "
EOF
```

Ensure `vfio-pci` loads at boot (without this, the module may not auto-load
and the device will have no driver bound):

```bash
echo "vfio-pci" | sudo tee /etc/modules-load.d/vfio-pci.conf
```

Add kernel command line blacklists as a defense-in-depth layer:

```bash
sudo grubby --update-kernel=ALL \
  --args="rd.driver.blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset modprobe.blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset"
```

Rebuild the initramfs:

```bash
sudo dracut -f --kver $(uname -r)
```

#### 3d. Reboot and verify

```bash
sudo reboot
```

After reboot, verify the GPU is bound to `vfio-pci`:

```bash
lspci -nnk -s 01:00.0
```

Expected output:

```
01:00.0 VGA compatible controller [0300]: NVIDIA Corporation GB206M [GeForce RTX 5060 Max-Q / Mobile] [10de:2d19] (rev a1)
        Subsystem: Lenovo Device [17aa:3e2f]
        Kernel driver in use: vfio-pci
        Kernel modules: nouveau, nvidia_drm, nvidia
```

The `Kernel driver in use` must show `vfio-pci`. The `Kernel modules` line
lists what *could* drive the device — that is fine as long as `vfio-pci` won
the race.

> **If nouveau is still bound** after these steps, run the following diagnostic
> checks (see Troubleshooting section below for details):
>
> ```bash
> # Verify nouveau is not in the initramfs
> lsinitrd /boot/initramfs-$(uname -r).img | grep -i nouveau
>
> # Verify vfio-pci IS in the initramfs
> lsinitrd /boot/initramfs-$(uname -r).img | grep vfio
>
> # Verify kernel command line has the blacklist
> cat /proc/cmdline | grep nouveau
> ```

### Step 4: Attach the GPU to the SNO VM

Find your VM name:

```bash
sudo virsh list --all
```

Shut down the VM if it is running:

```bash
sudo virsh shutdown <vm-name>
```

Create XML files for the PCI devices. Replace the bus/slot/function numbers
with the values from your `lspci` output (convert hex to decimal for the virsh
XML — `01:00.0` becomes bus=`0x01`, slot=`0x00`, function=`0x0`):

GPU device (`gpu.xml`):

```xml
<hostdev mode='subsystem' type='pci' managed='yes'>
  <source>
    <address domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
  </source>
</hostdev>
```

GPU audio device (`gpu-audio.xml`):

```xml
<hostdev mode='subsystem' type='pci' managed='yes'>
  <source>
    <address domain='0x0000' bus='0x01' slot='0x00' function='0x1'/>
  </source>
</hostdev>
```

Attach both devices to the VM:

```bash
sudo virsh attach-device <vm-name> gpu.xml --config
sudo virsh attach-device <vm-name> gpu-audio.xml --config
```

Start the VM:

```bash
sudo virsh start <vm-name>
```

### Step 5: Verify the GPU is Visible Inside the VM

SSH into the SNO node or use `oc debug`:

```bash
oc debug node/<node-name> -- chroot /host lspci -nn | grep -i nvidia
```

You should see the RTX 5060 listed. If it does not appear, check the VM XML
definition (`virsh dumpxml <vm-name>`) and confirm the hostdev entries are
present.

## Part 2 — OpenShift GPU Operator Installation

### Step 6: Create the NVIDIA GPU Operator Namespace

```bash
oc create namespace nvidia-gpu-operator
```

### Step 7: Install the Node Feature Discovery (NFD) Operator

The GPU Operator depends on NFD to label GPU nodes. Install NFD from
OperatorHub:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-nfd
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-nfd
  namespace: openshift-nfd
spec:
  targetNamespaces:
    - openshift-nfd
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: nfd
  namespace: openshift-nfd
spec:
  channel: stable
  name: nfd
  source: redhat-operators
  sourceNamespace: openshift-marketplace
```

```bash
oc apply -f nfd-operator.yaml
```

Wait for the NFD operator CSV to reach `Succeeded`:

```bash
oc get csv -n openshift-nfd -w
```

Create the NFD instance to start labeling nodes:

```yaml
apiVersion: nfd.openshift.io/v1
kind: NodeFeatureDiscovery
metadata:
  name: nfd-instance
  namespace: openshift-nfd
spec:
  operand:
    image: registry.redhat.io/openshift4/ose-node-feature-discovery-rhel9:latest
    servicePort: 12000
  workerConfig:
    configData: |
      sources:
        pci:
          deviceClassWhitelist:
            - "0300"
            - "0302"
          deviceLabelFields:
            - vendor
```

```bash
oc apply -f nfd-instance.yaml
```

Verify the node gets labeled with PCI GPU labels:

```bash
oc get node -o json | jq '.items[].metadata.labels' | grep -i pci
```

You should see a label like `feature.node.kubernetes.io/pci-10de.present=true`.

### Step 8: Install the NVIDIA GPU Operator

Install the GPU Operator from the certified-operators catalog. This uses the
pre-built driver containers from NVIDIA that match the RHCOS kernel shipped
with your OCP version:

```yaml
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: nvidia-gpu-operator
  namespace: nvidia-gpu-operator
spec:
  targetNamespaces:
    - nvidia-gpu-operator
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: gpu-operator-certified
  namespace: nvidia-gpu-operator
spec:
  channel: v24.9
  name: gpu-operator-certified
  source: certified-operators
  sourceNamespace: openshift-marketplace
```

> **Note:** Check the available channels for the latest version:
> `oc get packagemanifest gpu-operator-certified -n openshift-marketplace -o jsonpath='{.status.channels[*].name}'`

```bash
oc apply -f gpu-operator.yaml
```

Wait for the GPU Operator CSV to reach `Succeeded`:

```bash
oc get csv -n nvidia-gpu-operator -w
```

### Step 9: Create the ClusterPolicy

The `ClusterPolicy` CR tells the GPU Operator what components to deploy. For a
SNO VM with PCI passthrough, use the default policy — the operator will
auto-detect the GPU and deploy the appropriate driver container:

```yaml
apiVersion: nvidia.com/v1
kind: ClusterPolicy
metadata:
  name: gpu-cluster-policy
spec:
  operator:
    defaultRuntime: crio
  driver:
    enabled: true
    repoConfig:
      configMapName: ""
  toolkit:
    enabled: true
  devicePlugin:
    enabled: true
  dcgmExporter:
    enabled: true
  gfd:
    enabled: true
  migManager:
    enabled: false
  nodeStatusExporter:
    enabled: true
  sandboxDevicePlugin:
    enabled: false
  vgpuManager:
    enabled: false
  vgpuDeviceManager:
    enabled: false
  vfioManager:
    enabled: false
```

```bash
oc apply -f clusterpolicy.yaml
```

Watch the GPU Operator pods deploy in the namespace:

```bash
oc get pods -n nvidia-gpu-operator -w
```

Wait until all pods (driver, device-plugin, toolkit, dcgm-exporter, gfd)
reach `Running` or `Completed` state. The driver container build can take
several minutes on first deployment.

### Step 10: Verify the GPU is Allocatable

Check the node's allocatable resources:

```bash
oc get node <node-name> -o json | jq '.status.allocatable' | grep nvidia
```

You should see:

```json
"nvidia.com/gpu": "1"
```

Verify the NVIDIA driver is loaded and sees the card:

```bash
oc debug node/<node-name> -- chroot /host nvidia-smi
```

This should show the RTX 5060 with driver version and memory information.

## Part 3 — Validation

### Step 11: Run a Test GPU Workload

Deploy a simple CUDA vector-add pod to confirm the GPU is usable by workloads:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: cuda-vectoradd
  namespace: default
spec:
  restartPolicy: OnFailure
  containers:
    - name: cuda-vectoradd
      image: nvcr.io/nvidia/k8s/cuda-sample:vectoradd-cuda12.6.0
      resources:
        limits:
          nvidia.com/gpu: 1
```

```bash
oc apply -f cuda-test.yaml
```

Check the pod logs:

```bash
oc logs cuda-vectoradd
```

You should see output indicating the vector addition test passed. Clean up:

```bash
oc delete pod cuda-vectoradd
```

## Troubleshooting

### nouveau Still Bound Instead of vfio-pci

If `lspci -nnk -s 01:00.0` still shows `Kernel driver in use: nouveau` after
following Step 3, work through these checks in order:

**1. Verify nouveau is excluded from the initramfs:**

```bash
lsinitrd /boot/initramfs-$(uname -r).img | grep -i nouveau
```

If nouveau modules appear in the output, the dracut `omit_drivers` config was
not applied. Re-check `/etc/dracut.conf.d/vfio.conf` has the `omit_drivers`
line and rebuild:

```bash
sudo dracut -f --kver $(uname -r)
```

**2. Verify vfio-pci is in the initramfs:**

```bash
lsinitrd /boot/initramfs-$(uname -r).img | grep vfio
```

You should see `vfio.ko`, `vfio_iommu_type1.ko`, and `vfio_pci.ko` (or
`vfio-pci.ko`).

**3. Verify the kernel command line:**

```bash
cat /proc/cmdline
```

Must contain both `rd.driver.blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset`
and `modprobe.blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset`, plus either
`intel_iommu=on` or `amd_iommu=on` with `iommu=pt`.

> **Common pitfall:** If you only blacklist `nouveau` but have the proprietary
> NVIDIA driver installed (from RPM Fusion, negativo17, or NVIDIA's runfile),
> the `nvidia`/`nvidia_drm`/`nvidia_modeset` modules will grab the GPU instead.
> Both driver families must be blacklisted.

**4. Check for nvidia-modprobe (setuid binary):**

```bash
rpm -q nvidia-modprobe
ls -la /usr/sbin/nvidia-modprobe
```

If installed and executable, it will load the nvidia module regardless of all
blacklists. See Step 3b for how to disable it.

**5. Manually unbind and rebind (temporary, does not survive reboot):**

If you need to test passthrough before getting the boot-time binding right:

```bash
# Unbind from nouveau
echo 0000:01:00.0 | sudo tee /sys/bus/pci/devices/0000:01:00.0/driver/unbind

# Bind to vfio-pci
echo 10de 2d19 | sudo tee /sys/bus/pci/drivers/vfio-pci/new_id
echo 0000:01:00.0 | sudo tee /sys/bus/pci/drivers/vfio-pci/bind
```

Verify:

```bash
lspci -nnk -s 01:00.0
```

**6. Fedora with multiple initramfs images:**

Fedora keeps an initramfs per installed kernel. If you booted a different
kernel than the one you rebuilt, the old initramfs (with nouveau) is used.
Rebuild for all kernels:

```bash
sudo dracut -f --regenerate-all
```

### GPU Not Visible in VM

- Verify IOMMU is enabled: `dmesg | grep -i iommu`
- Confirm the GPU is bound to `vfio-pci` on the host: `lspci -nnk -s 01:00.0`
- Check that both the GPU and its audio function are attached to the VM
- Inspect the VM XML: `virsh dumpxml <vm-name> | grep -A5 hostdev`

### Driver Pod CrashLoopBackOff

- Check driver pod logs: `oc logs -n nvidia-gpu-operator -l app=nvidia-driver-daemonset`
- Ensure the RHCOS kernel version has a matching pre-built driver container.
  Check available versions: `oc get packagemanifest gpu-operator-certified -n openshift-marketplace -o jsonpath='{.status.channels[*].name}'`
- Verify Secure Boot is disabled — the NVIDIA kernel module cannot load with
  Secure Boot unless it is signed

### nvidia-smi Shows No Devices

- Confirm PCI passthrough is working: `oc debug node/<node-name> -- chroot /host lspci | grep -i nvidia`
- Restart the driver daemonset: `oc delete pod -n nvidia-gpu-operator -l app=nvidia-driver-daemonset`
- Check dmesg inside the node for VFIO or NVIDIA errors:
  `oc debug node/<node-name> -- chroot /host dmesg | grep -iE 'nvidia|vfio'`

### NFD Not Labeling the Node

- Verify NFD pods are running: `oc get pods -n openshift-nfd`
- Check the NFD worker log: `oc logs -n openshift-nfd -l app.kubernetes.io/component=worker`
- Manually verify PCI device is discoverable: `oc debug node/<node-name> -- chroot /host lspci -nn | grep 10de`
