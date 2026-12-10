# Adding SSD Free Space to an OCP VM as LVM Storage

This guide covers how to take free space on a physical SSD attached to a Fedora host, present it to a virtual machine running an OpenShift cluster, and add it to an existing LVMS cluster so it becomes available via the `lvms-vg1` storage class.

## Prerequisites

- Fedora host with a physical SSD that has unallocated (free) space
- An OCP cluster running in a VM (libvirt/KVM) on that same Fedora host
- LVM Storage (LVMS) operator already installed on the cluster
- An existing `LVMCluster` CR with a volume group `vg1` exposing the `lvms-vg1` storage class

## Step 1: Identify Free Space on the SSD

On the **Fedora host**, find the SSD and its available free space:

```bash
lsblk -f
fdisk -l /dev/nvme0n1   # adjust device name to match your SSD
```

Check for unallocated space using `parted`:

```bash
sudo parted /dev/nvme0n1 print free
```

Look for a `Free Space` entry at the end of the disk. Note the start and end positions.

## Step 2: Create a New Partition from the Free Space

Create a new partition on the SSD using the free space:

```bash
sudo parted /dev/nvme0n1 mkpart primary <start> <end>
```

For example, if the free space starts at 500GB and runs to 1TB:

```bash
sudo parted /dev/nvme0n1 mkpart primary 500GB 1000GB
```

Verify the new partition was created:

```bash
lsblk /dev/nvme0n1
```

Note the new partition device name (e.g., `/dev/nvme0n1p4`).

> **Important:** Do NOT format the partition with a filesystem. LVMS expects a raw block device with no existing filesystem or LVM signature.

## Step 3: Create a Virtual Disk Image from the Partition (Option A — Image File)

If you prefer to use an image file backed by the partition, create a qcow2 or raw disk image on the new partition. First create a mount point and filesystem for staging:

```bash
sudo mkfs.xfs /dev/nvme0n1p4
sudo mkdir -p /mnt/vm-storage
sudo mount /dev/nvme0n1p4 /mnt/vm-storage
```

Create a raw disk image (raw performs better for block storage use cases):

```bash
sudo qemu-img create -f raw /mnt/vm-storage/ocp-lvms-disk.raw 200G
```

Adjust the size as needed for your use case.

### Make the Mount Persistent

Since the disk image file lives on this mounted partition, add an entry to `/etc/fstab` so the mount survives host reboots — otherwise libvirt won't find the image file when the VM starts:

```bash
# Get the UUID
sudo blkid /dev/nvme0n1p4

# Add to /etc/fstab
echo "UUID=<uuid-from-above> /mnt/vm-storage xfs defaults 0 0" | sudo tee -a /etc/fstab
```

> **Note:** This fstab entry is only needed for Option A because you created a filesystem to hold the image file. If you use Option B (passthrough) below, the partition stays raw and no fstab entry is needed.

## Step 3 (Alternative): Pass the Partition Directly (Option B — Block Device Passthrough)

For better performance, pass the raw partition directly to the VM instead of using an image file. The partition remains raw with no filesystem — no mount point and no `/etc/fstab` entry required. Skip the filesystem creation and image steps above and go directly to Step 4 using the partition device path.

## Step 4: Attach the Disk to the VM

The `vdb` argument is the target device name the disk will appear as inside the VM. Virtio disks are named `vda`, `vdb`, `vdc`, etc. Since `vda` is typically the VM's boot disk, `vdb` is used here as the next available slot. If your VM already has additional disks, check what's in use first and choose the next free one:

```bash
sudo virsh domblklist <vm-name>
```

### Option A — Using virsh (Image File)

```bash
sudo virsh attach-disk <vm-name> \
  /mnt/vm-storage/ocp-lvms-disk.raw \
  vdb \
  --persistent \
  --driver qemu \
  --subdriver raw \
  --targetbus virtio
```

### Option B — Using virsh (Block Device Passthrough)

Replace `/dev/<your-partition>` below with the actual partition device you created in Step 2 (e.g., `/dev/sda3`, `/dev/nvme1n1p2`, etc. — confirm with `lsblk`):

```bash
sudo virsh attach-disk <vm-name> \
  /dev/<your-partition> \
  vdb \
  --persistent \
  --type disk \
  --mode shareable \
  --driver qemu \
  --subdriver raw \
  --targetbus virtio
```

Replace `<vm-name>` with the name of your OCP VM (find it with `virsh list --all`).

> **Note:** After attaching the disk, Cockpit (or `virsh dumpxml`) may show "changes pending" and require a VM shutdown and restart. This is expected — `--persistent` saves the disk to the VM's XML definition, but block device passthrough typically cannot be hot-plugged into a running VM. You must fully shut down and restart the VM for the new disk to appear inside the guest:
>
> ```bash
> sudo virsh shutdown <vm-name>
> # Wait for the VM to fully stop
> sudo virsh start <vm-name>
> ```
>
> A reboot from inside the guest is **not** sufficient — the VM must be stopped and started from the host so libvirt re-reads the updated XML definition.

### Verify the Disk is Attached

```bash
sudo virsh domblklist <vm-name>
```

## Step 5: Verify the Disk is Visible Inside the VM

SSH into the VM (or use `oc debug node/`) and confirm the new disk is present:

```bash
oc debug node/<node-name> -- chroot /host lsblk
```

You should see a new device (e.g., `vdb`) with the size you specified. Make sure it has:

- No partitions
- No filesystem
- No LVM signatures

If it was previously used, wipe it:

```bash
oc debug node/<node-name> -- chroot /host wipefs -a /dev/vdb
```

## Step 6: Update the LVMCluster CR to Include the New Device

> **Note:** The example below reflects the current environment's LVMCluster CR — resource name `my-lvmcluster`, namespace `openshift-lvm-storage`, and explicit `deviceSelector.paths`. Your CR may differ depending on how the LVMS operator was originally installed and configured. Always retrieve your own CR first and adjust accordingly. The namespace may be `openshift-storage` or `openshift-lvm-storage` depending on the installation method, and the resource name may vary.

Get the current `LVMCluster` configuration:

```bash
oc get lvmcluster my-lvmcluster -n openshift-lvm-storage -o yaml
```

Edit the `LVMCluster` CR to add the new device to the existing volume group's `deviceSelector.paths` list:

```bash
oc edit lvmcluster my-lvmcluster -n openshift-lvm-storage
```

The existing CR has `/dev/vda` as the only path. Add the new device path alongside it (replace `/dev/vdb` with the actual device name shown by `lsblk` inside the VM):

**Before:**

```yaml
spec:
  storage:
    deviceClasses:
      - default: true
        deviceSelector:
          paths:
            - /dev/vda
        fstype: xfs
        name: vg1
        storageClassOptions:
          additionalParameters: {}
          reclaimPolicy: Delete
          volumeBindingMode: WaitForFirstConsumer
```

**After:**

```yaml
spec:
  storage:
    deviceClasses:
      - default: true
        deviceSelector:
          paths:
            - /dev/vda
            - /dev/vdb    # <-- new device added here
        fstype: xfs
        name: vg1
        storageClassOptions:
          additionalParameters: {}
          reclaimPolicy: Delete
          volumeBindingMode: WaitForFirstConsumer
```

> **Important:** Do not remove `/dev/vda` from the paths list — it backs the existing volume group and all current PVCs including NooBaa's backing store.

## Step 7: Verify the Storage is Available

After updating the `LVMCluster` CR, LVMS will detect and add the new device to the `vg1` volume group.

Check the `LVMCluster` status:

```bash
oc get lvmcluster -n openshift-storage -o jsonpath='{.items[*].status}' | jq .
```

Verify the volume group now reflects the additional capacity:

```bash
oc debug node/<node-name> -- chroot /host vgs
oc debug node/<node-name> -- chroot /host pvs
```

Confirm the `lvms-vg1` storage class is still present and functional:

```bash
oc get sc lvms-vg1
```

## Step 8: Test with a PVC

Create a test PVC to verify everything works:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: test-lvms-pvc
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: lvms-vg1
  resources:
    requests:
      storage: 5Gi
```

```bash
oc apply -f test-pvc.yaml
oc get pvc test-lvms-pvc
```

The PVC should transition to `Bound` status. Clean up after testing:

```bash
oc delete pvc test-lvms-pvc
```

## Troubleshooting

### LVMS Does Not Pick Up the New Device

- Confirm the device has no filesystem signatures: `wipefs -a /dev/vdb`
- Confirm the device is listed in the `LVMCluster` CR `deviceSelector.paths` if you are using explicit paths
- Check LVMS operator logs: `oc logs -n openshift-storage -l app.kubernetes.io/name=lvms-operator`
- Check the `vg-manager` logs: `oc logs -n openshift-storage -l app.kubernetes.io/name=vg-manager`

### Device Not Visible in VM After Attach

- Ensure the VM was defined with the disk (check `virsh dumpxml <vm-name>`)
- If the VM was running when you attached, you may need to reboot it
- Verify the libvirt/QEMU user has read/write permissions on the device or image file

### PVC Stuck in Pending

- Check events: `oc describe pvc <pvc-name>`
- Verify the `topolvm-node` pods are running: `oc get pods -n openshift-storage -l app.kubernetes.io/name=topolvm-node`
- Ensure there is enough free space in the volume group: `oc debug node/<node-name> -- chroot /host vgs`

## Note: Impact on Existing MCG/NooBaa Backed by lvms-vg1

If your environment has OpenShift Data Foundation's Multicloud Gateway (MCG/NooBaa) with a backing store PVC on the `lvms-vg1` storage class (exposing the `openshift-storage.noobaa.io` storage class), adding a new disk to the volume group will **not** cause issues.

- **Adding a disk is additive and non-disruptive.** LVM is designed to let you add physical volumes to an existing volume group without affecting any existing logical volumes. The NooBaa PVC that's already allocated on `lvms-vg1` will continue to live on its current physical extents — nothing moves or changes for it. The new disk simply adds free capacity to the volume group for future PVC allocations.
- **NooBaa doesn't know or care about the underlying topology.** MCG sees a PVC, not a disk. As long as that PVC stays bound and healthy (which it will), the `noobaa.io` storage class keeps working.
- **Mixed backing sources are fine at the LVM level.** The fact that the original disk came from a libvirt storage pool and the new one is a direct partition passthrough doesn't matter — once both are physical volumes in `vg1`, LVM treats them uniformly.
- **Device selector caution:** If your `LVMCluster` CR uses explicit `deviceSelector.paths`, make sure the existing device path stays in the list when you add the new one. Don't replace it — add alongside it. If you're using auto-discovery, both devices will be picked up without changes.
- **Thin provisioning:** If your `vg1` uses a thin pool (the LVMS default), LVMS will automatically extend it into the new space based on the `sizePercent` in your `thinPoolConfig`. No manual intervention needed.
