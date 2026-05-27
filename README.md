# Dedicated Cluster Usage Tools

Query total billable ingestion across **all** Log Analytics workspaces linked to an Azure Monitor dedicated cluster — even when you have 200+ workspaces.

## The Problem

When a Log Analytics dedicated cluster has more than 100 linked workspaces, standard approaches fail:

| Approach | Why it fails |
|----------|-------------|
| Single cross-workspace KQL query | Hard limit of **100 workspaces** per `union` / `workspace()` call |
| Azure Resource Graph (default) | Caps result sets at 1 000 rows per page; tooling may truncate earlier |
| Manual workspace lists | Unmaintainable at scale; workspaces get added/removed constantly |

## The Solution

`Get-ClusterUsage.ps1` automates the entire workflow:

```
┌──────────────────────────────────┐
│  1. Azure Resource Graph         │   Discovers ALL linked workspaces
│     (auto-paged, no truncation)  │   via clusterResourceId property
└──────────────┬───────────────────┘
               ▼
┌──────────────────────────────────┐
│  2. Batch into groups of ≤100    │   Respects the cross-workspace
│                                  │   query limit automatically
└──────────────┬───────────────────┘
               ▼
┌──────────────────────────────────┐
│  3. KQL Usage query per batch    │   Queries the Usage table for
│     (IsBillable == true)         │   billable ingestion only
└──────────────┬───────────────────┘
               ▼
┌──────────────────────────────────┐
│  4. Aggregate & report           │   Per-workspace GB breakdown
│                                  │   + grand total across cluster
└──────────────────────────────────┘
```

## Prerequisites

| Requirement | Details |
|-------------|---------|
| **PowerShell** | 7.x recommended (5.1 works) |
| **Az PowerShell modules** | `Az.Accounts`, `Az.OperationalInsights`, `Az.ResourceGraph` |
| **Azure permissions** | `Reader` on the subscriptions containing the cluster and workspaces |

Install the required modules if you don't have them:

```powershell
Install-Module Az.Accounts, Az.OperationalInsights, Az.ResourceGraph -Scope CurrentUser -Force
```

## Usage

### 1. Authenticate

```powershell
Connect-AzAccount
# If you have multiple subscriptions, set the context to one that has access:
Set-AzContext -SubscriptionId "<your-subscription-id>"
```

### 2. Run the script

**Last 1 day (default):**

```powershell
.\Get-ClusterUsage.ps1 -ClusterResourceId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/clusters/<cluster-name>"
```

**Last 30 days:**

```powershell
.\Get-ClusterUsage.ps1 -ClusterResourceId "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/clusters/<cluster-name>" -DaysBack 30
```

### 3. Example output

```
[1/4] Discovering workspaces linked to cluster...
  Found 217 workspace(s).
[2/4] Split into 3 batch(es) of up to 100.
[3/4] Querying batch 1 / 3  (100 workspaces)...
[3/4] Querying batch 2 / 3  (100 workspaces)...
[3/4] Querying batch 3 / 3  (17 workspaces)...

[4/4] Results — billable ingestion (last 1 day(s)):
  law-prod-westeurope                                   42.8371 GB
  law-prod-northeurope                                  38.1204 GB
  law-dev-swedencentral                                  5.4102 GB
  ...

  GRAND TOTAL                                          312.7891 GB
  Workspaces queried: 217
```

## Parameters

| Parameter | Type | Required | Default | Description |
|-----------|------|----------|---------|-------------|
| `ClusterResourceId` | string | Yes | — | Full ARM resource ID of the dedicated cluster |
| `DaysBack` | int | No | `1` | Number of days of usage data to query |

## How to find your Cluster Resource ID

```powershell
# List all dedicated clusters you have access to:
Search-AzGraph -Query "Resources | where type =~ 'microsoft.operationalinsights/clusters' | project id, name, resourceGroup, subscriptionId"
```

Or in the Azure Portal: **Log Analytics dedicated clusters** → select your cluster → **Properties** → **Resource ID**.

## How it works (technical detail)

### Workspace discovery

The script queries Azure Resource Graph for all `microsoft.operationalinsights/workspaces` resources where `properties.features.clusterResourceId` matches your cluster. Resource Graph is paged with `-First 1000` / `-Skip` to handle any number of results.

### The KQL query

For each batch, the script builds and executes:

```kql
let StartTime = ago(<DaysBack>d);
let EndTime   = now();
union withsource=SourceWorkspace
      workspace('<id1>').Usage,
      workspace('<id2>').Usage,
      // ... up to 100 per batch
| where TimeGenerated between (StartTime .. EndTime)
| where IsBillable == true
| extend IngestedGB = case(
    Unit == "MBytes", Quantity / 1024.0,
    Unit == "GBytes", Quantity,
    Unit == "Bytes",  Quantity / 1024.0 / 1024.0 / 1024.0,
    real(null)
  )
| summarize TotalGB = round(sum(IngestedGB), 4) by SourceWorkspace
| order by TotalGB desc
```

**Key points:**
- **`IsBillable == true`** — filters to only billable data (excludes free-tier tables like AzureActivity on some plans).
- **Unit normalization** — the `Usage` table can report in MBytes, GBytes, or Bytes depending on the data type; the query normalises everything to GB.
- **`withsource=SourceWorkspace`** — tags each row with the originating workspace so you get per-workspace breakdown.

### Cross-workspace limit

Azure Monitor enforces a hard limit of **100 resources** in a single cross-workspace query. The script automatically splits workspace lists into batches of 100 and sums the results.

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `No workspaces found linked to cluster` | Wrong cluster resource ID, or no Reader access | Double-check the resource ID; run the Resource Graph query manually |
| `Batch N failed` | Workspace may have been deleted or permissions changed | Check the warning message; remaining batches will still run |
| Results show 0 GB | Time window too narrow, or no billable ingestion | Try `-DaysBack 7` |
| `Search-AzGraph: not recognized` | Missing Az.ResourceGraph module | `Install-Module Az.ResourceGraph -Scope CurrentUser` |

## License

MIT

## Author

Venicia Solomons
