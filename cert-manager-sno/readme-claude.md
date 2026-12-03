# cert-manager on SNO Homelab with Cloudflare DNS-01

This document captures the setup discussion for configuring cert-manager on a
single-node OpenShift (SNO) homelab using Cloudflare DNS-01 challenges with
Let's Encrypt.

## Environment

- **Domain:** `optimalpath.xyz` (registered in Cloudflare)
- **Cluster name:** `dev-1`
- **Apps wildcard:** `*.apps.dev-1.optimalpath.xyz`
- **Network:** Homelab behind a residential ISP router with a single public IP

## Why Cloudflare DNS-01?

The original cert-manager setup in this repo required a Cloudflare API token for
DNS-01 challenges. Several alternatives were considered:

| Approach | External Dependency | Wildcard Support | Notes |
|----------|-------------------|-----------------|-------|
| **DNS-01 via Cloudflare** | Cloudflare API token | Yes | Current approach — works fully behind NAT |
| DNS-01 via other provider | Route53, Google DNS, etc. | Yes | Same architecture, different solver |
| DNS-01 via RFC2136 | Self-hosted BIND/PowerDNS | Yes | No cloud dependency, but you run your own DNS |
| HTTP-01 | None | **No** | Cluster must be reachable on port 80 from internet |
| Self-signed / internal CA | None | Yes | Fully offline, but browsers won't trust certs without manual CA distribution |

**DNS-01 via Cloudflare was chosen** because it supports wildcard certs, works
behind NAT without inbound connectivity for cert issuance, and the domain is
already managed in Cloudflare.

## How It Works

```
┌─────────────────────────────────────────────────────────────┐
│  Internet                                                   │
│                                                             │
│   Let's Encrypt ◄──── ACME API calls (outbound from SNO)   │
│        │                                                    │
│        │  "Is there a TXT record at                         │
│        │   _acme-challenge.apps.dev-1.optimalpath.xyz?"     │
│        ▼                                                    │
│   Cloudflare DNS ◄── cert-manager creates TXT records       │
│    (optimalpath.xyz)    via Cloudflare API (outbound)        │
│                                                             │
│   *.apps.dev-1.optimalpath.xyz ──► Your router public IP    │
│                                                             │
└─────────────────────────┬───────────────────────────────────┘
                          │ port 443, 6443 forwarded
                          ▼
                 ┌─────────────────┐
                 │  Home Router    │
                 │  (NAT/firewall) │
                 └────────┬────────┘
                          │
                          ▼
                 ┌─────────────────┐
                 │  SNO Node       │
                 │  (dev-1)        │
                 │  cert-manager   │
                 │  runs here      │
                 └─────────────────┘
```

**Key insight:** Cert issuance requires zero inbound connectivity. cert-manager
makes outbound HTTPS calls to both Cloudflare (to set TXT records) and Let's
Encrypt (for the ACME protocol). The port forwarding is only needed so that you
(and anyone else) can reach the console and apps from outside your LAN.

## Cloudflare DNS Records

In Cloudflare's dashboard for `optimalpath.xyz`, create these DNS records
pointing to your router's public IP:

| Type | Name | Content | Proxy |
|------|------|---------|-------|
| A | `*.apps.dev-1` | `<your-public-IP>` | **DNS only** (grey cloud) |
| A | `api.dev-1` | `<your-public-IP>` | **DNS only** (grey cloud) |

**Important:** Set these to "DNS only" (not proxied). Cloudflare's proxy
terminates TLS and breaks OpenShift's routing and API server.

If your ISP IP changes, you'll need to update the A record. A cron job hitting
the Cloudflare API can automate that (dynamic DNS).

## Router Port Forwarding

Forward these ports from your router to the SNO node's LAN IP:

| Port | Protocol | Purpose |
|------|----------|---------|
| 443 | TCP | OpenShift router (apps, console) |
| 6443 | TCP | Kubernetes API server |
| 80 | TCP | Optional — HTTP redirect |

## Creating the Cloudflare API Token

The `api-token` in the Kubernetes Secret YAML is the **key name** (a label for
the field inside the Secret). The **value** is your actual Cloudflare API token.

### Steps to create the token

1. Go to https://dash.cloudflare.com/profile/api-tokens
2. Click **"Create Token"**
3. Find the **"Edit zone DNS"** template and click **"Use template"**
4. Configure it:
   - **Permissions** — should already be set to:
     - `Zone` : `DNS` : `Edit`
     - `Zone` : `Zone` : `Read`
   - **Zone Resources** — change from "All zones" to **"Specific zone"** →
     select **`optimalpath.xyz`**
5. Click **"Continue to summary"** → **"Create Token"**
6. Cloudflare shows you the token **once** — copy it immediately. It looks
   something like `v1.0-a1b2c3d4e5f6...` (a long random string).

### Creating the secret on the cluster

Use the imperative command (safer than editing the YAML file, since there's no
risk of accidentally committing the token to git):

```bash
oc create secret generic cloudflare-api-token \
  --from-literal=api-token=YOUR_ACTUAL_TOKEN_HERE \
  -n cert-manager
```

In that command, `api-token` is the key name (matching what the ClusterIssuer
references in `apiTokenSecretRef.key`), and everything after the `=` is your
real token from step 6.

## Install Steps

### 1. Install the operator

```bash
oc apply -f 00-operator-subscription.yaml
oc get csv -n cert-manager-operator -w
```

Wait until the CSV phase is `Succeeded`, then confirm the controller pods are
running:

```bash
oc get pods -n cert-manager
```

### 2. Create the Cloudflare token secret

```bash
oc create secret generic cloudflare-api-token \
  --from-literal=api-token=YOUR_ACTUAL_TOKEN_HERE \
  -n cert-manager
```

### 3. Create the issuers

Replace `YOUR_EMAIL_HERE` in `02-clusterissuers.yaml` with your email address
for Let's Encrypt expiry notifications, then:

```bash
oc apply -f 02-clusterissuers.yaml
```

### NOTE: Step 4 here is not needed really, and the file referenced has already been updated to work for Step 5
### 4. Request the cert — staging first

`03-wildcard-certificate.yaml` should start pointed at **staging**. Apply it and
watch the cert reach Ready:

```bash
oc apply -f 03-wildcard-certificate.yaml
oc get certificate apps-wildcard -n openshift-ingress -w
```

`READY=False` immediately after apply is normal — issuance typically takes 1-3
minutes. If it stalls:

```bash
oc describe certificate apps-wildcard -n openshift-ingress
oc describe challenge -n openshift-ingress
```

### 5. Flip to production

Once staging shows `READY=True`, edit `03-wildcard-certificate.yaml` and change
`issuerRef.name` from `letsencrypt-staging` to `letsencrypt-prod`, then
re-apply:

```bash
oc apply -f 03-wildcard-certificate.yaml
oc get certificate apps-wildcard -n openshift-ingress -w
```

### 6. Point the ingress controller at the secret

Only run this after confirming the cert is from production (not staging):

```bash
oc get secret letsencrypt-wildcard -n openshift-ingress \
  -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -issuer
```

If the issuer shows `O=Let's Encrypt` with no "(STAGING)", proceed:

```bash
oc patch ingresscontroller.operator default \
  --type=merge \
  --patch '{"spec":{"defaultCertificate":{"name":"letsencrypt-wildcard"}}}' \
  -n openshift-ingress-operator
```

### 7. Request the API server cert

```bash
oc apply -f 04-api-certificate.yaml
oc get certificate api-cert -n openshift-config -w
```

Wait for `READY=True`, then verify it's a production cert:

```bash
oc get secret letsencrypt-api -n openshift-config \
  -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -issuer
```

### 8. Patch the API server to use the cert

```bash
oc patch apiserver cluster --type=merge \
  --patch '{"spec":{"servingCerts":{"namedCertificates":[{"names":["api.dev-1.optimalpath.xyz"],"servingCertificate":{"name":"letsencrypt-api"}}]}}}'
```

Wait for the kube-apiserver to roll out:

```bash
oc get clusteroperators kube-apiserver -w
```

Once `PROGRESSING=False` and `AVAILABLE=True`, test with:

```bash
oc login https://api.dev-1.optimalpath.xyz:6443
```

No more `--insecure-skip-tls-verify` needed.

That's the last manual step. cert-manager renews both certs automatically from
here.

## Files Modified

| File | What changed |
|------|-------------|
| `01-cloudflare-secret.yaml` | Zone reference updated to `optimalpath.xyz` |
| `02-clusterissuers.yaml` | Email set to `YOUR_EMAIL_HERE` (replace before applying) |
| `03-wildcard-certificate.yaml` | Domain changed to `*.apps.dev-1.optimalpath.xyz` |
| `04-api-certificate.yaml` | API server cert for `api.dev-1.optimalpath.xyz` |
| `00-operator-subscription.yaml` | No changes needed |
