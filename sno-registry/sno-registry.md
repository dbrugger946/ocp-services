On Single-Node OpenShift (SNO), the internal image registry is disabled (Removed) by default and must be manually provisioned with storage.
Because SNO uses local block storage (such as LVMS lvms-vg1 or Local Storage Operator) which only supports ReadWriteOnce (RWO) access, you must also configure the registry to use a Recreate rollout strategy with a single replica so pods do not deadlock during updates.

Step 1: Verify Current Registry State

Check that the registry operator is currently set to Removed:  
`oc get configs.imageregistry.operator.openshift.io/cluster -o jsonpath='{.spec.managementState}'{"\n"}`  


Step 2: Create a PersistentVolumeClaim (PVC)

Create a PVC in the openshift-image-registry namespace using your local storage class (adjust storageClassName and size based on your available disk capacity):  
```
cat <<EOF | oc apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: image-registry-storage
  namespace: openshift-image-registry
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 100Gi
  storageClassName: lvms-vg1
EOF
```

(Note: If you are using a different storage class—like odf-lvm-vg1 or an S3 bucket via NooBaa/MCG—update the spec accordingly. For quick, non-persistent testing without a PVC, you can skip this step and use emptyDir instead.)  


Step 3: Enable and Configure the Image Registry

Patch the Image Registry Operator configuration to set managementState to Managed, bind the PVC, enforce a single replica with the Recreate strategy, and optionally expose the external route:  

```
oc patch configs.imageregistry.operator.openshift.io/cluster --type=merge -p '{
  "spec": {
    "managementState": "Managed",
    "replicas": 1,
    "rolloutStrategy": "Recreate",
    "defaultRoute": true,
    "storage": {
      "pvc": {
        "claim": "image-registry-storage"
      }
    }
  }
}'
```


Step 4: Verify the Deployment

Watch the registry pod come online and verify the cluster operator reports Available=True:  
```
oc get pods -n openshift-image-registry
oc get co image-registry
```  

You can retrieve the external route hostname to log in from outside the cluster with podman or skopeo:  
```
oc get route default-route -n openshift-image-registry -o jsonpath='{.spec.host}{"\n"}'
```  

