<#
.SYNOPSIS
    Queries total billable ingestion (GB) across ALL Log Analytics workspaces
    linked to a dedicated cluster — fully automated, no manual workspace list.

.DESCRIPTION
    1. Uses Azure Resource Graph to discover every LAW linked to the cluster.
    2. Splits the list into batches of 100 (cross-workspace query limit).
    3. Runs a Usage-table KQL query per batch.
    4. Outputs per-workspace GB and a grand total.

.PARAMETER ClusterResourceId
    Full ARM resource ID of the dedicated cluster, e.g.
    /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/clusters/<name>

.PARAMETER DaysBack
    How many days of usage to query. Default 1 (today).

.EXAMPLE
    .\Get-ClusterUsage.ps1 -ClusterResourceId "/subscriptions/xxxx/resourceGroups/rg-logs/providers/Microsoft.OperationalInsights/clusters/my-cluster"

.EXAMPLE
    .\Get-ClusterUsage.ps1 -ClusterResourceId "/subscriptions/xxxx/resourceGroups/rg-logs/providers/Microsoft.OperationalInsights/clusters/my-cluster" -DaysBack 30
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ClusterResourceId,

    [int]$DaysBack = 1
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ── 1. Discover all workspaces linked to the cluster via Resource Graph ──────
Write-Host "`n[1/4] Discovering workspaces linked to cluster..." -ForegroundColor Cyan

# Resource Graph pages automatically with Search-AzGraph -First / -Skip
$pageSize  = 1000
$skip      = 0
$allWorkspaces = [System.Collections.Generic.List[PSObject]]::new()

$argQuery = @"
Resources
| where type =~ 'microsoft.operationalinsights/workspaces'
| where tolower(tostring(properties.features.clusterResourceId)) == tolower('$ClusterResourceId')
| project workspaceId = tostring(properties.customerId),
          resourceId  = id,
          name        = name,
          rg          = resourceGroup,
          sub         = subscriptionId
"@

do {
    $page = Search-AzGraph -Query $argQuery -First $pageSize -Skip $skip
    if ($page.Count -eq 0) { break }
    $allWorkspaces.AddRange([PSObject[]]$page)
    $skip += $page.Count
} while ($page.Count -eq $pageSize)

$total = $allWorkspaces.Count
if ($total -eq 0) {
    Write-Warning "No workspaces found linked to cluster:`n  $ClusterResourceId"
    Write-Warning "Verify the cluster resource ID is correct and you have Reader access."
    return
}

Write-Host "  Found $total workspace(s)." -ForegroundColor Green

# ── 2. Batch into groups of 100 ─────────────────────────────────────────────
$batchSize = 100
$batches   = [System.Collections.Generic.List[PSObject[]]]::new()

for ($i = 0; $i -lt $total; $i += $batchSize) {
    $end   = [Math]::Min($i + $batchSize, $total) - 1
    $batch = $allWorkspaces[$i..$end]
    $batches.Add([PSObject[]]$batch)
}

Write-Host "[2/4] Split into $($batches.Count) batch(es) of up to $batchSize." -ForegroundColor Cyan

# ── 3. Query each batch ─────────────────────────────────────────────────────
$allResults = [System.Collections.Generic.List[PSObject]]::new()

$batchNum = 0
foreach ($batch in $batches) {
    $batchNum++
    Write-Host "[3/4] Querying batch $batchNum / $($batches.Count)  ($($batch.Count) workspaces)..." -ForegroundColor Cyan

    # Build the union clause — workspace() accepts the customerId (GUID)
    $unionParts = $batch | ForEach-Object {
        "workspace('$($_.workspaceId)').Usage"
    }
    $unionClause = $unionParts -join ",`n      "

    $kql = @"
let StartTime = ago(${DaysBack}d);
let EndTime   = now();
union withsource=SourceWorkspace
      $unionClause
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
"@

    # Pick any workspace in this batch as the query context
    $contextWorkspaceId = $batch[0].workspaceId

    try {
        $response = Invoke-AzOperationalInsightsQuery -WorkspaceId $contextWorkspaceId -Query $kql -ErrorAction Stop
        if ($response.Results) {
            $allResults.AddRange([PSObject[]]$response.Results)
        }
    }
    catch {
        Write-Warning "  Batch $batchNum failed: $($_.Exception.Message)"
    }
}

# ── 4. Output results ───────────────────────────────────────────────────────
Write-Host "`n[4/4] Results — billable ingestion (last $DaysBack day(s)):" -ForegroundColor Cyan

if ($allResults.Count -eq 0) {
    Write-Host "  No billable usage data returned." -ForegroundColor Yellow
    return
}

# Enrich with workspace name
$wsLookup = @{}
foreach ($ws in $allWorkspaces) {
    # SourceWorkspace format from union is the workspace() expression
    # Map customerId → friendly name
    $wsLookup[$ws.workspaceId] = $ws.name
}

$grandTotal = 0.0
foreach ($row in $allResults | Sort-Object { [double]$_.TotalGB } -Descending) {
    $gb = [double]$row.TotalGB
    $grandTotal += $gb

    # Try to resolve friendly name from the SourceWorkspace string
    $friendly = $row.SourceWorkspace
    foreach ($id in $wsLookup.Keys) {
        if ($row.SourceWorkspace -match $id) {
            $friendly = $wsLookup[$id]
            break
        }
    }
    Write-Host ("  {0,-50} {1,12:N4} GB" -f $friendly, $gb)
}

Write-Host ("`n  {'GRAND TOTAL',-50} {0,12:N4} GB" -f $grandTotal) -ForegroundColor Green
Write-Host "  Workspaces queried: $total" -ForegroundColor Green
