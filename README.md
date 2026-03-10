# Virtual Network Routing Appliance (VNRA) Testing

This repo contains Bicep templates, shell scripts, and diagrams to deploy, test, and diagnose an Azure Virtual Network Routing Appliance environment.

## Official documentation

- [Overview](https://learn.microsoft.com/azure/virtual-network/virtual-network-routing-appliance-overview)
- [Getting started](https://learn.microsoft.com/azure/virtual-network/how-to-create-virtual-network-routing-appliance)

## Architecture

The test environment consists of:

- **Hub 1** (10.1.0.0/24) with two spokes: spoke1 (10.1.1.0/24) and spoke2 (10.1.2.0/24)
- **Hub 2** (10.2.0.0/24) with two spokes: spoke3 (10.2.1.0/24) and spoke4 (10.2.2.0/24)
- **Cross-hub peering** between Hub 1 and Hub 2
- **On-premises simulation** using VPN gateways (Hub 1 ↔ onprem VNet at 192.168.0.0/24)

Each hub contains:

- A **VNRA** (Virtual Network Routing Appliance) that controls routing decisions
- An **NVA** (Network Virtual Appliance) — an Ubuntu 22.04 VM with IP forwarding enabled and SNAT configured via cloud-init

## Repository structure

```
├── bicep/
│   └── hub-spoke.bicep       # Reusable Bicep template (deployed once per hub)
├── scenarios/
│   ├── scenario1.excalidraw   # Diagram: VNet peerings (no VNRA)
│   ├── scenario2.excalidraw   # Diagram: VNRA forwarding
│   ├── scenario3.excalidraw   # Diagram: VNRA + NVA chain
│   └── scenario4.excalidraw   # Diagram: VNRA + NVA chain (incl. onprem)
├── tests/
│   ├── s2s_ping.json          # Ping connectivity test config
│   ├── s2s_mtr.json           # MTR traceroute test config
│   ├── s2s_iperf.json         # iperf3 throughput test config
│   ├── s2s_iperf_bbr.json     # iperf3 throughput with BBR congestion control
│   └── onprem_mtr.json        # On-premises MTR test config
├── infra_main.sh              # Deploy the full environment
├── set_scenario.sh            # Switch between routing scenarios
├── run_tests.sh               # Run functional tests
├── diagnose.sh                # Run diagnostics on the environment
├── flowlogs.sh                # Query VNet Flow Logs from Log Analytics
├── cloudinit.txt              # Cloud-init config for test VMs
└── vnra.azcli                 # Reference AZ CLI script (read-only)
```

## Getting started

### Prerequisites

- Azure CLI (`az`) installed and logged in
- A subscription with the `Microsoft.Network/AllowVirtualNetworkAppliance` feature flag registered
- Bash shell (WSL, Linux, or macOS)
- jq installed (i.e. winget install jqlang.jq)

### 1. Deploy the infrastructure

```bash
# Deploy with defaults (resource group: vnra, locations: westeurope + northeurope)
./infra_main.sh

# Customize resource group, locations, and components
./infra_main.sh -g=vnra-test -l1=westeurope -l2=northeurope --create-hub2=yes --create-onprem=yes

# Deploy only hub1 (no second hub, no VPN)
./infra_main.sh --create-hub2=no --create-onprem=no

# Enable verbose output
./infra_main.sh --debug
```

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-g`, `--resource-group` | `vnra` | Azure resource group name |
| `-l1`, `--location1` | `westeurope` | Location for Hub 1 |
| `-l2`, `--location2` | `northeurope` | Location for Hub 2 |
| `-h2`, `--create-hub2` | `yes` | Deploy the second hub-and-spoke |
| `--onprem`, `--create-onprem` | `yes` | Deploy VPN on-premises simulation |
| `--debug` | off | Enable debug-level logging |

### 2. Set a routing scenario

The environment supports four routing scenarios. Use `set_scenario.sh` to switch between them:

```bash
# Apply scenario 2 (VNRA forwarding)
./set_scenario.sh -s=2

# Show description of all scenarios
./set_scenario.sh --describe

# Describe a specific scenario
./set_scenario.sh -s=3 --describe

# Apply with debug output
./set_scenario.sh -s=1 -g=vnra --debug
```

| Scenario | Description |
|----------|-------------|
| **1** | **VNet peerings (no VNRA)** — Local peered routes are deleted so system peering routes handle intra-hub traffic. Only cross-hub routes go via the NVA. |
| **2** | **VNRA forwarding** — All spoke routes point to the VNRA, which forwards traffic directly to the destination. Default scenario after deployment. |
| **3** | **Onprem via VNRA (no NVA)** — Spoke-to-spoke is the same as scenario 2. On-premises traffic goes through the VNRA directly to the VPN gateway, bypassing the NVA. |
| **4** | **Onprem via VNRA + NVA chain** — Spoke-to-spoke is the same as scenario 2. On-premises traffic goes through the VNRA, then the NVA for inspection, then to the VPN gateway. |

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-s`, `--scenario` | *(required)* | Scenario number (1–4) |
| `-g`, `--resource-group` | `vnra` | Azure resource group name |
| `-D`, `--describe` | off | Show scenario description instead of applying |
| `--debug` | off | Enable debug-level logging |

### 3. Run tests

Tests are defined in JSON configuration files under `tests/`. Each file specifies which VNets to target, the VM configuration, and the commands to run.

```bash
# Run ping tests
./run_tests.sh -f=tests/s2s_ping.json

# Run MTR traceroute tests with debug output
./run_tests.sh -f=tests/s2s_mtr.json --debug

# Run tests and delete VMs afterwards
./run_tests.sh -f=tests/s2s_ping.json --delete-vms

# Specify a custom resource group
./run_tests.sh -g=vnra-test -f=tests/s2s_ping.json
```

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-g`, `--resource-group` | `vnra` | Azure resource group name |
| `-f`, `--test-file` | *(required)* | Path to JSON test configuration file |
| `-d`, `--delete-vms` | off | Delete test VMs after tests complete |
| `--debug` | off | Enable debug-level logging |

### 4. Diagnose the environment

```bash
# Run all diagnostics
./diagnose.sh

# Check only routing tables
./diagnose.sh -c=routing

# Check NVA configuration
./diagnose.sh -c=nva

# Check NSG rules
./diagnose.sh -c=nsg --debug
```

| Category | What it checks |
|----------|---------------|
| `all` | All categories below |
| `routing` | Route tables, attached subnets, gateway propagation, effective routes on NVA NICs |
| `nva` | VM status, NIC IP forwarding, sysctl settings, iptables rules, kernel routes |
| `nsg` | NSG rules on subnets and NICs, NICs without an NSG |
| `vpn` | VPN gateway status, connection state, local network gateways |
| `peering` | VNet peering state, forwarded traffic settings |
| `vnra` | VNRA provisioning state, bandwidth, subnet assignment |
| `ips` | VNet/subnet address prefixes, VNRA IPs, NVA IPs, VPN gateway IPs, public IPs |

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-c`, `--category` | `all` | Diagnostic category to run |
| `-g`, `--resource-group` | `vnra-test` | Azure resource group name |
| `--debug` | off | Enable debug-level logging |

### 5. Query flow logs

VNet Flow Logs are enabled on both hub VNets during deployment and sent to a shared Log Analytics workspace (with per-region storage accounts). Use `flowlogs.sh` to run pre-built KQL queries against the collected flow data.

```bash
# Run all queries (last 1 hour)
./flowlogs.sh

# Query denied flows in the last 24 hours
./flowlogs.sh -q=denied -t=PT24H

# Inspect VNRA traffic flows
./flowlogs.sh -q=vnra -g=vnra-test

# Top talkers in the last 15 minutes with debug output
./flowlogs.sh -q=top -t=PT15M --debug
```

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-q`, `--query` | `all` | Query to run (see table below) |
| `-g`, `--resource-group` | `vnra-test` | Azure resource group name |
| `-t`, `--timespan` | `PT1H` | Time range in ISO 8601 duration (e.g. `PT15M`, `PT24H`, `P7D`) |
| `--debug` | off | Enable debug-level logging |

| Query | Description |
|-------|-------------|
| `all` | Run all queries below |
| `summary` | Traffic summary by source/destination |
| `denied` | Denied flows (NSG drops) |
| `top` | Top talkers by bytes transferred |
| `protocols` | Traffic breakdown by L4/L7 protocol |
| `vnra` | Flows through VNRA IPs |
| `nva` | Flows through NVA VM subnets |
| `cross` | Cross-hub traffic (hub1 ↔ hub2) |
| `onprem` | On-premises VPN traffic (192.168.0.0/24) |

> **Note:** The workspace is discovered automatically. The script first looks for `<resource-group>-law`; if that doesn't exist it falls back to the first Log Analytics workspace found in the resource group. Flow log data may take 10–15 minutes to appear after deployment.

## Idempotent deployment

`infra_main.sh` is designed for safe re-runs — deploying the same environment twice produces the same result without errors. Several Azure-specific issues had to be addressed to achieve this:

| Issue | Solution |
|-------|----------|
| **Inline subnets deleted on redeploy** — ARM treats the VNet's inline subnet list as the complete desired state, deleting any subnets not in the list (e.g. GatewaySubnet created separately). | Subnets are declared as **child resources** (`Microsoft.Network/virtualNetworks/subnets`) instead of inline, so ARM manages each subnet independently. |
| **GatewaySubnet cannot be modified while VPN GW is attached** — Redeploying the Bicep template fails because the GatewaySubnet is in use. | GatewaySubnet is **created via Azure CLI** (not Bicep) before the VPN gateway, and skipped if it already exists. |
| **OS disk storageAccountType cannot change** — Specifying `Premium_LRS` on an existing VM whose disk was created with a different type fails. | The `storageAccountType` property is **omitted** from the Bicep template, letting ARM use the existing value. |
| **VPN gateway / local gateway create fails on existing resources** — `az network vnet-gateway create` and `az network local-gateway create` return errors when the resource already exists. | All VPN resources are **checked for existence** before creation (`az ... show` → skip if exists). |
| **Route create fails if route exists** — `az network route-table route create` errors on duplicate routes. | An `ensure_route` helper function **checks for existing routes** and uses `update` or `create` accordingly. |

## Scenario diagrams

The `scenarios/` folder contains [Excalidraw](https://excalidraw.com/) diagrams illustrating the data path for each routing scenario:

- `scenarios/scenario1.excalidraw` — VNet peerings (no VNRA)
- `scenarios/scenario2.excalidraw` — VNRA forwarding
- `scenarios/scenario3.excalidraw` — VNRA + NVA chain
- `scenarios/scenario4.excalidraw` — VNRA + NVA chain (incl. onprem)

To view or edit these diagrams in VS Code, install the [Excalidraw extension](https://marketplace.visualstudio.com/items?itemName=pomdtr.excalidraw-editor). You can also open `.excalidraw` files directly at [excalidraw.com](https://excalidraw.com/).

## Test configuration format

Test configuration files are JSON with the following structure:

```json
{
  "parameters": {
    "vm_name_suffix": "-test-vm",
    "vm_size": "Standard_B1s",
    "vm_image": "Ubuntu2204",
    "subnet": "default",
    "vnets": "select",
    "vnet_list": ["spoke1", "spoke2", "spoke3", "spoke4"],
    "delete_after_test": false
  },
  "tests": [
    {
      "name": "ping-test",
      "description": "Verify basic connectivity",
      "source_vnets": "all",
      "target_vnets": "all",
      "type": "run-command",
      "commands": ["ping -c 4 __dstvm_private_ip__"]
    }
  ]
}
```

- **`vnets`**: `"all"` (all VNets in the resource group) or `"select"` (use `vnet_list`)
- **`source_vnets` / `target_vnets`**: per-test VNet filters; `"none"` for no destination loop
- **Template variables**: `__srcvm_name__`, `__dstvm_name__`, `__dstvm_private_ip__` are substituted at runtime

## Other files

- **`cloudinit.txt`** — Cloud-init configuration used when creating test VMs. Installs `iperf3` and `qperf`, and tunes network buffer sizes.
- **`vnra.azcli`** — Original reference AZ CLI script documenting the full manual setup. Read-only; the Bicep templates and shell scripts replace its functionality.
