#Requires -Modules ActiveDirectory, GroupPolicy
<#
.SYNOPSIS
    Version amelioree - Ajoute des liens GPO sur les OU de tiering en repliquant
    la chaine d'OU de l'emplacement actuel de chaque GPO, MAIS uniquement du bon
    cote : une GPO Ordinateur n'est liee qu'aux OU Workstations/Servers, une GPO
    Utilisateur qu'aux OU Users. Plus de double lien.
    Les liens existants ne sont JAMAIS modifies. Compatible PowerShell 4.0+.

.DESCRIPTION
    Pour chaque GPO du domaine (hors GPO liees a la racine, GPO sans lien et GPO
    dont le nom commence par un prefixe d'exclusion) :
      1. Recupere les OU source (ou la GPO est liee), en excluant celles deja
         situees dans l'arbo de tiering (anti-boucle).
      2. Determine de quel(s) cote(s) la GPO s'applique reellement :
            - CONTENU : presence de noeuds <ExtensionData> User / Computer (rapport XML)
            - STATUT  : GpoStatus (cote desactive => n'applique pas)
         => AppliesUser     = HasUser     ET cote User non desactive
            AppliesComputer = HasComputer ET cote Computer non desactive
         (-ContentOnly : on ignore le statut, decision sur le contenu seul.)
      3. Pour chaque OU source, greffe la chaine org sous chaque racine de tiering,
         MAIS seulement si le cote de la racine correspond a ce que la GPO applique :
            racine de type Users                  -> seulement si AppliesUser
            racine de type Workstations/Servers   -> seulement si AppliesComputer
      4. Cree le lien uniquement si l'OU cible existe et que la GPO n'y est pas deja liee.

    Par defaut : SIMULATION (aucune modification). Ajoutez -Execute pour appliquer.

.EXAMPLE
    .\Add-TieringGpoLinks.ps1
        Simulation. CSV detaille (cote, applies, cible, action) a relire.

.EXAMPLE
    .\Add-TieringGpoLinks.ps1 -Execute
        Applique reellement les liens.

.NOTES
    A executer d'abord en simulation, puis a relire le CSV avant -Execute.
#>

[CmdletBinding()]
param(
    # Racines de tiering (notation DN, enfant en premier) inserees ENTRE la chaine
    # org de l'OU source et le suffixe domaine. Le cote (User/Computer) de chaque
    # racine est deduit de son premier composant OU=.
    [string[]] $TierRoots = @(
        'OU=Users,OU=T2',
        'OU=Workstations,OU=T2',
        'OU=Servers,OU=T1'
    ),

    # Noms d'OU correspondant au cote Utilisateur.
    [string[]] $UserOuNames = @('Users'),

    # Noms d'OU correspondant au cote Ordinateur.
    [string[]] $ComputerOuNames = @('Workstations', 'Servers'),

    # Noms d'OU de tier : une OU source contenant l'un de ces composants est
    # consideree comme deja dans l'arbo de tiering, donc ignoree (anti-boucle).
    [string[]] $TierOuNames = @('T0', 'T1', 'T2', 'T2L'),

    # Prefixe de nom de GPO a exclure.
    [string]   $ExcludePrefix = 'ZZZ',

    # Exclure les GPO liees a la racine du domaine.
    [bool]     $ExcludeRootLinkedGpos = $true,

    # Ignorer le GpoStatus : decider uniquement sur la presence de parametres.
    [switch]   $ContentOnly,

    # Etat du nouveau lien.
    [ValidateSet('Yes','No')] [string] $LinkEnabled = 'Yes',
    [ValidateSet('Yes','No')] [string] $Enforced    = 'No',

    # Fichier de rapport CSV.
    [string]   $ReportPath = ".\GPO-Tiering-Links_$(Get-Date -Format yyyyMMdd_HHmmss).csv",

    # Appliquer reellement les changements (sinon simulation).
    [switch]   $Execute
)

Import-Module ActiveDirectory -ErrorAction Stop
Import-Module GroupPolicy     -ErrorAction Stop

$domain   = Get-ADDomain
$domainDN = $domain.DistinguishedName

Write-Host "Domaine : $domainDN" -ForegroundColor Cyan
Write-Host ("Mode    : {0}" -f $(if ($Execute) { 'EXECUTION' } else { 'SIMULATION (dry-run)' })) -ForegroundColor Yellow
Write-Host ("Verif   : {0}" -f $(if ($ContentOnly) { 'contenu seul' } else { 'contenu + statut GPO' })) -ForegroundColor Cyan

# --- Extraction des GUID de GPO depuis un attribut gPLink ---
$guidRegex = '\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}'
function Get-GpoGuidsFromLink {
    param([string] $GpLink)
    if ([string]::IsNullOrWhiteSpace($GpLink)) { return @() }
    [regex]::Matches($GpLink, $guidRegex) | ForEach-Object { $_.Value.Trim('{', '}').ToLower() }
}

# --- Classification des racines de tiering par cote ---
$userSet = @{}; foreach ($n in $UserOuNames)     { $userSet[$n] = $true }
$compSet = @{}; foreach ($n in $ComputerOuNames) { $compSet[$n] = $true }

$rootSides = New-Object System.Collections.ArrayList
foreach ($root in $TierRoots) {
    $mm = [regex]::Match($root, '(?i)^OU=([^,]+)')
    $type = if ($mm.Success) { $mm.Groups[1].Value } else { '' }
    $side = if ($userSet.ContainsKey($type)) { 'User' }
            elseif ($compSet.ContainsKey($type)) { 'Computer' }
            else { 'Any' }
    if ($side -eq 'Any') {
        Write-Host ("ATTENTION : racine non classee (ni User ni Computer) : {0}" -f $root) -ForegroundColor Magenta
    }
    [void] $rootSides.Add([pscustomobject]@{ Root = $root; Side = $side })
}

# Regex de detection d'une OU deja dans l'arbo de tiering
$tierRegex = '(?i)(^|,)OU=(' + (($TierOuNames | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(,|$)'

# --- 1. Toutes les OU avec leur gPLink ---
Write-Host "Lecture des OU..." -ForegroundColor Cyan
$allOUs = Get-ADOrganizationalUnit -Filter * -Properties gPLink

$ouByDN  = @{}; foreach ($ou in $allOUs) { $ouByDN[$ou.DistinguishedName]  = $ou }
$ouDnSet = @{}; foreach ($ou in $allOUs) { $ouDnSet[$ou.DistinguishedName] = $true }

# --- 2. GUID de GPO -> liste des DN d'OU source ---
$gpoToSourceOUs = @{}
foreach ($ou in $allOUs) {
    foreach ($guid in (Get-GpoGuidsFromLink $ou.gPLink)) {
        if (-not $gpoToSourceOUs.ContainsKey($guid)) {
            $gpoToSourceOUs[$guid] = New-Object System.Collections.ArrayList
        }
        [void] $gpoToSourceOUs[$guid].Add($ou.DistinguishedName)
    }
}

# --- 3. GPO liees a la racine (a exclure) ---
$rootLinkedGuids = @{}
if ($ExcludeRootLinkedGpos) {
    $rootObj = Get-ADObject -Identity $domainDN -Properties gPLink
    foreach ($guid in (Get-GpoGuidsFromLink $rootObj.gPLink)) { $rootLinkedGuids[$guid] = $true }
    Write-Host ("GPO liees a la racine (exclues) : {0}" -f $rootLinkedGuids.Count) -ForegroundColor DarkGray
}

# --- 4. Boucle GPO ---
$allGpos = Get-GPO -All

$report          = New-Object System.Collections.ArrayList
$created         = 0
$skippedExist    = 0
$skippedNoTarget = 0
$skippedSide     = 0

$domainSuffix = ",$domainDN"

foreach ($gpo in $allGpos) {
    $guid = $gpo.Id.ToString().ToLower()
    $name = $gpo.DisplayName

    if ($ExcludePrefix -and $name -like "$ExcludePrefix*")               { continue }   # prefixe ZZZ
    if ($ExcludeRootLinkedGpos -and $rootLinkedGuids.ContainsKey($guid)) { continue }   # liee a la racine
    if (-not $gpoToSourceOUs.ContainsKey($guid))                         { continue }   # aucun lien

    # OU source eligibles (hors arbo de tiering, dans le domaine)
    $sources = @($gpoToSourceOUs[$guid] | Where-Object {
        $_ -notmatch $tierRegex -and $_.ToLower().EndsWith($domainSuffix.ToLower())
    })
    if ($sources.Count -eq 0) { continue }

    # --- Determination du cote applique par la GPO ---
    try {
        [xml] $rpt = Get-GPOReport -Guid $gpo.Id -ReportType Xml -ErrorAction Stop
    }
    catch {
        [void] $report.Add([pscustomobject]@{
            GPO = $name; SourceOU = '(toutes)'; TargetOU = ''; Side = ''
            AppliesUser = '?'; AppliesComputer = '?'; GpoStatus = $gpo.GpoStatus
            Action = "Ignore - rapport illisible : $($_.Exception.Message)"
        })
        continue
    }

    $hasComputer = ($rpt.SelectNodes("/*[local-name()='GPO']/*[local-name()='Computer']/*[local-name()='ExtensionData']").Count -gt 0)
    $hasUser     = ($rpt.SelectNodes("/*[local-name()='GPO']/*[local-name()='User']/*[local-name()='ExtensionData']").Count -gt 0)

    $status          = "$($gpo.GpoStatus)"
    $userEnabled     = ($status -ne 'UserSettingsDisabled'     -and $status -ne 'AllSettingsDisabled')
    $computerEnabled = ($status -ne 'ComputerSettingsDisabled' -and $status -ne 'AllSettingsDisabled')

    if ($ContentOnly) {
        $appliesUser     = $hasUser
        $appliesComputer = $hasComputer
    }
    else {
        $appliesUser     = ($hasUser     -and $userEnabled)
        $appliesComputer = ($hasComputer -and $computerEnabled)
    }

    foreach ($sourceDN in $sources) {
        $orgChain = $sourceDN.Substring(0, $sourceDN.Length - $domainSuffix.Length)

        foreach ($rs in $rootSides) {

            # Filtre par cote : on ne lie que les racines correspondant au contenu de la GPO
            $sideOk = switch ($rs.Side) {
                'User'     { $appliesUser }
                'Computer' { $appliesComputer }
                default    { ($appliesUser -or $appliesComputer) }
            }
            if (-not $sideOk) {
                $skippedSide++
                [void] $report.Add([pscustomobject]@{
                    GPO = $name; SourceOU = $sourceDN; TargetOU = "$orgChain,$($rs.Root),$domainDN"; Side = $rs.Side
                    AppliesUser = $appliesUser; AppliesComputer = $appliesComputer; GpoStatus = $status
                    Action = 'Ignore - cote non applicable par la GPO'
                })
                continue
            }

            $targetDN = "$orgChain,$($rs.Root),$domainDN"

            # a) l'OU cible existe-t-elle ?
            if (-not $ouDnSet.ContainsKey($targetDN)) {
                $skippedNoTarget++
                [void] $report.Add([pscustomobject]@{
                    GPO = $name; SourceOU = $sourceDN; TargetOU = $targetDN; Side = $rs.Side
                    AppliesUser = $appliesUser; AppliesComputer = $appliesComputer; GpoStatus = $status
                    Action = 'Ignore - OU cible inexistante'
                })
                continue
            }

            # b) deja liee ?
            $existingGuids = Get-GpoGuidsFromLink $ouByDN[$targetDN].gPLink
            if ($existingGuids -contains $guid) {
                $skippedExist++
                [void] $report.Add([pscustomobject]@{
                    GPO = $name; SourceOU = $sourceDN; TargetOU = $targetDN; Side = $rs.Side
                    AppliesUser = $appliesUser; AppliesComputer = $appliesComputer; GpoStatus = $status
                    Action = 'Ignore - deja lie'
                })
                continue
            }

            # c) creation
            if ($Execute) {
                try {
                    New-GPLink -Guid $gpo.Id -Target $targetDN -LinkEnabled $LinkEnabled -Enforced $Enforced -ErrorAction Stop | Out-Null
                    $action = 'Lien cree'; $created++
                }
                catch { $action = "ERREUR : $($_.Exception.Message)" }
            }
            else { $action = 'A creer (simulation)'; $created++ }

            [void] $report.Add([pscustomobject]@{
                GPO = $name; SourceOU = $sourceDN; TargetOU = $targetDN; Side = $rs.Side
                AppliesUser = $appliesUser; AppliesComputer = $appliesComputer; GpoStatus = $status
                Action = $action
            })
            Write-Host ("[{0}] {1}  ({2})" -f $action, $name, $rs.Side)
            Write-Host ("        -> {0}" -f $targetDN) -ForegroundColor DarkGray
        }
    }
}

# --- Rapport ---
$report | Export-Csv -Path $ReportPath -NoTypeInformation -Encoding UTF8

Write-Host ""
Write-Host "==================== RESUME ====================" -ForegroundColor Green
Write-Host ("Liens {0,-24}: {1}" -f $(if ($Execute) { 'crees' } else { 'a creer (simulation)' }), $created)
Write-Host ("Ignores (cote non applicable) : {0}" -f $skippedSide)
Write-Host ("Ignores (deja lies)           : {0}" -f $skippedExist)
Write-Host ("Ignores (OU cible absente)    : {0}" -f $skippedNoTarget)
Write-Host ("Rapport CSV                   : {0}" -f $ReportPath)
if (-not $Execute) {
    Write-Host "`nSimulation uniquement. Relancez avec -Execute pour appliquer." -ForegroundColor Yellow
}
