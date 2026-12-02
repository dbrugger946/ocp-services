apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: optimalpath-xyz
  namespace: openshift-ingress
spec:
  commonName: '*.optimalpath.xyz'
  dnsNames:
    - '*.optimalpath.xyz'
  secretName: optimalpath-xyz-keypair
  issuerRef:
    name: acme-optimalpath-xyz
    kind: ClusterIssuer
    group: cert-manager.io
  subject:
    organizationalUnits:
      - 'kubernetes'
  usages:
    - server auth
    - client auth
    - digital signature
    - key encipherment
    - signing
