# Architecture Document

Detailed architecture of the AWS PCS HPC environment including all CloudFormation stacks, network connections, security groups, and interdependencies.

## System Diagram

```
┌──────────────────────────────────────────────────────────────────────────────────────────────────────┐
│                                         VPC (existing or created)                                     │
│                                         CIDR: e.g. 10.0.0.0/16                                       │
│                                                                                                      │
│  ┌─────────────────────────────────────────────┐  ┌─────────────────────────────────────────────┐   │
│  │            Subnet 1 (AZ-a)                  │  │            Subnet 2 (AZ-b)                  │   │
│  │                                             │  │                                             │   │
│  │  ┌───────────────────────────────────────┐  │  │                                             │   │
│  │  │   PCS Cluster (Managed Slurm 25.11)   │  │  │                                             │   │
│  │  │   Size: SMALL (32 nodes / 256 jobs)   │  │  │                                             │   │
│  │  │   AWS-managed head node (no access)   │  │  │                                             │   │
│  │  └───────────────────────────────────────┘  │  │                                             │   │
│  │                                             │  │                                             │   │
│  │  ┌─────────────────────┐                    │  │                    ┌─────────────────────┐  │   │
│  │  │   Login Node 1      │                    │  │                    │   Login Node 2      │  │   │
│  │  │   t3.large          │                    │  │                    │   t3.large          │  │   │
│  │  │   :8787 (PWB)       │                    │  │                    │   :8787 (PWB)       │  │   │
│  │  │   :8443 (DCV)       │                    │  │                    │   :8443 (DCV)       │  │   │
│  │  │   :22   (SSH)       │                    │  │                    │   :22   (SSH)       │  │   │
│  │  └─────────────────────┘                    │  │                    └─────────────────────┘  │   │
│  │                                             │  │                                             │   │
│  │  ┌─────────────────────┐                    │  │                    ┌─────────────────────┐  │   │
│  │  │  Compute Nodes      │                    │  │                    │  Compute Nodes      │  │   │
│  │  │  (0-10x dynamic)    │                    │  │                    │  (0-10x dynamic)    │  │   │
│  │  │  m7a.xlarge         │                    │  │                    │  m7a.xlarge         │  │   │
│  │  └─────────────────────┘                    │  │                    └─────────────────────┘  │   │
│  │                                             │  │                                             │   │
│  │  ┌───────────────────────────────────────┐  │  │  ┌───────────────────────────────────────┐  │   │
│  │  │  NLB ENI                              │  │  │  │  NLB ENI                              │  │   │
│  │  │  (internal, conditional)              │  │  │  │  (internal, conditional)              │  │   │
│  │  │  Listener :22   → TG :22   (TCP)     │  │  │  │  Shared DNS across both AZs          │  │   │
│  │  │  Listener :443  → TG :8787 (TLS)     │  │  │  │                                       │  │   │
│  │  │  Listener :8443 → TG :8443 (TCP)     │  │  │  │                                       │  │   │
│  │  └───────────────────────────────────────┘  │  │  └───────────────────────────────────────┘  │   │
│  │                                             │  │                                             │   │
│  │  ┌───────────────────────────────────────┐  │  │  ┌───────────────────────────────────────┐  │   │
│  │  │  EFS Mount Target 1                   │  │  │  │  EFS Mount Target 2                   │  │   │
│  │  └───────────────────────────────────────┘  │  │  └───────────────────────────────────────┘  │   │
│  │                                             │  │                                             │   │
│  │  ┌───────────────────────────────────────┐  │  │  ┌───────────────────────────────────────┐  │   │
│  │  │  RDS (DB Subnet Group spans both AZs) │  │  │  │  RDS (single-AZ, but subnet group    │  │   │
│  │  │  Primary may be placed here           │  │  │  │  enables failover to either subnet)   │  │   │
│  │  └───────────────────────────────────────┘  │  │  └───────────────────────────────────────┘  │   │
│  └─────────────────────────────────────────────┘  └─────────────────────────────────────────────┘   │
│                                                                                                      │
│  ┌────────────────────────────────────────────────────────────────────────────────────────────┐      │
│  │                            EFS Filesystem (encrypted, elastic)                             │      │
│  │                    :/home → mounted at /home on all nodes (both AZs)                       │      │
│  │                    :/opt-shared → mounted at /opt/shared on all nodes (both AZs)           │      │
│  └────────────────────────────────────────────────────────────────────────────────────────────┘      │
│                                                                                                      │
└──────────────────────────────────────────────────────────────────────────────────────────────────────┘

GPU nodes (0-`MaxGpuNodes`, default 2, g4dn.xlarge, queue `gpu`) are launched into the same two subnets as compute nodes and are not drawn above. EFA nodes (0-`MaxEfaNodes`, default 4, c6i.32xlarge, queue `efa`) are launched into the first subnet only (cluster placement group + EFA) and are not drawn either.

External Services (conditional on CertificateArn — deployed within pcs-cluster.yaml):
┌──────────────────┐   ┌──────────────────┐   ┌──────────────────────────────────────────┐
│  S3 Config       │   │  EventBridge     │   │  Lambda (pcs-nlb-register-<cluster-id>)  │
│  Bucket          │   │  EC2 state-change│──▶│  Syncs login node IPs → NLB TGs          │
│  (PWB configs)   │   │  running/stopped │   │  Also runs via Custom Resource at deploy │
└──────────────────┘   │  terminated      │   └──────────────────────────────────────────┘
                       └──────────────────┘
```

## CloudFormation Stack Details

### Stack 1: `<name>-rds` (rds.yaml)

Deploys first. Creates the database with an empty security group — no ingress rules at creation time.

#### Resources

| Resource | Type | Description |
|----------|------|-------------|
| `RdsSecurityGroup` | `AWS::EC2::SecurityGroup` | Empty SG (ingress added by PCS stack) |
| `DBSubnetGroup` | `AWS::RDS::DBSubnetGroup` | Both subnets for HA placement |
| `RdsInstance` | `AWS::RDS::DBInstance` | PostgreSQL 18.4, db.t4g.micro, gp3, encrypted |

#### Outputs (consumed by PCS stack)

| Output | Usage |
|--------|-------|
| `RdsEndpoint` | Passed to login node UserData for `database.conf` |
| `RdsSecurityGroupId` | PCS stack adds port 5432 ingress from PCS SG |
| `RdsPort` | Reference (always 5432) |

#### Parameters

| Parameter | Source |
|-----------|--------|
| `VpcId` | `$VPC_ID` env var |
| `SubnetId1`, `SubnetId2` | `$SUBNET_ID1`, `$SUBNET_ID2` env vars |
| `DBMasterPassword` | `$DB_PASSWORD` env var |

---

### Stack 2: `<name>` (pcs-cluster.yaml)

Core stack. Creates all compute infrastructure and optionally adds NLB + RDS connectivity.

#### Conditions

| Condition | Trigger | Effect |
|-----------|---------|--------|
| `CreateVpc` | `ExistingVpcId` is empty | Creates VPC, IGW, route table |
| `CreateSubnet` | `ExistingSubnetId1` is empty | Creates subnet in AZ 1 |
| `CreateSecurityGroup` | `ExistingSecurityGroupId` is empty | Creates PCS security group |
| `CreateNlb` | `CertificateArn` is set | Creates NLB, target groups, listeners, health check ingress, Lambda target registration |
| `HasRds` | `RdsSecurityGroupId` is set | Creates port 5432 ingress on RDS SG |
| `HasConfigBucket` | `ConfigBucket` is set | Enables the Slurm CLI filter cluster settings |

#### Resources

| Resource | Type | Condition | Description |
|----------|------|-----------|-------------|
| `Vpc` | `AWS::EC2::VPC` | CreateVpc | VPC with DNS support |
| `Subnet` | `AWS::EC2::Subnet` | CreateSubnet | Public subnet in AZ 1 |
| `InternetGateway` | `AWS::EC2::InternetGateway` | CreateVpc | Internet access |
| `GatewayAttachment` | `AWS::EC2::VPCGatewayAttachment` | CreateVpc | IGW→VPC |
| `RouteTable` | `AWS::EC2::RouteTable` | CreateVpc | Route table |
| `DefaultRoute` | `AWS::EC2::Route` | CreateVpc | 0.0.0.0/0 → IGW |
| `SubnetRouteTableAssociation` | `AWS::EC2::SubnetRouteTableAssociation` | CreateSubnet | Subnet→RT |
| `ClusterSecurityGroup` | `AWS::EC2::SecurityGroup` | CreateSecurityGroup | PCS node SG |
| `SecurityGroupSelfIngress` | `AWS::EC2::SecurityGroupIngress` | — | All traffic within SG |
| `SecurityGroupSelfEgress` | `AWS::EC2::SecurityGroupEgress` | — | All traffic from the SG to itself (required by EFA; `0.0.0.0/0` egress is not enough) |
| `NlbSshIngress` | `AWS::EC2::SecurityGroupIngress` | CreateNlb | VPC CIDR → :22 |
| `NlbHttpsIngress` | `AWS::EC2::SecurityGroupIngress` | CreateNlb | VPC CIDR → :8787 |
| `NlbDcvIngress` | `AWS::EC2::SecurityGroupIngress` | CreateNlb | VPC CIDR → :8443 |
| `RdsIngress` | `AWS::EC2::SecurityGroupIngress` | HasRds | PCS SG → RDS SG :5432 |
| `EfsSecurityGroup` | `AWS::EC2::SecurityGroup` | — | NFS from PCS SG |
| `SharedFileSystem` | `AWS::EFS::FileSystem` | — | Encrypted, elastic throughput |
| `EfsMountTarget1` | `AWS::EFS::MountTarget` | — | Subnet 1 |
| `EfsMountTarget2` | `AWS::EFS::MountTarget` | — | Subnet 2 |
| `HomeAccessPoint` | `AWS::EFS::AccessPoint` | — | /home (UID 0, 0755) |
| `OptAccessPoint` | `AWS::EFS::AccessPoint` | — | /opt-shared (UID 0, 0755) |
| `PcsNodeRole` | `AWS::IAM::Role` | — | EC2 + PCS + S3 permissions |
| `PcsInstanceProfile` | `AWS::IAM::InstanceProfile` | — | Path: /aws-pcs/ |
| `LoginLaunchTemplate` | `AWS::EC2::LaunchTemplate` | — | t3.large, UserData |
| `ComputeLaunchTemplate` | `AWS::EC2::LaunchTemplate` | — | m7a.xlarge, UserData |
| `GpuLaunchTemplate` | `AWS::EC2::LaunchTemplate` | — | g4dn.xlarge, compute UserData + OpenCL/CUDA setup |
| `EfaPlacementGroup` | `AWS::EC2::PlacementGroup` | — | `cluster` strategy for the EFA nodes |
| `EfaLightPlacementGroup` | `AWS::EC2::PlacementGroup` | — | `cluster` strategy for the efa-light nodes |
| `EfaLaunchTemplate` | `AWS::EC2::LaunchTemplate` | — | c6i.32xlarge, EFA network interface + placement group, compute UserData + `install-efa` |
| `EfaLightLaunchTemplate` | `AWS::EC2::LaunchTemplate` | — | c5n.9xlarge, same as `EfaLaunchTemplate` otherwise |
| `PcsCluster` | `AWS::PCS::Cluster` | — | Slurm 25.11, SMALL, CR_CPU_Memory, accounting, CLI filter |
| `LoginNodeGroup` | `AWS::PCS::ComputeNodeGroup` | — | 2x static, both subnets |
| `ComputeNodeGroup` | `AWS::PCS::ComputeNodeGroup` | — | `compute-nodes-m7a`, 0-`MaxComputeNodes` (default 10) dynamic, RealMemory 14800 |
| `GpuNodeGroup` | `AWS::PCS::ComputeNodeGroup` | — | `gpu-nodes-g4dn`, 0-`MaxGpuNodes` (default 2) dynamic, RealMemory 14800 |
| `EfaNodeGroup` | `AWS::PCS::ComputeNodeGroup` | — | `efa-nodes-c6i`, 0-`MaxEfaNodes` (default 4) dynamic, first subnet only, RealMemory 245000 |
| `EfaLightNodeGroup` | `AWS::PCS::ComputeNodeGroup` | — | `efa-nodes-c5n`, 0-`MaxEfaLightNodes` (default 4) dynamic, first subnet only, RealMemory 92000 |
| `ComputeQueue` | `AWS::PCS::Queue` | — | `compute` queue, default partition |
| `GpuQueue` | `AWS::PCS::Queue` | — | `gpu` queue (jobs are routed here by the CLI filter) |
| `EfaQueue` | `AWS::PCS::Queue` | — | `efa` queue (submit with `-p efa`) |
| `EfaLightQueue` | `AWS::PCS::Queue` | — | `efa-light` queue (c5n.9xlarge, submit with `-p efa-light`) |
| `NetworkLoadBalancer` | `AWS::ElasticLoadBalancingV2::LoadBalancer` | CreateNlb | Internal NLB, both subnets |
| `SshTargetGroup` | `AWS::ElasticLoadBalancingV2::TargetGroup` | CreateNlb | IP type, port 22, TCP health, source_ip sticky |
| `HttpsTargetGroup` | `AWS::ElasticLoadBalancingV2::TargetGroup` | CreateNlb | IP type, port 8787, HTTP health (302), source_ip sticky |
| `DcvTargetGroup` | `AWS::ElasticLoadBalancingV2::TargetGroup` | CreateNlb | IP type, port 8443, TCP health, source_ip sticky |
| `SshListener` | `AWS::ElasticLoadBalancingV2::Listener` | CreateNlb | :22 TCP passthrough |
| `HttpsListener` | `AWS::ElasticLoadBalancingV2::Listener` | CreateNlb | :443 TLS → :8787 |
| `DcvListener` | `AWS::ElasticLoadBalancingV2::Listener` | CreateNlb | :8443 TCP passthrough |
| `RegisterLambdaRole` | `AWS::IAM::Role` | CreateNlb | ec2:DescribeInstances, ELB register/deregister |
| `RegisterFunction` | `AWS::Lambda::Function` | CreateNlb | Python 3.12, 60s timeout, syncs IPs to TGs |
| `InstanceStateRule` | `AWS::Events::Rule` | CreateNlb | EC2 state-change (running/stopped/terminated) |
| `LambdaInvokePermission` | `AWS::Lambda::Permission` | CreateNlb | EventBridge → Lambda |
| `InitialRegistration` | `Custom::RegisterTargets` | CreateNlb | Runs Lambda once at deploy time |

#### Key Dependencies

- `PcsCluster` → `DependsOn: SecurityGroupSelfIngress` (SG rule must exist before PCS validates)
- `LoginNodeGroup` / `ComputeNodeGroup` / `GpuNodeGroup` / `EfaNodeGroup` → implicitly depend on `PcsCluster`
- `EfsMountTarget1/2` → must exist before nodes boot (UserData mounts EFS)

#### Outputs

| Output | Usage |
|--------|-------|
| `ClusterId`, `ClusterArn` | PCS cluster identifiers |
| `VpcId`, `SubnetId1`, `SubnetId2` | Networking in use |
| `SecurityGroupId` | Reference |
| `EfsFileSystemId` | Shared filesystem |
| `NlbDnsName` | User access endpoint (conditional) |

---

## Security Groups

### PCS Cluster Security Group

Attached to all PCS nodes (login, compute, GPU and EFA).

| Rule | Protocol | Port | Source/Dest | Purpose |
|------|----------|------|-------------|---------|
| Self-ingress | All (-1) | All | Self (SG ID) | Inter-node communication (Slurm, NFS) |
| NLB SSH ingress | TCP | 22 | VPC CIDR | NLB health checks + forwarded SSH |
| NLB HTTPS ingress | TCP | 8787 | VPC CIDR | NLB health checks + forwarded PWB |
| NLB DCV ingress | TCP | 8443 | VPC CIDR | NLB health checks + forwarded DCV |
| All egress | All (-1) | All | 0.0.0.0/0 | Internet access (packages, S3, etc.) |

### EFS Security Group

Attached to EFS mount targets.

| Rule | Protocol | Port | Source | Purpose |
|------|----------|------|--------|---------|
| NFS ingress | TCP | 2049 | PCS SG | NFS mounts from all nodes |

### RDS Security Group

Created by `rds.yaml`, ingress managed by `pcs-cluster.yaml`.

| Rule | Protocol | Port | Source | Purpose |
|------|----------|------|--------|---------|
| PostgreSQL ingress | TCP | 5432 | PCS SG | Database access from login nodes |

---

## Network Connections

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                           Network Flow Diagram                               │
└─────────────────────────────────────────────────────────────────────────────┘

Client (VPC internal)
    │
    ├──── :22 (TCP) ────────→ NLB ──── :22 (TCP) ────────→ Login Nodes (SSH)
    ├──── :443 (TLS) ───────→ NLB ──── :8787 (TCP) ──────→ Login Nodes (PWB)
    └──── :8443 (TCP) ──────→ NLB ──── :8443 (TCP) ──────→ Login Nodes (DCV)

Login Nodes
    │
    ├──── :5432 (TCP) ──────→ RDS PostgreSQL (pwb, pwb_audit databases)
    ├──── :2049 (NFS) ──────→ EFS (/home, /opt/shared)
    ├──── :443 (HTTPS) ─────→ S3 (scripts/ and config files at every boot)
    ├──── :443 (HTTPS) ─────→ S3 (session tarball download, first node only)
    ├──── Slurm protocol ───→ PCS Cluster head node (job scheduling)
    └──── Slurm protocol ───→ Compute Nodes (via SG self-ingress)

Compute, GPU and EFA Nodes
    │
    ├──── :2049 (NFS) ──────→ EFS (/home, /opt/shared)
    └──── Slurm protocol ───→ PCS Cluster head node (job scheduling)

Lambda (pcs-nlb-register, conditional — part of pcs-cluster.yaml)
    │
    ├──── ec2:DescribeInstances ──→ Finds login nodes by PCS tags
    ├──── elbv2:RegisterTargets ──→ Adds IPs to SSH/HTTPS/DCV target groups
    └──── elbv2:DeregisterTargets → Removes stale IPs

EventBridge (conditional — part of pcs-cluster.yaml)
    │
    └──── EC2 state-change (running/stopped/terminated) ──→ Triggers Lambda
```

---

## Inter-Stack Dependencies

```
┌──────────────────────────────────────────────────────────────────────────────────────┐
│                           Deployment Order & Data Flow                                │
└──────────────────────────────────────────────────────────────────────────────────────┘

  ┌─────────────┐         ┌─────────────────────────────────────────────────────┐
  │  rds.yaml   │────────▶│              pcs-cluster.yaml                       │
  │  (Stack 1)  │         │              (Stack 2)                              │
  └─────────────┘         └─────────────────────────────────────────────────────┘
        │                          │
        │                          │
   Outputs:                   Consumes from RDS:
   • RdsEndpoint              • RdsSecurityGroupId (adds port 5432 ingress)
   • RdsSecurityGroupId       • RdsEndpoint (login node UserData)
   • RdsPort                  • RdsPassword (login node UserData)
                              
                              Creates (unconditional):
                              • EFS, IAM, PCS cluster, node groups, queues
                              
                              Creates (conditional on CertificateArn):
                              • NLB + target groups + listeners
                              • Lambda + EventBridge (target registration)
                              • VPC CIDR health check ingress rules

  run.sh also:
  • extracts RDS outputs via `describe-stacks`
  • looks up VPC_CIDR via `describe-vpcs`
  • uploads scripts/ to s3://<CONFIG_BUCKET>/pcs-scripts/<cluster-name>/
  • stages pcs-cluster.yaml in CFN_BUCKET (template exceeds the inline size limit)
```

---

## Login Node Boot Sequence

```
┌────────────────────────────────────────────────────────────────────────┐
│                    Login Node UserData Flow                             │
└────────────────────────────────────────────────────────────────────────┘

  1. sleep 120s (wait for PCS agent / cloud-init)
  2. until apt-get update (retry loop for apt lock)
  3. Install nfs-common, amazon-efs-utils
  4. Mount EFS root → create /home, /opt-shared dirs → unmount
  5. Mount /home and /opt/shared from EFS subdirs
  6. Add to /etc/fstab
  7. Copy cli_filter.lua from S3 to /opt/shared/slurm/ (atomic replace)
  8. Fetch build-session-squashfs + pwb-platform-shims from S3 and start the
     squashfs build in the background (systemd unit pwb-build-squashfs)
  9. Install R 4.6.0
 10. Install Posit Workbench
 11. Create systemd drop-ins for rstudio-launcher (sources slurm.sh) and for
     rstudio-launcher + rstudio-server (Restart=always, wait for the squashfs image)

  ┌─── S3 Sync Lock (mkdir /opt/shared/.s3-sync-lock) ─── FIRST NODE ONLY ───┐
  │ 12. aws s3 sync config to /opt/shared/rstudio/config/                     │
  │ 13. Generate secure-cookie-key (uuidgen)                                  │
  │ 14. Generate launcher.pem + launcher.pub (openssl RSA 2048)               │
  │ 15. Create pwb_audit database on RDS (psql)                               │
  │ 16. touch /opt/shared/.s3-sync-complete                                   │
  └───── Other nodes: wait for .s3-sync-complete ─────────────────────────────┘

 17. Provision test users (posit001-005, UID 2001-2005)
 18. Re-copy config from S3 to EFS (every node, never deletes generated keys)
 19. Copy /opt/shared/rstudio/config/* → /etc/rstudio/
 20. Generate database.conf (pool-size=8) and audit-database.conf
 21. Set launcher-sessions-callback-address to the NLB DNS name (retries up to 12x)
 22. Install XFCE desktop (xfce4, xfce4-goodies, dbus-x11), make it the default session
 23. Install Amazon DCV (server + web-viewer + xdcv)
 24. Configure DCV (dcv.conf: port 8443, system auth, virtual sessions)
 25. systemctl enable/start dcvserver
 26. Create per-user DCV sessions (posit001–posit005, each owns their named session)
 27. Activate PWB license
 28. Stop, clean logs, then `systemctl start --no-block` rstudio-launcher and rstudio-server
     (the launcher can't start until PCS configures Slurm after UserData finishes)
 29. Install pwb-prune-nodes and enable pwb-prune-nodes.timer
     (2 min after boot, then every 10 min)

  Background, started at step 8 (log /var/log/pcs-squashfs-build.log):
  ┌─── Squashfs Lock (mkdir /opt/shared/.squashfs-lock) ── FIRST NODE ONLY ───┐
  │ a. Stream rsp-session-multi tarball (curl | tar, up to 3 attempts)        │
  │ b. Install squashfs-tools, run pwb-platform-shims on bin/                 │
  │ c. mksquashfs (zstd level 1) → rsw-session-multi-<ver>.sqsh.tmp           │
  │ d. mv into place (the image file's existence means "done")                │
  └───── Other nodes: wait for the image; stale lock reclaimed after 30 min ──┘
```

---

## Compute Node Boot Sequence

```
┌────────────────────────────────────────────────────────────────────────┐
│                   Compute Node UserData Flow                            │
└────────────────────────────────────────────────────────────────────────┘

  1. sleep 120s (wait for PCS agent / cloud-init)
  2. until apt-get update (retry loop for apt lock)
  3. Install nfs-common, amazon-efs-utils
  4. Mount EFS root → ensure dirs → unmount
  5. Mount /home and /opt/shared
  6. Add to /etc/fstab
  7. Install R 4.6.0
  8. Provision test users (posit001-005, UID 2001-2005)
  9. Wait for squashfs image on EFS (polling loop)
 10. Mount squashfs at /usr/lib/rstudio-server (ro,loop)
 11. Add to /etc/fstab
 12. Install session system dependencies (libcurl, libssl, libpq5, rrdtool, libxml2)
```

GPU nodes (log `/var/log/pcs-gpu-init.log`) run the same steps, plus:

```
 13. Install OpenCL ICD loader and clinfo, register /etc/OpenCL/vendors/nvidia.icd
 14. Write /etc/profile.d/cuda.sh (CUDA on PATH / LD_LIBRARY_PATH)
 15. nvidia-smi sanity check (the driver and CUDA come from the base AMI)
```

EFA nodes (log `/var/log/pcs-efa-init.log`) run steps 1-12, plus:

```
 13. Fetch scripts/install-efa from S3 and run it: verify the EFA driver + libfabric (fi_info -p efa),
     run the EFA installer if missing, set unlimited memlock. Failures only log a WARNING.
```

---

## IAM Permissions

### PCS Node Role (`AWSPCSNodeRole-<cluster-name>`)

| Permission | Resource | Purpose |
|------------|----------|---------|
| `pcs:RegisterComputeNodeGroupInstance` | `*` | PCS node registration |
| `ec2:RunInstances` | `*` | PCS node management |
| `ec2:CreateTags` | `*` | Tag created instances |
| `ec2:DescribeInstances` | `*` | Instance discovery (also used by `pwb-prune-nodes` to find live login nodes) |
| `ec2:DescribeInstanceStatus` | `*` | Status checks |
| `ec2:TerminateInstances` | `*` | Scale-down |
| `ec2:DescribeSubnets` | `*` | Networking |
| `ec2:DescribeSecurityGroups` | `*` | SG lookups |
| `ec2:DescribeLaunchTemplates` | `*` | LT access |
| `ec2:DescribeLaunchTemplateVersions` | `*` | LT versions |
| `elasticloadbalancing:DescribeLoadBalancers` | `*` | Login nodes look up the NLB DNS name |
| `s3:GetObject` | `arn:aws:s3:::<bucket>/*` | Config file and `scripts/` download |
| `s3:ListBucket` | `arn:aws:s3:::<bucket>` | Bucket listing |
| SSM Managed Policy | — | Systems Manager access |

### Lambda Role (`pcs-nlb-register-<cluster-id>`, conditional on CreateNlb)

| Permission | Resource | Purpose |
|------------|----------|---------|
| `ec2:DescribeInstances` | `*` | Find login nodes by PCS tags |
| `elasticloadbalancing:DescribeTargetHealth` | `*` | Get current targets (no resource support) |
| `elasticloadbalancing:RegisterTargets` | Specific TG ARNs | Add IPs |
| `elasticloadbalancing:DeregisterTargets` | Specific TG ARNs | Remove IPs |
| Lambda basic execution | — | CloudWatch Logs |

---

## NLB Target Groups & Health Checks

| Target Group | Port | Protocol | Health Check | Success Criteria | Stickiness |
|--------------|------|----------|--------------|-----------------|------------|
| SSH | 22 | TCP | TCP:22 | Connection success | Source IP |
| HTTPS (PWB) | 8787 | TCP | HTTP:8787 / | HTTP 302 response | Source IP |
| DCV | 8443 | TCP | TCP:8443 | Connection success | Source IP |

All target groups use IP-based targeting with source IP stickiness enabled. Stickiness is critical for DCV (sessions are node-local) and beneficial for PWB (session continuity). Targets are managed by the Lambda function (not CloudFormation).

---

## EFS Mount Structure

```
EFS Filesystem (encrypted, elastic throughput)
├── /home          → mounted at /home on all nodes
│   ├── posit001/
│   ├── posit002/
│   ├── posit003/
│   ├── posit004/
│   └── posit005/
└── /opt-shared    → mounted at /opt/shared on all nodes
    ├── .s3-sync-lock       (transient, mkdir-based lock)
    ├── .s3-sync-complete   (flag file)
    ├── .squashfs-lock      (transient, mkdir-based lock)
    ├── .squashfs-complete  (legacy flag file; the image itself is the "done" marker)
    ├── slurm/
    │   └── cli_filter.lua  (Slurm CLI filter, copied from S3 by login nodes)
    └── rstudio/
        ├── config/
        │   ├── (synced from S3)
        │   ├── secure-cookie-key  (generated, 0600)
        │   ├── launcher.pem       (generated, 0600)
        │   └── launcher.pub       (generated)
        └── session-components/
            └── rsw-session-multi-<version>.sqsh
```

---

## S3 Config Pipeline

```
S3: s3://<CONFIG_BUCKET>/<CONFIG_PREFIX>/
    ├── rserver.conf
    ├── rsession.conf
    ├── launcher.conf
    ├── jupyter.conf (optional)
    └── ... (any PWB config files)

         │  (aws s3 sync, first login node only; aws s3 cp --recursive on every login node at every boot)
         ▼

EFS: /opt/shared/rstudio/config/
    ├── (all files from S3)
    ├── secure-cookie-key  (generated on first boot)
    ├── launcher.pem       (generated on first boot)
    └── launcher.pub       (generated on first boot)

         │  (cp -r, all login nodes)
         ▼

Login Node: /etc/rstudio/
    ├── (all files from EFS config dir)
    ├── database.conf       (generated dynamically from RDS params)
    └── audit-database.conf (generated dynamically from RDS params)
```

Helper scripts follow a separate path: `run.sh` uploads `scripts/` to `s3://<CONFIG_BUCKET>/pcs-scripts/<cluster-name>/`, and login nodes download `cli_filter.lua`, `build-session-squashfs`, `pwb-platform-shims` and `pwb-prune-nodes` at boot, and every node type (login, compute, gpu, efa, efa-light) downloads `install-spank-tmpfs-mounts`, which builds the cc-tmpfs_mounts SPANK plugin and writes its config to `/etc/aws/pcs/scheduler/slurm-<ver>/plugstack.conf.d/`. They live outside the inline UserData because PCS rejects launch templates whose decoded user data is 13384 bytes or more.
