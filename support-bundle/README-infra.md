# Kubernetes Infrastructure Support Bundle Collection Script

This Bash script (`support-bundle-infra.sh`) is designed to collect logs specifically from a Kubernetes cluster. It gathers cluster information, Cluster API (CAPI) objects, and other relevant resources for troubleshooting and support purposes.

## Quick Start

To collect infrastructure support bundle, you can use either of these methods:

Using the official SpectroCloud software URL:
```bash
curl -sSL https://software.spectrocloud.com/scripts/support-bundle-infra.sh
bash support-bundle-infra.sh
```

Or using the GitHub repository URL:
```bash
curl -sSL https://raw.githubusercontent.com/spectrocloud/support-tools/main/support-bundle/support-bundle-infra.sh
bash support-bundle-infra.sh
```

## Prerequisites

* Run the script as a user with `kubectl` access to the Kubernetes cluster
* Required dependency:
  - `kubectl`: For interacting with Kubernetes clusters

## Usage

Basic usage:
```bash
./support-bundle-infra.sh
```

Advanced usage with additional collection options:
```bash
./support-bundle-infra.sh -n hello-universe,hello-world -r certificates.cert-manager.io -R clusterissuers.cert-manager.io 
```

## Available Flags

All flags are optional:

| Flag | Description | Example |
|------|-------------|---------|
| `-d` | Output directory for temporary storage and .tar.gz archive | `-d /var/tmp` |
| `-n` | Additional namespaces to collect logs from. | `-n hello-universe,hello-world` |
| `-r` | Additional namespace scoped resources to collect. | `-r certificates.cert-manager.io,clusterissuers.cert-manager.io` |
| `-R` | Additional cluster scoped resources to collect. | `-R clusterissuers.cert-manager.io,clusterissuers.cert-manager.io` |
| `-P` | Do not use `kubectl proxy`; every `kubectl` call connects to the API server directly. | `-P` |

## Environment Variables

* `KUBECONFIG`: Path to the Kubernetes configuration file

## kubectl proxy

The script makes several hundred `kubectl` calls. Each call is a new process that authenticates and
opens a new TLS connection to the API server. With exec-plugin authentication (`aws eks get-token`,
`aws-iam-authenticator`, `gke-gcloud-auth-plugin`, `kubelogin`) each call also runs the plugin.

By default the script starts one `kubectl proxy` for the run, so it authenticates once and keeps one
connection open. The `kubectl` calls go to the proxy over loopback with a temporary kubeconfig that
holds no credentials. The bundle contents are the same.

* The proxy listens on `127.0.0.1` only, on a free port, and stops when the script ends, including
  on Ctrl-C. It rejects `PUT`, `PATCH`, `DELETE` and `attach`. It is not read-only:
  `POST` (including `exec` and `kubectl auth can-i`, which the script needs) is allowed, and the
  proxy acts with your credentials.
* While the script runs, other users logged in to the same machine could reach the port. On a
  shared machine (a shared jump host, a multi-session VDI) use `-P`.
* If the proxy cannot start, or stops during the run, the script connects directly and says so.
  The proxy's output is in `kubectl-proxy.log` in the bundle.


## Output

The script creates a compressed tarball (`*.tar.gz`) containing all collected logs. The filename includes:
* Cluster name
* Timestamp of collection

Example: `spectro-cluster-2024-03-21_14_30_45.tar.gz`

The tar archive is saved in the current working directory by default. You can specify a different output directory using the `-d` flag when running the script.

## Collected Information

The script collects various types of information:

### Cluster Information
* Cluster API (CAPI) objects
* Cluster resources
* Cluster configuration
* Cluster status

### Kubernetes Resources
* Namespace information
* Resource states
* Custom resources
* Cluster-wide resources

### Infrastructure Components
* Infrastructure provider information
* Network configuration
* Storage configuration
* Security settings

## Collection Details

This document provides transparency about the output collected when running the support bundle script. The collection is designed to gather necessary troubleshooting information while respecting privacy and security concerns.

Where possible, output from the collection is sanitized. Before the archive is created, registry credentials (passwords, `auth` / identity tokens, `.dockerconfigjson` values and `user:password@` in URLs) and token/JWT/API-key/edge pairing fields (including `edgeHostToken`) are replaced with `REDACTED` in every collected text file. Helm release secret payloads (`data.release`) are decoded and their credential values are redacted before being re-encoded. If sanitization fails, the script does not create the archive. However, we recommend you check the log collection and remove or edit any sensitive data before sharing.

### Cluster-level Collection

Output that is collected from the cluster. Note that some information can only be collected when running with appropriate cluster access permissions.

#### Kubernetes Components
* Control plane components:
  * kube-apiserver configuration and logs
  * kube-scheduler logs
  * kube-controller-manager logs
  * etcd logs and configuration (if applicable)
* System directories:
  * Kubernetes manifests
  * SSL certificates
  * etcd data (if applicable)

#### Kubernetes Resources
* Cluster resources:
  * Nodes information
  * Pod status and logs
  * Services configuration
  * RBAC roles and bindings
  * Persistent volumes
  * Events
  * Ingress configurations
  * Deployments and other workloads
* Custom resources:
  * Cluster API objects
  * Palette-specific resources
  * Other custom resources in system namespaces

### Infrastructure Components
* Infrastructure provider information:
  * Cloud provider configuration
  * Infrastructure resources
  * Network configuration
  * Storage configuration
* Security settings:
  * Authentication configuration
  * Authorization policies
  * Network policies
  * Security contexts

### Management Cluster Information
* Palette management components:
  * Management cluster configuration
  * Cluster API resources
  * Infrastructure provider resources
  * Cluster provisioning status
* System resources:
  * Management cluster workloads
  * System services
  * Monitoring and logging components

### MongoDB Collection (Enterprise Clusters Only)

For Enterprise and PCG clusters, the script collects MongoDB replica set information:

* `rs-status.json`: Replica set status including member health, sync state, and election info
* `rs-conf.json`: Replica set configuration including member settings and priorities
* `replication-info.txt`: Oplog information and replication window
* `disk-usage.txt`: Actual `df -h /var/lib/mongodb` per mongo pod — the real on-disk size, which can differ from the requested PVC/PV size on thin-provisioned or fixed-disk-offering backends (e.g. CloudStack fixed offerings)
* `db-collection-sizes.txt`: Per-database and per-collection storage/data sizes (MB) and document counts — shows which collections are consuming disk

## Important Notes

* The script requires proper kubectl access to the cluster
* On Enterprise and PCG clusters, logs, resources and Helm release secrets are collected only
  from Spectro Cloud namespaces, not from customer namespaces. Use `-n` to add more namespaces.
* Collected information is focused on infrastructure and cluster-level resources
* The script is designed to be run from a management cluster or a system with cluster access
* All collected data is stored in a temporary directory before being archived
