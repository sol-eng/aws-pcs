# AWS PCS HPC Environment

An AWS Parallel Computing Service (PCS) cluster with Posit Workbench, Amazon DCV remote desktop, shared EFS storage, and a PostgreSQL database, deployed via CloudFormation.

## Architecture

```
                                 +---------------------------+
                                 |      AWS PCS Cluster      |
                                 |   (Managed Slurm 25.11)   |
                                 +-------------+-------------+
                                               |
        +--------------------------------------+--------------------------------------+
        |                                      |                                      |
+-------+---------------+      +---------------+---------------+      +---------------+---------------+
| Login Node Group (2x) |      | Compute Node Group (0-10x)    |      | GPU Node Group (0-2x)         |
|     t3.large          |      |     m7a.xlarge                |      |     g4dn.xlarge (1x T4)       |
| - Posit Workbench     |      | - queue "compute" (default)   |      | - queue "gpu"                 |
|   :8787               |      | - R 4.6.0                     |      | - R 4.6.0, CUDA + OpenCL      |
| - Amazon DCV :8443    |      | - Squashfs session mount      |      | - Squashfs session mount      |
| - R 4.6.0, XFCE       |      | - Dynamic (scales to 0)       |      | - Dynamic (scales to 0)       |
| - Test users          |      | - Test users (posit001-005)   |      | - Test users (posit001-005)   |
|   (posit001-005)      |      |                               |      |                               |
+-------+---------------+      +---------------+---------------+      +---------------+---------------+
        |                                      |                                      |
        +--------------------------------------+--------------------------------------+
                                               |
                              +----------------+----------------+
                              |          Shared EFS             |
                              |   /home  (user directories)     |
                              |   /opt/shared (shared software, |
                              |    squashfs, config, scripts)   |
                              +---------------------------------+

    +------------------+          +------------------+          +------------------+
    |   NLB (optional) |          |   RDS PostgreSQL |          |  S3 Config       |
    |   :22  TCP->22   |          |   db.t4g.micro   |          |  Bucket          |
    |   :443 TLS->8787 |          |   Port 5432      |          |  (PWB configs +  |
    |   :8443 TCP->8443|          |   Encrypted      |          |   scripts/)      |
    |   Source IP      |          |   pwb + pwb_audit|          +------------------+
    |    stickiness    |          |                  |
    |   Internal       |          |                  |          +------------------+
    +------------------+          +------------------+          |  Lambda + EB     |
                                                                |  (NLB target     |
                                                                |   registration)  |
                                                                +------------------+
```

## CloudFormation Stacks

Deployed in this order:

| # | Stack | Template | Description |
|---|-------|----------|-------------|
| 1 | `<name>-rds` | `rds.yaml` | RDS PostgreSQL instance with empty SG (ingress added by PCS stack) |
| 2 | `<name>` | `pcs-cluster.yaml` | Core infrastructure: VPC/SG (optional), EFS, IAM, PCS cluster, login, compute, GPU & EFA node groups, queues, NLB + Lambda target registration (optional), RDS SG ingress |

## Prerequisites

- AWS CLI configured with credentials
- An existing VPC with 2 subnets in different AZs
- S3 bucket with Posit Workbench config files. Effectively required: `run.sh` uploads `scripts/` to it and login nodes fetch their helper scripts from it at boot
- ACM certificate (optional, for NLB with TLS)
- Permission to create a staging S3 bucket for `pcs-cluster.yaml` (it exceeds the 51,200-byte inline template limit), or an existing one in the target region via `CFN_BUCKET`
- Posit Workbench license key

## Deployment

```bash
# Put the variables below in .env (gitignored, loaded by run.sh), then:
./run.sh
```

### Environment Variables

| Variable | Required | Description |
|----------|----------|-------------|
| `VPC_ID` | Yes | Existing VPC ID |
| `SUBNET_ID1` | Yes | Subnet in AZ 1 (must be in same VPC) |
| `SUBNET_ID2` | Yes | Subnet in AZ 2 (must be in same VPC) |
| `DB_PASSWORD` | Yes | RDS master password (min 8 chars) |
| `PWB_LICENSE` | Yes | Posit Workbench license key |
| `PWB_VERSION` | Yes | Full PWB version (e.g. `2026.05.1-225.pro10`) |
| `PWB_VERSION_SHORT` | Yes | Short PWB version (e.g. `2026.05.1`) |
| `COMPUTE_SESSION_VERSION` | No | Version of the `rsw-session-multi-<version>.sqsh` image that compute/GPU nodes mount (default: `PWB_VERSION`). Lets you move compute nodes to a new image without changing the login nodes |
| `AWS_REGION` | No | Defaults to `us-east-1`. PCS available in: us-east-1, us-east-2, us-west-2, eu-central-1, eu-west-1, ap-northeast-1 |
| `STACK_NAME` | No | Defaults to `hpc-cluster`. Used as prefix for all stack and resource names |
| `SECURITY_GROUP_ID` | No | Existing SG (created if omitted, must allow all traffic to and from itself, i.e. self-ingress and self-egress; EFA needs both) |
| `CERTIFICATE_ARN` | No | ACM cert ARN to enable NLB with TLS termination |
| `CONFIG_BUCKET` | Yes (in practice) | S3 bucket holding the Posit Workbench config files. `run.sh` also uploads `scripts/` to `s3://$CONFIG_BUCKET/pcs-scripts/<cluster-name>/`, which login nodes fetch at boot. Without it the squashfs build fails and the Slurm CLI filter is not enabled |
| `CONFIG_PREFIX` | No | S3 key prefix for configs (`run.sh` sets `config/rstudio`; the template's own default is `rstudio/config`) |
| `MAX_GPU_NODES` | No | Max GPU nodes in the `gpu` queue (default 2) |
| `MAX_EFA_NODES` | No | Max EFA nodes in the `efa` queue (default 4) |
| `MAX_EFA_LIGHT_NODES` | No | Max EFA nodes in the `efa-light` queue (default 4) |
| `CFN_BUCKET` | No | S3 bucket **in `AWS_REGION`** used to stage `pcs-cluster.yaml`. Defaults to `cfn-templates-<account>-<region>`, created if missing. `CONFIG_BUCKET` can't be reused unless it is in the same region |

## Stack Details

### rds.yaml

PostgreSQL 18.4 on `db.t4g.micro`. Storage encrypted, single-AZ, not publicly accessible. Deploys with an empty security group — the PCS stack adds the ingress rule allowing access from PCS nodes on port 5432. The first login node creates the `pwb_audit` database at boot.

Instance identifier: `<rds-stack-name>-postgres`, i.e. `<name>-rds-postgres` (e.g., `michael99-rds-postgres`).

### pcs-cluster.yaml

**Networking** (conditional): VPC, subnet, internet gateway, route table, security group with self-referencing ingress rule.

**RDS access**: Adds `AWS::EC2::SecurityGroupIngress` on the RDS SG allowing port 5432 from PCS nodes.

**NLB health checks**: Adds ingress rules from VPC CIDR on ports 22, 8787, and 8443 (conditional on NLB creation).

**EFS**: Single encrypted filesystem with elastic throughput. Two subdirectories mounted on all nodes:
- `/home` - user home directories
- `/opt/shared` - shared software, config, squashfs images

**IAM**: Node role with `pcs:RegisterComputeNodeGroupInstance`, EC2 permissions (including `DescribeInstances`, used by the prune timer), `elasticloadbalancing:DescribeLoadBalancers`, SSM managed policy, and S3 read access to the config bucket. Instance profile path `/aws-pcs/`.

**PCS Cluster**: Managed Slurm 25.11 controller (SMALL size: 32 nodes max, 256 jobs max). Slurm settings:
- `SelectTypeParameters=CR_CPU_Memory` (CPUs and memory are consumable) and `DefMemPerCPU=3700`
- Accounting in `STANDARD` mode (PCS-managed DB, retention via `AccountingPurgeDays`, default 90)
- `CliFilterPlugins=cli_filter/lua` with `scripts/cli_filter.lua` (only when `ConfigBucket` is set): jobs requesting GPUs (`--gres=gpu…`, `--gpus*`, `--tres-per-task`) are routed to the `gpu` partition automatically
- Queues: `compute` (default partition), `gpu` and `efa`

**Login Nodes** (2x static, t3.large):
- Posit Workbench on port 8787
- Amazon DCV (XFCE desktop) on port 8443
- Helper scripts (`scripts/`) are fetched from S3 at boot (PCS rejects user data of 13384 bytes or more, so logic lives there rather than inline)
- All nodes build and enable the [cc-tmpfs_mounts](https://github.com/ComputeCanada/spank-cc-tmpfs_mounts) SPANK plugin (`scripts/install-spank-tmpfs-mounts`, pinned commit): each job gets a private `/tmp`, `/dev/shm` and `/var/tmp`, removed when the job ends; `$SLURM_TMPDIR` points to `/localscratch/<user>.<jobid>.<restart>`
- All nodes copy `cli_filter.lua` from S3 to `/opt/shared/slurm/` (atomically, since every `sbatch`/`srun` fails if it is missing)
- The squashfs image is built by `scripts/build-session-squashfs` in a background systemd unit (`pwb-build-squashfs`, log `/var/log/pcs-squashfs-build.log`), started early in boot, with a lock on EFS so only one node builds. It streams the multi-platform session tarball and runs `pwb-platform-shims` to add `bin/<name>` dispatch wrappers
- First node syncs S3 config to EFS, generates crypto keys and creates the `pwb_audit` DB
- All nodes re-copy config from S3 to EFS at every boot, then to `/etc/rstudio/`, and generate `database.conf` (with `pool-size=8`) and `audit-database.conf`
- Systemd drop-ins on `rstudio-launcher` and `rstudio-server`: the launcher sources the Slurm environment, both restart automatically (PCS configures Slurm only after UserData finishes), and both wait for the squashfs image before starting, so Workbench stays unhealthy on the NLB until the image exists
- PWB license activation and service start
- `pwb-prune-nodes.timer` (2 minutes after boot, then every 10) removes Workbench nodes of replaced login nodes from the shared database
- Test users posit001–posit005 provisioned

**Compute Nodes** (0-10x dynamic, m7a.xlarge): Scale with Slurm job demand. PCS disables SMT, so each node has 4 Slurm CPUs; `RealMemory=14800`. Mount squashfs session components from EFS, waiting for the image to be built by a login node first. R and test users provisioned.

**GPU Nodes** (0-`MaxGpuNodes` dynamic, g4dn.xlarge, default max 2): Same bootstrap as compute nodes, in the `gpu` queue (node group `gpu-nodes-g4dn`, log `/var/log/pcs-gpu-init.log`). One NVIDIA T4 each, 2 Slurm CPUs, `RealMemory=14800`. The NVIDIA driver and CUDA come from the base AMI; the bootstrap adds the OpenCL ICD loader and `clinfo` and puts CUDA on `PATH`. Request a GPU with `--gres=gpu:1`; the CLI filter picks the `gpu` partition. Workbench exposes it through `enable-gpus=1` and a `[gpu]` resource profile.

**EFA Nodes** (0-`MaxEfaNodes` dynamic, c6i.32xlarge, default max 4): Same bootstrap as compute nodes, in the `efa` queue (node group `efa-nodes-c6i`, log `/var/log/pcs-efa-init.log`). 64 Slurm CPUs (SMT disabled), `RealMemory=245000`. The nodes have an EFA network interface (`InterfaceType: efa`) and sit in a cluster placement group, so the node group uses a single subnet (`SUBNET_ID1`'s AZ only). `scripts/install-efa` (fetched from S3) checks that the base AMI's EFA driver and libfabric work and runs the EFA installer if not. Submit with `-p efa`; check with `fi_info -p efa` and `srun -p efa bash -c 'ulimit -l'` (expect `unlimited`). Only MPI-style jobs benefit: ordinary R sessions and `clustermq`/`batchtools` jobs don't use EFA. c6i.32xlarge is 128 vCPUs per node, so check the on-demand vCPU quota for the C family.

**EFA-light Nodes** (0-`MaxEfaLightNodes` dynamic, c5n.9xlarge, default max 4): A smaller, cheaper EFA queue, `efa-light` (node group `efa-nodes-c5n`). Identical to the `efa` nodes otherwise (own launch template and cluster placement group, single subnet, `scripts/install-efa`), but 18 Slurm CPUs (SMT disabled), 96 GiB, `RealMemory=92000`. Submit with `-p efa-light`. c5n.9xlarge is 36 vCPUs per node, counted against the same C-family on-demand vCPU quota as `efa`.

**NLB** (conditional on `CertificateArn`): Internal Network Load Balancer with TCP:22 passthrough, TLS:443 terminating to port 8787, and TCP:8443 passthrough for DCV. Source IP stickiness on all target groups ensures users always reach the same login node (required for DCV sessions which are node-local). HTTP health check on port 8787 expects a 302.

**Lambda target registration** (conditional on `CertificateArn`): Python 3.12 Lambda triggered by EC2 instance state-change events (running/stopped/terminated). Discovers login nodes by PCS tags and syncs their IPs with NLB target groups (SSH:22, HTTPS:8787, DCV:8443). Also runs once at deploy time via a CloudFormation Custom Resource.

### DCV Sessions

Each test user gets a pre-provisioned virtual DCV session named after their username. Users connect to `https://<NLB-DNS>:8443/#<username>` (e.g., `#posit001`). Sessions are node-local, so source IP stickiness on the NLB ensures users always reach the node hosting their session.

## Configuration

Posit Workbench config files are managed via S3:

1. Upload config files to `s3://<CONFIG_BUCKET>/<CONFIG_PREFIX>/`
2. First login node syncs them to `/opt/shared/rstudio/config/` on EFS
3. First login node also generates `secure-cookie-key` and `launcher.pem`/`launcher.pub`
4. Every login node re-copies S3 to EFS at boot (never deleting the generated keys), then copies EFS to `/etc/rstudio/`
5. `database.conf` and `audit-database.conf` are generated dynamically from RDS parameters
6. `launcher-sessions-callback-address` in `rserver.conf` is rewritten to the NLB DNS name when an NLB exists

Config changes reach replaced login nodes automatically. Running nodes are not refreshed: update the S3 files, then replace the nodes or re-run the copy by hand.

Helper scripts are separate: `run.sh` uploads `scripts/` to `s3://<CONFIG_BUCKET>/pcs-scripts/<cluster-name>/` on every deploy, and login nodes download them at boot.

## Test Users

Five test users are provisioned on all nodes (login, compute, GPU and EFA):

| User | UID | Password |
|------|-----|----------|
| posit001 | 2001 | rstudio |
| posit002 | 2002 | rstudio |
| posit003 | 2003 | rstudio |
| posit004 | 2004 | rstudio |
| posit005 | 2005 | rstudio |

## Teardown

Delete stacks in reverse order:

```bash
aws cloudformation delete-stack --stack-name <name> --region <region>
# Wait for above to complete, then:
aws cloudformation delete-stack --stack-name <name>-rds --region <region>
```

## Tags

All EC2 instances are tagged with:
- `rs:project` = solutions
- `rs:environment` = development
- `rs:owner` = michael.mayer@posit.co
