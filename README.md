# 🔐 LEMARIT Certificate API – Order Certificates (Bash Example)

This repository contains a Bash example script that demonstrates how to use the LEMARIT Certificate API to:

- generate a private key and CSR with OpenSSL
- submit a certificate order
- store the returned `processId`
- check order status on later runs
- download the issued certificate chain
- rotate current and previous certificate files

The API interface used by this example is documented in the Swagger / OpenAPI documentation here:  
**https://certificate-api.ote.lemarit.cloud/openapi/**

---

## ✨ What this example does

On each run, the script:

1. Checks whether a local certificate already exists.
2. Verifies whether that certificate is still valid for more than 2 days.
3. If the certificate is missing or close to expiry the script ...
   - generates a new private key and CSR.
   - sends the CSR to the Certificate API.
   - stores the returned `processId`.
4. If a `processId` is already stored the script checks the order status.
5. When ready the script ...
   - downloads the issued certificate chain.
   - rotates files so the latest key / CSR / certificate chain become the active files.

This makes the script suitable for cron-based / periodic execution.

---

## 🧪 Test environment notice

This example interacts with **LEMARIT's OTE / integration test environment**.

Certificates issued using this environment are intended for **integration and testing purposes only**. Please note:

- They are **DigiCert test certificates**.
- They are valid for **a maximum of 3 days**.
- They are **not published to Certificate Transparency logs**.
- Because of that, **modern browsers will reject them**.
- They are **not paid production certificates**.

Use this environment only for technical integration testing and workflow validation.

### 🤝 Fair use

Please use this system responsibly and only for genuine integration or test scenarios.

Excessive or abusive use of the test environment may force us to restrict or shut it down for everyone. We want to keep it available as a practical developer sandbox, so please apply fair use.

---

## 🧰 Requirements

The script requires:

- Bash
- `curl`
- `jq`
- `openssl`

---

## 📁 Files managed by the script

Given a certificate basename like `example`, the script manages these files:

- `example.key` — current private key
- `example.csr` — current certificate signing request
- `example.pem` — current certificate chain
- `example.key.old` — previous private key
- `example.csr.old` — previous CSR
- `example.pem.old` — previous certificate chain
- `example.process_id.new` — stored Certificate API process ID for pending issuance

---

## ⚙️ Configuration

The script reads its configuration from a Bash config file.  
By default it looks for:

```bash
./csr.conf
````

You can also pass a config file path as the first argument:

```bash
./certificate-renew.sh /path/to/example-certificate.conf
```

---

## 📝 Example configuration

Create a file named `example-certificate.conf`:

```bash
# ============================================================
# Certificate identity
# ============================================================

COUNTRY="DE"
STATE="Berlin"
LOCALITY="Berlin"
ORGANIZATION="Example GmbH"
ORG_UNIT="IT"
EMAIL="admin@example.com"

# ============================================================
# Domain names
# ============================================================

COMMON_NAME="api.example.com"

SAN_DNS=(
  "api.example.com"
  "www.example.com"
)

# ============================================================
# API access
# ============================================================

API_KEY="your-api-key-here"

# ============================================================
# File and folder names / paths
# ============================================================

CERT_BASENAME="example"

# Optional
# CERT_DIR="/etc/example/certs"
```

---

## 🚀 Usage

Make the script executable:

```bash
chmod +x certificate-renew.sh
```

Run it:

```bash
./certificate-renew.sh
```

Or with an explicit config file:

```bash
./certificate-renew.sh ./example-certificate.conf
```

---

## 🔄 How the renewal flow works

### First run

If no usable certificate is present, the script will:

* generate a new EC private key
* generate a CSR
* submit the CSR to the API
* store the returned `processId`
* wait briefly and check whether the certificate is already issued

If the certificate is already available, it is downloaded immediately.

If issuance is still pending, the script exits successfully and keeps the stored `processId` for the next run.

### Later runs

If a `processId` is already stored, the script will:

* call the details endpoint
* check whether the process is `PENDING`, `FINISHED`, or `FAILED`

Behavior by status:

* `FINISHED` → download certificate chain and rotate files
* `PENDING` → do nothing and exit successfully
* `FAILED` → delete stored `processId`, so the next run can start over
* `404` from the status endpoint → delete stored `processId`, so the next run can start over

The endpoint structure for ordering, checking status, and downloading certificates is exposed via the Swagger/OpenAPI UI. ([certificate-api.ote.lemarit.cloud][1])

---

## ⏳ Certificate validity behavior

The script checks whether the current certificate is still valid for more than 2 days.

* If yes: it exits without doing anything.
* If not: it starts or resumes renewal.

The threshold is currently fixed in the script to 2 days.

---

## 🔐 Key algorithm used in this example

The example uses:

* EC private key
* curve: `secp384r1`
* hash: `sha256`

These are configured in the generated OpenSSL request configuration and in the `openssl req` command inside the script.

---

## 🛡️ Security notes

This example includes a few practical safeguards:

* `set -euo pipefail` for strict error handling
* `umask 077` so newly created private keys are not world-readable
* temporary files are cleaned up automatically via `trap`
* downloaded certificates are validated with OpenSSL before rotation

---

## ⚠️ Important note about the config file

The configuration file is loaded using:

```bash
source "$CONFIG_FILE"
```

This means the file is executed as Bash code.

Only use trusted configuration files.

For a production integration, you may prefer a different configuration format or environment-variable based setup, depending on your operational requirements.

---

## 📚 API documentation

Swagger / OpenAPI documentation:
**[https://certificate-api.ote.lemarit.cloud/openapi/](https://certificate-api.ote.lemarit.cloud/openapi/)**

This example uses the following API endpoints:

* `POST /v1/order`
* `GET /v1/details/{processId}`
* `GET /v1/certificate/{processId}`

These operations are documented in the published API documentation.

---

## 💬 Example output

When nothing needs to be done:

```text
INFO: certificate /path/to/example.pem is still valid for more than 2 days
INFO: nothing to do
```

When a new certificate is ordered:

```text
INFO: certificate /path/to/example.pem expires within 2 days
INFO: generating new key and CSR
INFO: ordering new certificate
INFO: stored processId: 12345678-aaaa-bbbb-cccc-1234567890ab
INFO: waiting 20 seconds and checking process status
INFO: process status: PENDING
INFO: certificate process still pending
```

When a certificate becomes available:

```text
INFO: certificate expires within 7 days and stored processId exists: 12345678-aaaa-bbbb-cccc-1234567890ab
INFO: process status: FINISHED
INFO: downloaded new certificate chain to: /path/to/example.pem.new
INFO: rotating certificate files
INFO: rotation complete
INFO: current key: /path/to/example.key
INFO: current csr: /path/to/example.csr
INFO: current crt: /path/to/example.pem
```

---

## 🕒 Running from cron

This script is intended to work well as a scheduled task. For example:

```cron
0 * * * * /path/to/certificate-renew.sh /path/to/some-certificate.conf >> /var/log/certificate-renew.log 2>&1
5 * * * * /path/to/certificate-renew.sh /path/to/another-certificate.conf >> /var/log/certificate-renew.log 2>&1
```

This checks each certificate once per hour and renews it only when required.

---

## ✅ Exit behavior

The script exits with a non-zero status when:

* A required dependency is missing.
* Configuration is incomplete.
* An API request fails unexpectedly.
* The API returns an unexpected response.
* Certificate chain download returns invalid PEM data.

It exits with status `0` when:

* The current certificate is still sufficiently valid.
* An order was created successfully.
* Issuance is still pending.
* A finished certificate was downloaded and rotated successfully.


[1]: https://certificate-api.ote.lemarit.cloud/openapi/ "Swagger UI"
