# ODF Multi-Cloud Gateway (MCG) on Single Node OpenShift with LVMS

Deploy the Red Hat OpenShift Data Foundation Multi-Cloud Gateway (NooBaa) on
a single node OpenShift 4.22 cluster, backed by the LVMS storage class
`lvms-vg1`. This gives you S3-compatible object storage without deploying
Ceph — MCG uses `lvms-vg1` directly for its database PVC.

## What you get

- NooBaa S3-compatible object storage endpoint
- `ObjectBucketClaim` / `ObjectBucket` custom resources for provisioning buckets
- NooBaa database PVC backed by `lvms-vg1` (local disk via LVM Storage)
- Standalone MCG — no Ceph OSDs, monitors, or MDS required

## Prerequisites

- OpenShift 4.22 single node cluster, `oc` logged in as cluster-admin
- LVM Storage operator installed with a `LVMCluster` configured and the
  `lvms-vg1` StorageClass available:

  ```
  oc get sc lvms-vg1
  ```

- The `lvms-vg1` volume is a **dedicated 140GB LVM slice** from the Fedora
  host's storage pool (the cluster VM's OS and workloads run on a separate
  LVM volume). The NooBaa database PVC is sized to 20Gi in
  `noobaa/noobaa-patch.yaml` — adjust if your capacity budget is different.

## Directory structure

```
mcg-lvm-sno/
├── odf/                                # ODF operator and MCG storage resources
│   ├── operator/
│   │   ├── namespace.yaml              # openshift-storage namespace
│   │   ├── operatorgroup.yaml          # OperatorGroup scoped to openshift-storage
│   │   ├── subscription.yaml           # ODF operator subscription (stable-4.22)
│   │   └── kustomization.yaml
│   ├── mcg/
│   │   ├── storagecluster.yaml         # StorageCluster in standalone MCG mode (lvms-vg1)
│   │   └── kustomization.yaml
│   ├── deploy-operator.sh              # Script to deploy just the operator
│   ├── deploy-mcg.sh                   # Script to deploy operator + MCG
│   ├── test.sh                         # Bucket test script
│   └── README.md                       # General ODF notes
├── noobaa/                             # NooBaa CLI tools and tuning
│   ├── noobaa-patch.yaml               # Tunes NooBaa resources and DB PVC size for SNO
│   ├── deploy.sh                       # NooBaa standalone deploy script
│   ├── install-cli.sh                  # Installs the noobaa CLI
│   ├── upgrade.sh                      # Upgrade script
│   ├── system/                         # Backing store and bucket class resources
│   │   ├── backingstore.yaml
│   │   ├── bucketclass.yaml
│   │   ├── aws-secret.yaml.tpl
│   │   └── kustomization.yaml
│   └── README.md                       # NooBaa usage tips and S3 access
└── readme.md
```

## Install

### 1. Install the ODF operator

Apply the operator resources — namespace, operator group, and subscription:

```
oc apply -k odf/operator/
```

Wait for the operator CSV to reach `Succeeded`:

```
oc get csv -n openshift-storage -w
```

Confirm the ODF operator pods are running:

```
oc get pods -n openshift-storage
```

### 2. Label the node for ODF

ODF requires at least one node with the storage label:

```
oc label nodes --all cluster.ocs.openshift.io/openshift-storage=
```

### 3. Create the StorageCluster (MCG-only)

```
oc apply -k odf/mcg/
```

This creates a StorageCluster in `standalone` reconcile mode — only the
Multi-Cloud Gateway (NooBaa) is deployed. No Ceph is involved; the NooBaa
database PVC is provisioned directly from the `lvms-vg1` storage class.

Watch the NooBaa system come up:

```
oc get noobaa -n openshift-storage -w
```

Wait until the `Phase` shows `Ready`. This typically takes 3–5 minutes as it
creates the database PVC, deploys the core and endpoint pods, and initializes
the default backing store.

### 4. Tune NooBaa resources for SNO (recommended)

The default NooBaa database PVC is 50Gi. Apply the patch to size the DB PVC
to 20Gi (appropriate for the 140GB volume) and lower CPU/memory requests:

```
oc apply -f noobaa/noobaa-patch.yaml
```

> **Note:** Apply this promptly after the StorageCluster is created. If the
> NooBaa operator has already provisioned a 50Gi PVC, you will need to delete
> and recreate it — see [Troubleshooting](#troubleshooting).

## Verify

### Confirm NooBaa is healthy

```
oc get noobaa noobaa -n openshift-storage -o jsonpath='{.status.phase}'
```

Should print `Ready`.

### Confirm the backing PVC uses lvms-vg1

```
oc get pvc -n openshift-storage
```

You should see a `Bound` PVC with `lvms-vg1` as the storage class. With the
patch applied, the DB PVC should be 20Gi.

### Confirm the S3 endpoint is available

```
oc get noobaa noobaa -n openshift-storage \
  -o jsonpath='{.status.services.serviceS3.externalDNS[0]}'
```

### Test S3 access

```bash
export AWS_ACCESS_KEY_ID=$(oc get secret noobaa-admin -n openshift-storage \
  -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
export AWS_SECRET_ACCESS_KEY=$(oc get secret noobaa-admin -n openshift-storage \
  -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)
export AWS_ENDPOINT_URL=$(oc get noobaa noobaa -n openshift-storage \
  -o jsonpath='{.status.services.serviceS3.externalDNS[0]}')

aws s3 --endpoint-url "${AWS_ENDPOINT_URL}" ls
```

## Creating a bucket

Use an `ObjectBucketClaim` to provision a new S3 bucket:

```yaml
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  name: my-bucket
  namespace: my-app
spec:
  generateBucketName: my-bucket
  storageClassName: openshift-storage.noobaa.io
```

The claim creates a Secret and ConfigMap in the same namespace with the
bucket credentials and endpoint details your application can consume.

## Troubleshooting

- **NooBaa stuck in `Connecting`**: Check that the database PVC bound
  successfully — `oc get pvc -n openshift-storage`. If it's `Pending`, the
  LVMS volume group may be out of space or the `lvms-vg1` StorageClass may
  not exist.

- **DB PVC too large**: If the default 50Gi PVC was created before you
  applied the patch, delete the NooBaa system and recreate:

  ```
  oc delete storagecluster ocs-storagecluster -n openshift-storage
  oc delete pvc -l app=noobaa -n openshift-storage
  oc apply -k odf/mcg/
  oc apply -f noobaa/noobaa-patch.yaml
  ```

- **Operator CSV not appearing**: Confirm the catalog source is healthy —
  `oc get catalogsource -n openshift-marketplace`. On disconnected clusters,
  you need a mirrored catalog.

- **Pod scheduling issues on SNO**: ODF tolerates the control-plane taint by
  default. If you have additional taints, check that the NooBaa pods have
  matching tolerations.

## Resources

- https://docs.redhat.com/en/documentation/red_hat_openshift_data_foundation/4.17
- https://access.redhat.com/documentation/en-us/red_hat_openshift_data_foundation/4.17/html/deploying_openshift_data_foundation_using_bare_metal_infrastructure
- https://github.com/red-hat-storage/odf-operator
