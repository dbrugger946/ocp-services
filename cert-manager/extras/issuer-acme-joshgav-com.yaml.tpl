---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: acme-optimalpath-xyz
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: brugger.systems@gmail.com
    privateKeySecretRef:
      name: letsencrypt-issuer-keypair-optimalpath-xyz
    solvers:
    - dns01:
        route53:
          region: ${AWS_REGION}
          accessKeyID: ${AWS_ACCESS_KEY_ID}
          secretAccessKeySecretRef:
            name: route53-access-key-optimalpath-xyz
            key: AccessKeySecret
          hostedZoneID: ${ROUTE53_ZONE_ID}