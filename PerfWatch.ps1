#requires -version 5.1
<#
.SYNOPSIS
    PerfWatch : surveille les performances de Windows, détecte les freezes et en diagnostique la cause.

.DESCRIPTION
    Modes :
      Menu          (par défaut) menu interactif
      Surveiller    mesure en continu (CPU, RAM, disques, GPU, pilotes, réseau, réactivité du système)
                    et enregistre chaque épisode anormal avec les programmes responsables
      Rapport       génère un rapport HTML (mesures + journaux Windows + état du PC) et l'ouvre
      Installer     lance la surveillance en arrière-plan à chaque ouverture de session
      Desinstaller  retire le lancement automatique
      Arreter       arrête la surveillance en arrière-plan

.EXAMPLE
    .\PerfWatch.ps1 -Mode Surveiller
    .\PerfWatch.ps1 -Mode Rapport -Heures 48
#>
[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Surveiller', 'Rapport', 'Installer', 'Desinstaller', 'Arreter')]
    [string]$Mode = 'Menu',
    [ValidateRange(1, 30)][int]$Intervalle = 2,
    [double]$Heures = 24,
    [switch]$Silencieux,
    [switch]$SansOuvrir,
    [switch]$SansIcone,
    [int]$DureeMax = 0
)

$ErrorActionPreference = 'Stop'
$Racine = $PSScriptRoot
$Dossier = Join-Path $Racine 'Donnees'
$null = New-Item -ItemType Directory -Force -Path $Dossier
$FichierEpisodes = Join-Path $Dossier 'episodes.jsonl'
$FichierMarqueurs = Join-Path $Dossier 'marqueurs.txt'
$FichierArret = Join-Path $Dossier 'arreter.flag'
$FichierJournal = Join-Path $Dossier 'perfwatch.log'
$NomMutex = 'Local\PerfWatch_Surveillance'
$Raccourci = Join-Path ([Environment]::GetFolderPath('Startup')) 'PerfWatch - surveillance.lnk'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

if ([IntPtr]::Size -ne 8) {
    Write-Host "PerfWatch doit être lancé avec PowerShell 64 bits." -ForegroundColor Red
    exit 1
}

if (-not ('PerfWatch.Pdh' -as [type])) {
    Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $Racine 'PerfWatchNative.cs'))) -Language CSharp
}

# ---------------------------------------------------------------- utilitaires

function Write-Journal([string]$texte) {
    try { [IO.File]::AppendAllText($FichierJournal, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $texte`r`n", $Utf8) } catch {}
}

function Add-Ligne([string]$chemin, [string]$texte) {
    $octets = $Utf8.GetBytes($texte + "`n")
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $fs = [IO.File]::Open($chemin, 'Append', 'Write', 'ReadWrite')
            try { $fs.Write($octets, 0, $octets.Length) } finally { $fs.Dispose() }
            return
        } catch { Start-Sleep -Milliseconds 100 }
    }
}

function Read-Lignes([string]$chemin) {
    $liste = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path $chemin)) { return , $liste }
    $fs = [IO.File]::Open($chemin, 'Open', 'Read', 'ReadWrite')
    $sr = New-Object IO.StreamReader($fs, $Utf8)
    try { while ($null -ne ($l = $sr.ReadLine())) { if ($l.Length -gt 2) { $liste.Add($l) } } } finally { $sr.Dispose() }
    return , $liste
}

function Arrondi($v, [int]$d = 1) {
    if ($null -eq $v) { return $null }
    $x = [double]$v
    if ([double]::IsNaN($x) -or [double]::IsInfinity($x)) { return $null }
    return [math]::Round($x, $d)
}

function Test-SurveillanceActive {
    $m = $null
    if ([Threading.Mutex]::TryOpenExisting($NomMutex, [ref]$m)) { $m.Dispose(); return $true }
    return $false
}

function Get-VramMo {
    $max = 0
    try {
        Get-ChildItem 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            $v = $p.'HardwareInformation.qwMemorySize'
            if ($v -is [array]) { $v = $v[0] }
            if ($v -and ($v / 1MB) -gt $max) { $max = [int]($v / 1MB) }
        }
    } catch {}
    return $max
}

function Get-CarteDisques {
    # "C:" -> "CT2000BX500SSD1 (SSD)", à partir du numéro de disque physique
    $carte = @{}
    try {
        $phys = @{}
        Get-PhysicalDisk | ForEach-Object { $phys[[string]$_.DeviceId] = "$($_.FriendlyName) ($($_.MediaType))" }
        $lettres = @{}
        Get-Partition | Where-Object DriveLetter | ForEach-Object {
            $n = [string]$_.DiskNumber
            if (-not $lettres[$n]) { $lettres[$n] = @() }
            $lettres[$n] += "$($_.DriveLetter):"
        }
        foreach ($n in $phys.Keys) {
            $cle = if ($lettres[$n]) { ($lettres[$n] | Sort-Object) -join ' ' } else { "Disque $n" }
            $carte[$cle] = $phys[$n]
        }
    } catch {}
    return $carte
}

# ---------------------------------------------------------------- surveillance

$script:Episode = $null
$script:Anneau = New-Object System.Collections.Generic.List[object]
$script:Persist = @{}
$script:NbEpisodes = 0
$script:DernierEpisode = ''

$PersistanceRequise = @{
    Interruption = 1; Blocage = 1; FenetreFigee = 1; Signale = 1
    RAM = 2; Pagination = 2; Disque = 2; DPC = 2; Ports = 2
    CPU = 3; GPU = 3; VRAM = 3; Bridage = 3
}

function Get-Top($procs, [string]$prop, [int]$n, [double]$min) {
    $r = @()
    foreach ($p in ($procs | Where-Object { $_.$prop -ge $min } | Sort-Object $prop -Descending | Select-Object -First $n)) {
        $r += , @($p.Name, (Arrondi $p.$prop))
    }
    return , $r
}

function Format-Top($liste, [string]$unite, [int]$max = 5) {
    if ($null -eq $liste) { return '' }
    $parts = @()
    for ($i = 0; $i -lt [math]::Min($max, $liste.Count); $i++) { $parts += "$($liste[$i][0]) $($liste[$i][1])$unite" }
    return ($parts -join ', ')
}

function Get-Val($dict, $cle) {
    $v = 0.0
    if ($null -ne $dict -and $dict.TryGetValue($cle, [ref]$v)) { return $v }
    return $null
}

function Get-ProprietairesPorts {
    try {
        $noms = @{}; Get-Process | ForEach-Object { $noms[$_.Id] = $_.ProcessName }
        $r = @()
        foreach ($g in (Get-NetTCPConnection -ErrorAction SilentlyContinue | Group-Object OwningProcess | Sort-Object Count -Descending | Select-Object -First 5)) {
            $r += , @([string]$noms[[int]$g.Name], $g.Count)
        }
        return , $r
    } catch { return , @() }
}

function Get-Diagnostic($ep, $top) {
    $d = New-Object System.Collections.Generic.List[object]
    $c = $ep.conds
    $pk = $ep.pics
    $premier = { param($l) if ($l -and $l.Count -gt 0) { $l[0][0] } else { $null } }
    $ressource = $false

    if ($c.ContainsKey('RAM') -or $c.ContainsKey('Pagination')) {
        $ressource = $true
        $gros = Format-Top $top.ram ' Mo'
        $txt = "RAM utilisée jusqu'à $($pk.ram) %, mémoire engagée $($pk.cm) %, jusqu'à $($pk.pin) pages relues depuis le disque par seconde."
        if ($top.hf.Count -gt 0) { $txt += " Programmes qui attendaient le disque pour récupérer leur mémoire : $(Format-Top $top.hf ' /s')." }
        $d.Add([ordered]@{ niveau = 'critique'; cause = 'Mémoire vive insuffisante'
                detail = "$txt Plus gros consommateurs : $gros."
                conseil = "Quand la RAM est pleine, Windows déplace de la mémoire sur le disque et tout se fige le temps de la relire. Fermez les programmes gourmands listés (navigateur avec beaucoup d'onglets, Discord, jeux en arrière-plan). Si cela revient souvent, passer à 32 Go de RAM est la vraie solution. Laissez le fichier d'échange en gestion automatique." })
    }
    if ($c.ContainsKey('Disque')) {
        $ressource = $true
        $qui = & $premier $top.io
        $txt = "$($pk.disque) : activité $($pk.dact) %, temps de réponse jusqu'à $($pk.dlat) ms (normal : moins de 10 ms pour un SSD, 20 ms pour un disque dur)."
        if ($top.io.Count -gt 0) { $txt += " Programmes qui lisaient/écrivaient le plus : $(Format-Top $top.io ' Mo/s')." }
        $conseil = "Tout programme qui a besoin du disque attend son tour, d'où les freezes."
        switch -Regex ($qui) {
            '^MsMpEng$' { $conseil += " C'est l'antivirus Windows Defender qui analyse : planifiez l'analyse à une heure où vous n'utilisez pas le PC, ou excluez vos dossiers de jeux." }
            '^(SearchIndexer|SearchProtocolHost)$' { $conseil += " C'est l'indexation de recherche Windows : vous pouvez réduire les dossiers indexés (Paramètres > Recherche dans Windows)." }
            '^(TiWorker|TrustedInstaller|svchost|wuauclt|MoUsoCoreWorker)$' { $conseil += " Probablement Windows Update : laissez-le terminer, puis redémarrez." }
            '^(OneDrive|Dropbox|GoogleDriveFS)$' { $conseil += " C'est la synchronisation cloud : mettez-la en pause pendant que vous jouez/travaillez." }
            '^(steam|steamservice|EpicGamesLauncher|RiotClientServices|Battle\.net|upc)$' { $conseil += " C'est un lanceur de jeux qui met à jour : limitez ou planifiez ses téléchargements." }
            '^System$' { $conseil += " L'activité vient du noyau (souvent la pagination mémoire ou un pilote)." }
        }
        if ($pk.dlat -ge 500) { $conseil += " Une latence de plusieurs centaines de ms est anormale : vérifiez la santé du disque avec CrystalDiskInfo, et essayez un autre câble/port SATA." }
        if ($pk.disqueInfo -match 'HDD') { $conseil += " C'est un disque dur mécanique : il sature vite. Installez Windows et vos jeux sur le SSD." }
        $d.Add([ordered]@{ niveau = 'critique'; cause = "Disque saturé ($($pk.disque))"; detail = $txt; conseil = $conseil })
    }
    if ($c.ContainsKey('CPU')) {
        $ressource = $true
        $d.Add([ordered]@{ niveau = 'attention'; cause = 'Processeur saturé'
                detail = "Processeur à $($pk.cpu) %. Programmes les plus actifs : $(Format-Top $top.cpu ' %')."
                conseil = "Fermez ou mettez à jour le programme en tête de liste. Si c'est un service Windows (svchost, MsMpEng, TiWorker), c'est souvent ponctuel (mise à jour, analyse). Un processeur saturé en permanence sans raison peut aussi venir d'un logiciel malveillant (mineur) : faites une analyse antivirus." })
    }
    if ($c.ContainsKey('DPC')) {
        $ressource = $true
        $d.Add([ordered]@{ niveau = 'critique'; cause = 'Pilote matériel qui monopolise le processeur (DPC/interruptions)'
                detail = "Jusqu'à $($pk.dpc) % du processeur passés dans les pilotes (normal : moins de 2 %)."
                conseil = "Un pilote (carte graphique, réseau/Wi-Fi, audio, USB, chipset) bloque le système par à-coups. Lancez LatencyMon (gratuit) pendant que le problème se produit : il nomme le pilote fautif. Mettez à jour les pilotes chipset AMD/Intel, réseau et carte graphique." })
    }
    if ($c.ContainsKey('Bridage')) {
        $ressource = $true
        $d.Add([ordered]@{ niveau = 'critique'; cause = 'Processeur bridé (surchauffe ou alimentation)'
                detail = "Sous charge, le processeur ne tournait qu'à $($pk.perfMin) % de sa fréquence nominale."
                conseil = "Vérifiez les températures (HWiNFO), dépoussiérez le PC, contrôlez le ventirad et la pâte thermique. Mettez le mode d'alimentation sur « Performances équilibrées » ou « Performances élevées »." })
    }
    if ($c.ContainsKey('VRAM')) {
        $ressource = $true
        $d.Add([ordered]@{ niveau = 'attention'; cause = 'Mémoire de la carte graphique pleine'
                detail = "$($pk.gm) Mo de mémoire vidéo utilisés. Programmes qui utilisaient le GPU : $(Format-Top $top.gpu ' %')."
                conseil = "Baissez la qualité des textures dans le jeu, fermez les autres applications qui utilisent le GPU (navigateur, Discord avec accélération matérielle)." })
    }
    if ($c.ContainsKey('GPU')) {
        $d.Add([ordered]@{ niveau = 'info'; cause = 'Carte graphique au maximum'
                detail = "GPU à $($pk.gpu) %. Programmes : $(Format-Top $top.gpu ' %')."
                conseil = "Normal pendant un jeu. Si cela coïncide avec des saccades, baissez les réglages graphiques ou limitez les images par seconde." })
    }
    if ($c.ContainsKey('Ports')) {
        $ressource = $true
        $d.Add([ordered]@{ niveau = 'critique'; cause = 'Fuite de connexions réseau'
                detail = "$($pk.tcp) connexions TCP / $($pk.udp) UDP ouvertes. Programmes qui en ouvrent le plus : $(Format-Top $ep.ports ' connexions')."
                conseil = "Ce programme ouvre des connexions sans les refermer : mettez-le à jour ou désinstallez-le. Redémarrer libère les ports en attendant." })
    }
    if ($c.ContainsKey('FenetreFigee') -and -not $ressource) {
        $figes = ($ep.figes.Keys | Sort-Object) -join ', '
        $conseil = "Le reste du système fonctionnait normalement : c'est l'application elle-même qui bloque. Mettez-la à jour ou réinstallez-la."
        if ($figes -match 'explorer') { $conseil = "L'explorateur Windows bloque : souvent une extension (archiveur, cloud, antivirus tiers) ou un lecteur réseau/USB qui ne répond pas. Débranchez les périphériques de stockage inutiles et désinstallez les extensions récentes." }
        $d.Add([ordered]@{ niveau = 'attention'; cause = "Application qui ne répond plus ($figes)"; detail = "La fenêtre au premier plan ($figes) a cessé de répondre."; conseil = $conseil })
    }
    if ($c.ContainsKey('Blocage') -and -not $ressource) {
        $d.Add([ordered]@{ niveau = 'critique'; cause = 'Blocage du système sans surcharge visible'
                detail = "Windows a cessé de répondre pendant $($pk.hb) ms alors que processeur, mémoire et disques n'étaient pas saturés."
                conseil = "Ce type de gel vient presque toujours d'un pilote ou du matériel. Regardez les événements Windows associés à cet épisode dans le rapport. Pistes : réinstaller le pilote graphique (avec DDU), mettre à jour le BIOS et le pilote chipset, désactiver l'overclocking/XMP, tester la RAM (MemTest86), débrancher les périphériques USB récents, utiliser LatencyMon." })
    }
    if ($c.ContainsKey('Signale') -and $d.Count -eq 0) {
        $d.Add([ordered]@{ niveau = 'attention'; cause = 'Freeze signalé, rien d''anormal mesuré'
                detail = "Vous avez signalé un freeze, mais aucune ressource n'était saturée et Windows répondait normalement dans la minute précédente."
                conseil = "Si la souris continuait de bouger, le problème vient probablement de l'application utilisée (ou du réseau pour un jeu en ligne). Si tout l'écran était figé, la cause est matérielle ou liée au pilote graphique (l'image se fige alors que Windows tourne encore) : réinstallez le pilote graphique et vérifiez les températures." })
    }
    if ($c.ContainsKey('Interruption') -and $d.Count -eq 0) {
        $d.Add([ordered]@{ niveau = 'info'; cause = 'Mesures interrompues'
                detail = "Aucune mesure pendant $([int]($pk.hbInt / 1000)) s."
                conseil = "Normal après une mise en veille. Si le PC n'était pas en veille, c'est un blocage total : regardez les événements Windows de cette période." })
    }
    return , $d
}

function Close-Episode {
    $ep = $script:Episode
    if (-not $ep) { return }
    $script:Episode = $null
    $debutFenetre = $ep.debut.AddSeconds(-30)
    $fenetre = @($script:Anneau | Where-Object { $_.t -ge $debutFenetre -and $_.t -le $ep.fin.AddSeconds(1) })
    $n = [math]::Max(1, $fenetre.Count)
    $top = @{}
    foreach ($cat in 'cpu', 'io', 'hf', 'gpu') {
        $somme = @{}
        foreach ($e in $fenetre) { foreach ($p in $e.top[$cat]) { $somme[$p[0]] = [double]$somme[$p[0]] + [double]$p[1] } }
        $l = @()
        foreach ($kv in ($somme.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5)) {
            $v = Arrondi ($kv.Value / $n)
            $min = @{ cpu = 1; io = 0.5; hf = 5; gpu = 1 }[$cat]
            if ($v -ge $min) { $l += , @($kv.Key, $v) }
        }
        $top[$cat] = $l
    }
    $top['ram'] = @()
    if ($fenetre.Count -gt 0) { $top['ram'] = $fenetre[-1].top['ram'] }

    $types = @($ep.conds.Keys)
    $type = if ($types -contains 'Blocage' -or $types -contains 'FenetreFigee' -or $types -contains 'Signale') { 'Freeze' }
            elseif ($types.Count -eq 1 -and $types[0] -eq 'Interruption') { 'Interruption' }
            else { 'Surcharge' }
    $diag = Get-Diagnostic $ep $top
    $conds = [ordered]@{}
    foreach ($k in $ep.conds.Keys) { $conds[$k] = $ep.conds[$k].detail }
    $obj = [ordered]@{
        debut = $ep.debut.ToString('yyyy-MM-ddTHH:mm:ss')
        fin   = $ep.fin.ToString('yyyy-MM-ddTHH:mm:ss')
        duree = [int][math]::Max($Intervalle, ($ep.fin - $ep.debut).TotalSeconds + $Intervalle)
        type  = $type
        conds = $conds
        pics  = $ep.pics
        top   = $top
        diag  = $diag
    }
    Add-Ligne $FichierEpisodes ($obj | ConvertTo-Json -Compress -Depth 8)
    $script:NbEpisodes++
    $cause = if ($diag.Count -gt 0) { $diag[0].cause } else { ($types -join ', ') }
    $script:DernierEpisode = "$($ep.debut.ToString('HH:mm:ss')) $type - $cause"
    Write-Journal "Episode $type $($obj.debut) -> $($obj.fin) : $cause"
    if ($type -eq 'Freeze') { Show-Bulle 'PerfWatch : freeze analysé' $cause 'Warning' }
}

function Update-Pics($pk, $s) {
    foreach ($k in 'cpu', 'ram', 'cm', 'pin', 'dpc', 'gpu', 'gm', 'tcp', 'udp') { if ($s[$k] -gt $pk[$k]) { $pk[$k] = $s[$k] } }
    if ($s.hb -ge 120000) { if ($s.hb -gt $pk.hbInt) { $pk.hbInt = $s.hb } } elseif ($s.hb -gt $pk.hb) { $pk.hb = $s.hb }
    if ($null -ne $s.perf -and $s.cpu -ge 70 -and $s.perf -lt $pk.perfMin) { $pk.perfMin = $s.perf }
    foreach ($kv in $s.d.GetEnumerator()) {
        if ($kv.Value[1] -gt $pk.dlat -and $kv.Value[0] -ge 50) {
            $pk.dlat = $kv.Value[1]; $pk.dact = $kv.Value[0]; $pk.disque = $kv.Key; $pk.disqueInfo = [string]$script:CarteDisques[$kv.Key]
        }
    }
}

function Update-Episode($actives, $s, [datetime]$maintenant) {
    if ($actives.Count -gt 0) {
        if (-not $script:Episode) {
            # on recule du délai de confirmation pour dater le début réel du problème
            $recul = 0; foreach ($k in $actives.Keys) { $recul = [math]::Max($recul, ($PersistanceRequise[$k] - 1) * $Intervalle) }
            $debut = if ($actives.ContainsKey('Signale')) { $maintenant.AddSeconds(-60) } else { $maintenant.AddSeconds(-$recul) }
            $script:Episode = @{ debut = $debut; fin = $maintenant; conds = @{}; calme = 0; figes = @{}; ports = @()
                pics = [ordered]@{ cpu = 0; ram = 0; cm = 0; pin = 0; dpc = 0; gpu = 0; gm = 0; hb = 0; hbInt = 0; dact = 0; dlat = 0; disque = ''; disqueInfo = ''; perfMin = 999; tcp = 0; udp = 0 } }
            # freeze signalé après coup : on reprend les mesures de la minute précédente
            foreach ($e in $script:Anneau) {
                if ($e.t -lt $debut -or $e.t -ge $maintenant) { continue }
                Update-Pics $script:Episode.pics $e.s
                if ($e.a) { foreach ($k in $e.a.Keys) { if ($k -ne 'Signale') { $script:Episode.conds[$k] = @{ n = 1; detail = $e.a[$k] } } } }
                if ($e.s.hung) { $script:Episode.figes[$e.s.hung] = 1 }
            }
        }
        $ep = $script:Episode
        foreach ($k in $actives.Keys) {
            if ($ep.conds.ContainsKey($k)) { $ep.conds[$k].n++; $ep.conds[$k].detail = $actives[$k] }
            else { $ep.conds[$k] = @{ n = 1; detail = $actives[$k] } }
        }
        if ($s.hung) { $ep.figes[$s.hung] = 1 }
        if ($actives.ContainsKey('Ports') -and $ep.ports.Count -eq 0) { $ep.ports = Get-ProprietairesPorts }
        $ep.calme = 0
        $ep.fin = $maintenant
    } elseif ($script:Episode) {
        $script:Episode.calme++
    }
    $ep = $script:Episode
    if (-not $ep) { return }
    Update-Pics $ep.pics $s
    if ($ep.calme -ge 5 -or ($maintenant - $ep.debut).TotalMinutes -ge 10) { Close-Episode }
}

function Get-LignesEtat($s) {
    $lignes = New-Object System.Collections.Generic.List[object]
    $coul = { param($bad, $warn) if ($bad) { 'Red' } elseif ($warn) { 'Yellow' } else { 'Green' } }
    $lignes.Add(@(("Processeur  {0,5} %   pilotes (DPC/IRQ) {1} %   fréquence {2} %" -f $s.cpu, $s.dpc, $s.perf), (& $coul ($s.cpu -ge 95 -or $s.dpc -ge 8) ($s.cpu -ge 80))))
    $lignes.Add(@(("Mémoire     {0,5} %   {1:N1} Go libres   engagée {2} %   relue du disque {3} pages/s" -f $s.ram, ($s.av / 1024), $s.cm, $s.pin), (& $coul ($s.ram -ge 93 -or $s.cm -ge 92) ($s.ram -ge 85))))
    foreach ($kv in $s.d.GetEnumerator()) {
        $lignes.Add(@(("Disque {0,-10} activité {1,5} %   réponse {2,6} ms   {3} Mo/s" -f $kv.Key, $kv.Value[0], $kv.Value[1], $kv.Value[3]), (& $coul ($kv.Value[0] -ge 90 -and $kv.Value[1] -ge 50) ($kv.Value[0] -ge 70))))
    }
    $lignes.Add(@(("Carte graph.{0,5} %   mémoire vidéo {1} Mo" -f $s.gpu, $s.gm), (& $coul $false ($s.gpu -ge 97))))
    $lignes.Add(@(("Réseau      {0} connexions TCP, {1} UDP" -f $s.tcp, $s.udp), (& $coul ($s.tcp -ge 12000) ($s.tcp -ge 5000))))
    $lignes.Add(@(("Réactivité  retard max {0} ms{1}" -f $s.hb, $(if ($s.hung) { "   FENÊTRE FIGÉE : $($s.hung)" } else { '' })), (& $coul ($s.hb -ge 300 -or $s.hung) ($s.hb -ge 100))))
    $lignes.Add(@('', 'Gray'))
    $lignes.Add(@("Top processeur : $($s.tc)", 'Gray'))
    $lignes.Add(@("Top disque     : $($s.ti)", 'Gray'))
    $lignes.Add(@("Top mémoire    : $($s.tm)", 'Gray'))
    $lignes.Add(@('', 'Gray'))
    $etat = if ($script:Episode) { "ÉPISODE EN COURS : " + (($script:Episode.conds.Keys | Sort-Object) -join ', ') } else { 'Tout est normal' }
    $lignes.Add(@($etat, $(if ($script:Episode) { 'Red' } else { 'Green' })))
    $lignes.Add(@("Épisodes enregistrés : $($script:NbEpisodes)   dernier : $($script:DernierEpisode)", 'Gray'))
    return , $lignes
}

function Show-Etat($s) {
    $w = [math]::Max(60, [Console]::WindowWidth - 1)
    $ecoule = (Get-Date) - $script:Depart
    $lignes = New-Object System.Collections.Generic.List[object]
    $lignes.Add(@("PerfWatch - surveillance depuis $('{0:hh\:mm\:ss}' -f $ecoule)   [F] signaler un freeze  [R] rapport  [Q] quitter", 'Cyan'))
    $lignes.Add(@('', 'Gray'))
    foreach ($l in (Get-LignesEtat $s)) { $lignes.Add($l) }
    $lignes.Add(@("Données : $Dossier", 'DarkGray'))
    try {
        [Console]::SetCursorPosition(0, 0)
        foreach ($l in $lignes) {
            $t = [string]$l[0]
            if ($t.Length -gt $w) { $t = $t.Substring(0, $w) }
            Write-Host $t.PadRight($w) -ForegroundColor $l[1]
        }
        for ($i = 0; $i -lt 3; $i++) { Write-Host (' ' * $w) }
    } catch {}
}

function Initialize-Mesure {
    try { [Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'AboveNormal' } catch {}
    Remove-Item $FichierArret -ErrorAction SilentlyContinue
    Get-ChildItem $Dossier -Filter 'echantillons_*.jsonl' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-14) } | Remove-Item -ErrorAction SilentlyContinue

    $script:CarteDisques = Get-CarteDisques
    $script:RamTotaleMo = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB
    $script:VramMo = Get-VramMo
    $script:Reseau = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
    $script:Pdh = New-Object PerfWatch.Pdh
    $compteurs = [ordered]@{
        cpu = '\Processor(_Total)\% Processor Time'; dpc = '\Processor(_Total)\% DPC Time'; irq = '\Processor(_Total)\% Interrupt Time'
        perf = '\Processor Information(_Total)\% Processor Performance'
        av = '\Memory\Available MBytes'; cm = '\Memory\% Committed Bytes In Use'; pin = '\Memory\Pages Input/sec'
        didle = '\PhysicalDisk(*)\% Idle Time'; dlat = '\PhysicalDisk(*)\Avg. Disk sec/Transfer'
        dq = '\PhysicalDisk(*)\Current Disk Queue Length'; dbps = '\PhysicalDisk(*)\Disk Bytes/sec'
        gpu = '\GPU Engine(*)\Utilization Percentage'; gmem = '\GPU Adapter Memory(*)\Dedicated Usage'
    }
    foreach ($k in $compteurs.Keys) { $null = $script:Pdh.Add($k, $compteurs[$k]) }
    if ($script:Pdh.Failed.Count -gt 0) { Write-Journal "Compteurs indisponibles : $($script:Pdh.Failed -join ', ')" }
    $script:Pdh.Collect()
    $null = [PerfWatch.Procs]::Sample($null)
    [PerfWatch.Heartbeat]::Start()

    $script:TailleMarqueurs = if (Test-Path $FichierMarqueurs) { (Get-Item $FichierMarqueurs).Length } else { 0 }
    $script:SignalManuel = $false
    $script:Erreurs = 0
    $script:Depart = Get-Date
    $script:Chrono = [Diagnostics.Stopwatch]::StartNew()
}

# Une mesure complète : compteurs, processus, détection, épisodes. Renvoie l'échantillon (ou $null si erreur).
function Invoke-Mesure {
    try {
        $pdh = $script:Pdh
        $maintenant = Get-Date
        $pdh.Collect()
        $gpuPid = New-Object 'System.Collections.Generic.Dictionary[int,double]'
        $gpu = [PerfWatch.Pdh]::GpuSummary($pdh.Get('gpu'), $gpuPid)
        $procs = [PerfWatch.Procs]::Sample($gpuPid)
        $hb = [PerfWatch.Heartbeat]::TakeMax()
        $av = $pdh.One('av')
        $gm = 0; foreach ($v in $pdh.Get('gmem').Values) { if ($v -gt $gm) { $gm = $v } }

        $disques = [ordered]@{}
        $idle = $pdh.Get('didle'); $lat = $pdh.Get('dlat'); $dq = $pdh.Get('dq'); $dbps = $pdh.Get('dbps')
        foreach ($inst in ($idle.Keys | Sort-Object)) {
            if ($inst -eq '_Total') { continue }
            $nom = ($inst -replace '^\d+\s*', '').Trim()
            if (-not $nom) { $nom = "Disque $inst" }
            $disques[$nom] = @((Arrondi ([math]::Max(0, 100 - [math]::Min(100, (Get-Val $idle $inst))))), (Arrondi ((Get-Val $lat $inst) * 1000)), (Arrondi (Get-Val $dq $inst)), (Arrondi ((Get-Val $dbps $inst) / 1MB)))
        }

        $hung = $null
        try { $hung = [PerfWatch.Native]::HungForeground() } catch {}
        $tcp = 0; $udp = 0
        try { $tcp = $script:Reseau.GetActiveTcpConnections().Length; $udp = $script:Reseau.GetActiveUdpListeners().Length } catch {}

        $topCpu = Get-Top $procs 'Cpu' 10 0.5
        $topIo = Get-Top $procs 'IoMBs' 10 0.1
        $topHf = Get-Top $procs 'HardFaults' 10 1
        $topGpu = Get-Top $procs 'Gpu' 5 1
        $topRam = Get-Top $procs 'PrivMB' 5 0
        $ramTotal = if ($null -ne $av) { 100 - $av / $script:RamTotaleMo * 100 } else { $null }

        $s = [ordered]@{
            t = $maintenant.ToString('yyyy-MM-ddTHH:mm:ss')
            cpu = Arrondi ([math]::Min(100, $pdh.One('cpu'))); dpc = Arrondi ($pdh.One('dpc') + $pdh.One('irq')); perf = Arrondi ($pdh.One('perf')) 0
            ram = Arrondi $ramTotal; av = Arrondi $av 0; cm = Arrondi ($pdh.One('cm')); pin = Arrondi ($pdh.One('pin')) 0
            d = $disques
            gpu = Arrondi $gpu; gm = Arrondi ($gm / 1MB) 0
            tcp = $tcp; udp = $udp; hb = [int]$hb; hung = $hung
            tc = Format-Top $topCpu '%' 3
            ti = Format-Top $topIo ' Mo/s' 3
            tf = Format-Top $topHf '/s' 3
            tm = Format-Top $topRam ' Mo' 3
        }
        Add-Ligne (Join-Path $Dossier "echantillons_$($maintenant.ToString('yyyy-MM-dd')).jsonl") ($s | ConvertTo-Json -Compress -Depth 4)

        $script:Anneau.Add(@{ t = $maintenant; s = $s; top = @{ cpu = $topCpu; io = $topIo; hf = $topHf; gpu = $topGpu; ram = $topRam } })
        $maxAnneau = [int](180 / $Intervalle)
        while ($script:Anneau.Count -gt $maxAnneau) { $script:Anneau.RemoveAt(0) }

        # conditions anormales
        $brut = @{}
        if ($hb -ge 120000) { $brut.Interruption = "Aucune mesure pendant $([int]($hb / 1000)) s" }
        elseif ($hb -ge 300) { $brut.Blocage = "Windows n'a pas répondu pendant $hb ms" }
        if ($hung) { $brut.FenetreFigee = "$hung ne répond plus" }
        if ($s.cpu -ge 95) { $brut.CPU = "Processeur à $($s.cpu) %" }
        if ($s.ram -ge 93 -or $s.cm -ge 92) { $brut.RAM = "RAM $($s.ram) %, mémoire engagée $($s.cm) %" }
        if ($s.pin -ge 800 -and ($s.ram -ge 90 -or $s.cm -ge 90)) { $brut.Pagination = "$($s.pin) pages/s relues depuis le disque" }
        foreach ($kv in $disques.GetEnumerator()) {
            if ($kv.Value[0] -ge 90 -and $kv.Value[1] -ge 50) { $brut.Disque = "$($kv.Key) actif $($kv.Value[0]) %, réponse $($kv.Value[1]) ms" }
        }
        if ($s.dpc -ge 8) { $brut.DPC = "Pilotes : $($s.dpc) % du processeur" }
        if ($s.cpu -ge 70 -and $null -ne $s.perf -and $s.perf -gt 0 -and $s.perf -le 50) { $brut.Bridage = "Fréquence à $($s.perf) % sous charge" }
        if ($s.gpu -ge 97) { $brut.GPU = "GPU à $($s.gpu) %" }
        if ($script:VramMo -gt 0 -and $s.gm -ge 0.95 * $script:VramMo) { $brut.VRAM = "Mémoire vidéo $($s.gm)/$($script:VramMo) Mo" }
        if ($tcp -ge 12000 -or $udp -ge 12000) { $brut.Ports = "$tcp connexions TCP, $udp UDP" }
        $taille = if (Test-Path $FichierMarqueurs) { (Get-Item $FichierMarqueurs).Length } else { 0 }
        if ($taille -ne $script:TailleMarqueurs -or $script:SignalManuel) {
            $brut.Signale = 'Freeze signalé par l''utilisateur'
            $script:TailleMarqueurs = $taille; $script:SignalManuel = $false
            Write-Journal 'Freeze signalé'
        }
        $actives = @{}
        foreach ($k in @($script:Persist.Keys)) { if (-not $brut.ContainsKey($k)) { $script:Persist.Remove($k) } }
        foreach ($k in $brut.Keys) {
            $script:Persist[$k] = [int]$script:Persist[$k] + 1
            if ($script:Persist[$k] -ge $PersistanceRequise[$k]) { $actives[$k] = $brut[$k] }
        }
        $script:Anneau[$script:Anneau.Count - 1]['a'] = $actives
        Update-Episode $actives $s $maintenant
        $script:Erreurs = 0
        return $s
    } catch {
        $script:Erreurs++
        Write-Journal "Erreur : $($_.Exception.Message) ligne $($_.InvocationInfo.ScriptLineNumber)"
        return $null
    }
}

function Test-FinDemandee {
    if (Test-Path $FichierArret) { Remove-Item $FichierArret -ErrorAction SilentlyContinue; Write-Journal 'Arrêt demandé'; return $true }
    if ($DureeMax -gt 0 -and $script:Chrono.Elapsed.TotalSeconds -ge $DureeMax) { return $true }
    if ($script:Erreurs -ge 30) { Write-Journal 'Trop d''erreurs, arrêt'; return $true }
    return $false
}

function Start-RapportSepare([double]$h) {
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Mode Rapport -Heures $h"
}

# ---------------------------------------------------------------- icône de la barre des tâches

function New-IconeEtat([string]$couleur) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $brosse = New-Object System.Drawing.SolidBrush ([System.Drawing.ColorTranslator]::FromHtml($couleur))
    $g.FillEllipse($brosse, 1, 1, 30, 30)
    $stylo = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 3
    $stylo.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
    $points = [System.Drawing.Point[]]@(
        (New-Object System.Drawing.Point 5, 17), (New-Object System.Drawing.Point 11, 17), (New-Object System.Drawing.Point 14, 8),
        (New-Object System.Drawing.Point 18, 25), (New-Object System.Drawing.Point 21, 15), (New-Object System.Drawing.Point 27, 15))
    $g.DrawLines($stylo, $points)
    $g.Dispose(); $brosse.Dispose(); $stylo.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

function Show-Bulle([string]$titre, [string]$texte, [string]$type = 'Info') {
    try { if ($script:Icone) { $script:Icone.ShowBalloonTip(6000, $titre, $texte, [System.Windows.Forms.ToolTipIcon]::$type) } } catch {}
}

function Send-SignalFreeze {
    $script:SignalManuel = $true
    Show-Bulle 'PerfWatch' 'Freeze signalé : la minute précédente va être analysée.'
}

function Start-RapportBarre([double]$h) {
    Start-RapportSepare $h
    Show-Bulle 'PerfWatch' 'Rapport en préparation, il va s''ouvrir dans le navigateur.'
}

function Open-DernierRapport {
    $r = Get-ChildItem $Racine -Filter 'Rapport_PerfWatch_*.html' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($r) { Start-Process $r.FullName } else { Show-Bulle 'PerfWatch' 'Aucun rapport pour l''instant : choisissez « Générer le rapport ».' }
}

function Update-Tableau {
    $f = $script:Tableau
    if (-not $f -or $f.IsDisposed -or -not $f.Visible) { return }
    $rtb = $f.Tag
    $ecoule = (Get-Date) - $script:Depart
    $f.Text = "PerfWatch - tableau de bord (surveillance depuis $('{0:hh\:mm\:ss}' -f $ecoule))"
    $couleurs = @{ Red = '#ff6b6b'; Yellow = '#f5c04a'; Green = '#5fd38d'; Gray = '#b4bac4'; Cyan = '#6fc3f0'; DarkGray = '#7d8590' }
    $rtb.Clear()
    if ($script:DernierS) {
        foreach ($l in (Get-LignesEtat $script:DernierS)) {
            $rtb.SelectionColor = [System.Drawing.ColorTranslator]::FromHtml($couleurs[[string]$l[1]])
            $rtb.AppendText([string]$l[0] + "`n")
        }
    } else { $rtb.AppendText('Première mesure en cours...') }
}

function New-Bouton([string]$texte, [scriptblock]$action) {
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $texte; $btn.AutoSize = $true; $btn.FlatStyle = 'Flat'; $btn.ForeColor = [System.Drawing.Color]::White
    $btn.Margin = New-Object System.Windows.Forms.Padding 4
    $btn.add_Click($action)
    return $btn
}

function Show-Tableau {
    if ($script:Tableau -and -not $script:Tableau.IsDisposed) {
        $script:Tableau.Show(); $script:Tableau.WindowState = 'Normal'; $script:Tableau.Activate(); return
    }
    $f = New-Object System.Windows.Forms.Form
    $f.Size = New-Object System.Drawing.Size 880, 470
    $f.StartPosition = 'CenterScreen'
    $f.Icon = $script:Icones.ok
    $f.BackColor = [System.Drawing.ColorTranslator]::FromHtml('#1d2129')
    $rtb = New-Object System.Windows.Forms.RichTextBox
    $rtb.Dock = 'Fill'; $rtb.ReadOnly = $true; $rtb.BorderStyle = 'None'; $rtb.WordWrap = $false
    $rtb.BackColor = $f.BackColor; $rtb.ForeColor = [System.Drawing.Color]::Gainsboro
    $rtb.Font = New-Object System.Drawing.Font 'Consolas', 11
    $barre = New-Object System.Windows.Forms.FlowLayoutPanel
    $barre.Dock = 'Bottom'; $barre.Height = 48; $barre.Padding = New-Object System.Windows.Forms.Padding 6
    $barre.BackColor = [System.Drawing.ColorTranslator]::FromHtml('#14171d')
    $barre.Controls.Add((New-Bouton 'Signaler un freeze' { try { Send-SignalFreeze } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }))
    $barre.Controls.Add((New-Bouton 'Générer le rapport (24 h)' { try { Start-RapportBarre 24 } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }))
    $barre.Controls.Add((New-Bouton 'Ouvrir le dernier rapport' { try { Open-DernierRapport } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }))
    $barre.Controls.Add((New-Bouton 'Fermer' { try { $script:Tableau.Close() } catch {} }))
    $f.Controls.Add($rtb); $f.Controls.Add($barre)
    $f.Tag = $rtb
    $f.add_FormClosed({ $script:Tableau = $null })
    $script:Tableau = $f
    $f.Show()
    Update-Tableau
}

function Add-EntreeMenu($menu, [string]$texte, [scriptblock]$action) {
    $item = New-Object System.Windows.Forms.ToolStripMenuItem $texte
    $item.add_Click($action)
    $null = $menu.Items.Add($item)
    return $item
}

function Start-Barre {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $script:Icones = @{ ok = (New-IconeEtat '#2e8a4e'); surcharge = (New-IconeEtat '#d98a00'); freeze = (New-IconeEtat '#c8322f') }
    $script:EtatIcone = 'ok'

    $icone = New-Object System.Windows.Forms.NotifyIcon
    $icone.Icon = $script:Icones.ok
    $icone.Text = 'PerfWatch - démarrage...'
    $script:Icone = $icone

    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $premier = Add-EntreeMenu $menu 'Ouvrir le tableau de bord' { try { Show-Tableau } catch { Write-Journal "Erreur tableau : $($_.Exception.Message)" } }
    $premier.Font = New-Object System.Drawing.Font $menu.Font, ([System.Drawing.FontStyle]::Bold)
    $null = Add-EntreeMenu $menu 'Signaler un freeze' { try { Send-SignalFreeze } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }
    $null = $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $null = Add-EntreeMenu $menu 'Générer le rapport (24 h)' { try { Start-RapportBarre 24 } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }
    $null = Add-EntreeMenu $menu 'Générer le rapport (7 jours)' { try { Start-RapportBarre 168 } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }
    $null = Add-EntreeMenu $menu 'Ouvrir le dernier rapport' { try { Open-DernierRapport } catch { Write-Journal "Erreur : $($_.Exception.Message)" } }
    $null = Add-EntreeMenu $menu 'Ouvrir le dossier PerfWatch' { try { Start-Process explorer.exe $Racine } catch {} }
    $null = $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $null = Add-EntreeMenu $menu 'Arrêter la surveillance' { $script:Contexte.ExitThread() }
    $icone.ContextMenuStrip = $menu
    $icone.add_MouseDoubleClick({ try { Show-Tableau } catch { Write-Journal "Erreur tableau : $($_.Exception.Message)" } })
    $icone.Visible = $true

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = $Intervalle * 1000
    $timer.add_Tick({
        try {
            if (Test-FinDemandee) { $script:Contexte.ExitThread(); return }
            $s = Invoke-Mesure
            if (-not $s) { return }
            $script:DernierS = $s
            $etat = 'ok'
            if ($script:Episode) {
                $k = @($script:Episode.conds.Keys)
                $etat = if ($k -contains 'Blocage' -or $k -contains 'FenetreFigee' -or $k -contains 'Signale') { 'freeze' } else { 'surcharge' }
            }
            if ($etat -ne $script:EtatIcone) { $script:Icone.Icon = $script:Icones[$etat]; $script:EtatIcone = $etat }
            $resume = @{ ok = 'tout va bien'; surcharge = 'surcharge en cours'; freeze = 'FREEZE en cours' }[$etat]
            $txt = "PerfWatch : $resume`nCPU $([int]$s.cpu)% RAM $([int]$s.ram)% GPU $([int]$s.gpu)% - $($script:NbEpisodes) épisodes"
            if ($txt.Length -gt 63) { $txt = $txt.Substring(0, 63) }
            $script:Icone.Text = $txt
            Update-Tableau
        } catch { Write-Journal "Erreur icône : $($_.Exception.Message)" }
    })
    $timer.Start()
    Show-Bulle 'PerfWatch' 'Surveillance active. Clic droit sur l''icône pour signaler un freeze ou générer le rapport.'

    $script:Contexte = New-Object System.Windows.Forms.ApplicationContext
    [System.Windows.Forms.Application]::Run($script:Contexte)

    $timer.Stop(); $timer.Dispose()
    if ($script:Tableau -and -not $script:Tableau.IsDisposed) { $script:Tableau.Dispose() }
    $icone.Visible = $false; $icone.Dispose(); $script:Icone = $null
}

function Start-Surveillance {
    $cree = $false
    $mutex = New-Object System.Threading.Mutex($true, $NomMutex, [ref]$cree)
    if (-not $cree) {
        if (-not $Silencieux) { Write-Host 'La surveillance tourne déjà (autre fenêtre ou arrière-plan).' -ForegroundColor Yellow }
        return
    }
    $avecIcone = $Silencieux -and -not $SansIcone
    Write-Journal "Démarrage de la surveillance (intervalle $Intervalle s, silencieux=$Silencieux, icône=$avecIcone)"
    try {
        Initialize-Mesure
        if ($avecIcone) { Start-Barre; return }
        if (-not $Silencieux) {
            [PerfWatch.Native]::DisableQuickEdit()
            try { [Console]::TreatControlCAsInput = $true; [Console]::CursorVisible = $false } catch {}
            Clear-Host
        }
        $tick = 0
        while ($true) {
            # attente jusqu'au prochain échantillon, en surveillant le clavier
            $tick++
            $cible = $tick * $Intervalle * 1000
            while ($script:Chrono.ElapsedMilliseconds -lt $cible) {
                Start-Sleep -Milliseconds ([math]::Min(100, [math]::Max(1, $cible - $script:Chrono.ElapsedMilliseconds)))
                if (-not $Silencieux) {
                    try {
                        while ([Console]::KeyAvailable) {
                            $key = [Console]::ReadKey($true)
                            $quitter = ($key.Key -eq 'Q') -or ($key.Key -eq 'Escape') -or ($key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control))
                            if ($quitter) { return }
                            if ($key.Key -eq 'F') { $script:SignalManuel = $true }
                            if ($key.Key -eq 'R') { Start-RapportSepare $Heures }
                        }
                    } catch {}
                }
            }
            # si on a pris beaucoup de retard (veille), on recale le compteur
            if ($script:Chrono.ElapsedMilliseconds - $cible -gt 5000) { $tick = [math]::Floor($script:Chrono.ElapsedMilliseconds / ($Intervalle * 1000)) }
            if (Test-FinDemandee) { return }
            $s = Invoke-Mesure
            if ($s -and -not $Silencieux) { Show-Etat $s }
        }
    } finally {
        [PerfWatch.Heartbeat]::Stop()
        Close-Episode
        try { [Console]::TreatControlCAsInput = $false; [Console]::CursorVisible = $true } catch {}
        Write-Journal 'Fin de la surveillance'
        $mutex.ReleaseMutex(); $mutex.Dispose()
    }
}

# ---------------------------------------------------------------- état du système et journaux

function Get-EtatSysteme([datetime]$debutPeriode) {
    $constats = New-Object System.Collections.Generic.List[object]
    $ajout = { param($niveau, $titre, $detail, $conseil) $constats.Add([ordered]@{ niveau = $niveau; titre = $titre; detail = $detail; conseil = $conseil }) }
    $infos = New-Object System.Collections.Generic.List[object]
    $depuis = (Get-Date).AddDays(-30)
    $correl = New-Object System.Collections.Generic.List[object]

    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $ramGo = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    $uptime = (Get-Date) - $os.LastBootUpTime
    $version = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).DisplayVersion
    $infos.Add(@('Windows', "$($os.Caption) $version (build $($os.BuildNumber))"))
    $infos.Add(@('Processeur', "$($cpu.Name.Trim()) ($($cpu.NumberOfCores) cœurs / $($cpu.NumberOfLogicalProcessors) threads)"))
    $infos.Add(@('Mémoire vive', "$ramGo Go"))
    $infos.Add(@('Allumé depuis', ('{0} j {1} h {2} min' -f $uptime.Days, $uptime.Hours, $uptime.Minutes)))

    $gpus = @(Get-CimInstance Win32_VideoController)
    foreach ($g in $gpus) {
        $age = if ($g.DriverDate) { [int]((Get-Date) - $g.DriverDate).TotalDays } else { $null }
        $infos.Add(@('Carte graphique', "$($g.Name) - pilote $($g.DriverVersion) du $(if ($g.DriverDate) { $g.DriverDate.ToString('dd/MM/yyyy') })"))
        if ($age -gt 365 -and $g.Name -notmatch 'Basic|Virtual|Parsec|Remote') {
            & $ajout 'attention' "Pilote graphique ancien ($($g.Name))" "Le pilote date de $age jours." "Installez le dernier pilote depuis le site du fabricant (NVIDIA / AMD / Intel)."
        }
    }
    $vram = Get-VramMo
    if ($vram) { $infos.Add(@('Mémoire vidéo', "$vram Mo")) }

    if ($uptime.TotalDays -ge 7) {
        & $ajout 'attention' "PC non redémarré depuis $($uptime.Days) jours" "Avec le « démarrage rapide » de Windows, Arrêter ne remet pas le système à zéro : fuites mémoire et pilotes instables s'accumulent." "Faites Démarrer > Redémarrer (et non Arrêter) au moins une fois par semaine."
    }
    if ($ramGo -lt 7.5) { & $ajout 'critique' "Peu de mémoire vive ($ramGo Go)" "Moins de 8 Go ne suffit plus pour Windows 11 avec un navigateur et un jeu." "Ajoutez de la RAM." }
    elseif ($ramGo -lt 15) { & $ajout 'attention' "Mémoire vive limitée ($ramGo Go)" "Avec un navigateur, Discord et un jeu ouverts, la RAM peut saturer." "Fermez les programmes inutiles pendant les jeux, ou passez à 16 Go." }

    try {
        $groupes = Get-Process | Group-Object ProcessName | ForEach-Object { [pscustomobject]@{ Nom = $_.Name; Mo = [int](($_.Group | Measure-Object PrivateMemorySize64 -Sum).Sum / 1MB) } } | Sort-Object Mo -Descending | Select-Object -First 6
        $infos.Add(@('Plus gros consommateurs de RAM (maintenant)', (($groupes | ForEach-Object { "$($_.Nom) $($_.Mo) Mo" }) -join ', ')))
        $engage = [math]::Round(($os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / $os.TotalVirtualMemorySize * 100)
        $infos.Add(@('Mémoire engagée (maintenant)', "$engage % de $([math]::Round($os.TotalVirtualMemorySize / 1MB, 1)) Go"))
    } catch {}

    if (-not $cs.AutomaticManagedPagefile) {
        $pf = @(Get-CimInstance Win32_PageFileUsage)
        if ($pf.Count -eq 0) { & $ajout 'critique' 'Aucun fichier d''échange' "Sans fichier d'échange, quand la RAM est pleine les programmes plantent ou le PC se fige." "Panneau de configuration > Système > Paramètres avancés > Performances > Mémoire virtuelle : cochez « Gestion automatique »." }
        else { & $ajout 'info' 'Fichier d''échange configuré manuellement' "Taille : $(($pf | ForEach-Object { "$($_.Name) $($_.AllocatedBaseSize) Mo" }) -join ', ')." "La gestion automatique est généralement préférable." }
    }

    # disques
    $carte = Get-CarteDisques
    foreach ($k in ($carte.Keys | Sort-Object)) { $infos.Add(@("Disque $k", $carte[$k])) }
    try {
        foreach ($pd in Get-PhysicalDisk) {
            if ($pd.HealthStatus -ne 'Healthy') { & $ajout 'critique' "Disque en mauvaise santé : $($pd.FriendlyName)" "État signalé par Windows : $($pd.HealthStatus) / $($pd.OperationalStatus)." "Sauvegardez vos données immédiatement et remplacez ce disque." }
        }
        $sys = Get-Partition -DriveLetter ($env:SystemDrive.TrimEnd(':')) | Get-Disk
        $sysPd = Get-PhysicalDisk | Where-Object { [string]$_.DeviceId -eq [string]$sys.Number }
        if ($sysPd.MediaType -eq 'HDD') { & $ajout 'critique' 'Windows est installé sur un disque dur mécanique' "$($sysPd.FriendlyName) : un disque dur est 50 à 100 fois plus lent qu'un SSD pour les accès aléatoires, ce qui provoque des blocages fréquents." "Installez Windows sur un SSD." }
        if ($sysPd.FriendlyName -match 'BX500|QVO|A400|SU630|P1 |P3 |660p|670p|NV1|NV2|QLC') {
            & $ajout 'info' "SSD système d'entrée de gamme ($($sysPd.FriendlyName))" "Ce modèle n'a pas de mémoire cache DRAM ou utilise de la mémoire QLC : après quelques Go d'écriture continue (installation, mise à jour de jeu), il peut devenir plus lent qu'un disque dur pendant un moment, ce qui fige le système." "Si la surveillance montre des épisodes « Disque saturé » sur ce disque, c'est la cause probable. Évitez les gros téléchargements pendant que vous jouez ; à terme, un SSD NVMe avec DRAM règle le problème."
        }
    } catch {}
    foreach ($v in (Get-Volume | Where-Object { $_.DriveLetter -and $_.Size -gt 20GB })) {
        $libre = $v.SizeRemaining / $v.Size * 100
        $txt = "{0}: {1:N0} Go libres sur {2:N0} Go ({3:N0} %)" -f $v.DriveLetter, ($v.SizeRemaining / 1GB), ($v.Size / 1GB), $libre
        if ("$($v.DriveLetter):" -eq $env:SystemDrive -and ($libre -lt 10 -or $v.SizeRemaining -lt 20GB)) { & $ajout 'critique' "Disque système presque plein" $txt "Libérez de l'espace (Paramètres > Stockage > Nettoyage). Un SSD presque plein ralentit fortement." }
        elseif ($libre -lt 5) { & $ajout 'attention' "Volume $($v.DriveLetter): presque plein" $txt "Libérez de l'espace." }
    }

    # alimentation
    try {
        $plan = (powercfg /getactivescheme) -join ' '
        if ($plan -match 'a1841308-3541-4fab-bc81-f71556f20b4a') { & $ajout 'attention' 'Mode d''alimentation « Économie d''énergie »' 'Le processeur est bridé en permanence.' 'Choisissez « Utilisation normale » ou « Performances élevées » dans les options d''alimentation.' }
        if ($plan -match '\((.+)\)') { $infos.Add(@('Mode d''alimentation', $Matches[1])) }
    } catch {}

    # antivirus et démarrage
    try {
        $av = @(Get-CimInstance -Namespace root/SecurityCenter2 AntiVirusProduct -ErrorAction Stop | ForEach-Object { $_.displayName } | Sort-Object -Unique)
        $infos.Add(@('Antivirus', ($av -join ', ')))
        if (@($av | Where-Object { $_ -notmatch 'Defender' }).Count -ge 2) { & $ajout 'attention' 'Plusieurs antivirus installés' ($av -join ', ') 'Deux antivirus actifs se gênent et ralentissent fortement les disques. N''en gardez qu''un.' }
    } catch {}
    try {
        $demarrage = @(Get-CimInstance Win32_StartupCommand)
        $infos.Add(@('Programmes au démarrage', ("$($demarrage.Count) : " + (($demarrage | ForEach-Object { if ($_.Caption) { $_.Caption } else { Split-Path -Leaf ($_.Command -replace '"', '' -replace '\s+-.*$', '') } } | Sort-Object -Unique) -join ', '))))
        if ($demarrage.Count -ge 15) { & $ajout 'info' "$($demarrage.Count) programmes se lancent au démarrage" 'Chacun consomme de la mémoire et du processeur en arrière-plan.' 'Désactivez ceux qui sont inutiles : Gestionnaire des tâches > Applications de démarrage.' }
    } catch {}
    try {
        $wsh = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\WindowsSelfHost\Applicability' -ErrorAction SilentlyContinue
        if ($wsh -and $wsh.BranchName) { & $ajout 'attention' 'Version préliminaire de Windows (Insider)' "Canal : $($wsh.BranchName)." 'Les versions Insider contiennent des bugs, y compris de performance. Repassez sur une version stable si les freezes persistent.' }
    } catch {}

    # ---- journaux d'événements
    $regles = @(
        @{ p = @('Microsoft-Windows-WHEA-Logger'); ids = $null; cat = 'Erreurs matérielles (WHEA)'; niv = 'critique'
            expl = 'Le processeur, la mémoire vive ou un bus PCIe a signalé une erreur matérielle.'
            conseil = 'Désactivez tout overclocking, y compris le profil XMP/DOCP de la RAM dans le BIOS, et testez la RAM avec MemTest86. Vérifiez les températures et mettez à jour le BIOS.' },
        @{ p = @('Microsoft-Windows-Kernel-Power'); ids = @(41); cat = 'Arrêts brutaux'; niv = 'critique'
            expl = 'Le PC a redémarré sans s''être arrêté proprement : freeze total suivi d''un appui sur le bouton, coupure de courant ou plantage.'
            conseil = 'Si c''était un freeze total, la cause est matérielle ou liée à un pilote : alimentation, surchauffe, RAM, pilote graphique.' },
        @{ p = @('BugCheck'); ids = @(1001); cat = 'Écrans bleus'; niv = 'critique'
            expl = 'Windows a planté (écran bleu).'
            conseil = 'Le code d''arrêt indique la cause : analysez le fichier dump avec WhoCrashed ou BlueScreenView.' },
        @{ p = @('Display', 'nvlddmkm', 'amdkmdag', 'amdwddmg', 'igfx', 'igfxn'); ids = $null; cat = 'Pilote graphique'; niv = 'critique'
            expl = 'Le pilote de la carte graphique a cessé de répondre (écran figé ou noir quelques secondes, puis reprise).'
            conseil = 'Réinstallez proprement le pilote (DDU en mode sans échec, puis dernier pilote du fabricant). Vérifiez la température de la carte et son alimentation (câbles PCIe bien branchés).' },
        @{ p = @('disk', 'stornvme', 'storahci', 'iaStorA', 'iaStorAC', 'iaStorAVC', 'volmgr', 'amd_sata', 'amdsata'); ids = @(7, 11, 51, 129, 153, 157, 161); cat = 'Erreurs de disque'; niv = 'critique'
            expl = 'Un disque n''a pas répondu à temps ou a renvoyé des erreurs. Pendant ce temps, tout ce qui l''attend est figé (souvent plusieurs secondes).'
            conseil = 'Vérifiez la santé du disque avec CrystalDiskInfo, changez le câble SATA ou de port, mettez à jour le firmware du SSD et le pilote chipset.' },
        @{ p = @('Ntfs'); ids = @(55, 98, 137, 140); cat = 'Système de fichiers endommagé'; niv = 'critique'
            expl = 'Windows a détecté des incohérences sur un disque.'
            conseil = 'Lancez « chkdsk C: /f » dans une invite de commandes administrateur puis redémarrez.' },
        @{ p = @('Microsoft-Windows-Kernel-Processor-Power'); ids = @(37); cat = 'Processeur bridé par le BIOS'; niv = 'attention'
            expl = 'Le firmware a limité la fréquence du processeur (souvent surchauffe ou limite d''alimentation).'
            conseil = 'Vérifiez les températures (HWiNFO), dépoussiérez le PC et contrôlez le refroidissement.' },
        @{ p = @('Microsoft-Windows-Resource-Exhaustion-Detector'); ids = @(2004); cat = 'Mémoire virtuelle épuisée'; niv = 'critique'
            expl = 'Windows a manqué de mémoire. Le message indique quels programmes en utilisaient le plus.'
            conseil = 'Fermez les programmes gourmands, laissez le fichier d''échange en automatique, ajoutez de la RAM si cela se répète.' },
        @{ p = @('Tcpip'); ids = @(4227, 4231, 4266); cat = 'Ports réseau épuisés'; niv = 'attention'
            expl = 'Un programme ouvre des connexions réseau sans les refermer. Quand il n''en reste plus, internet et certaines applications se bloquent.'
            conseil = 'La surveillance nomme le programme responsable quand cela se reproduit. Redémarrer libère les ports.' },
        @{ p = @('Service Control Manager'); ids = @(7031, 7034); cat = 'Services Windows plantés'; niv = 'info'
            expl = 'Un ou plusieurs services se sont arrêtés de façon inattendue.'
            conseil = 'Généralement sans conséquence, sauf s''il s''agit toujours du même service.' }
    )
    $tousFournisseurs = @($regles | ForEach-Object { $_.p }) | Sort-Object -Unique
    $evts = @()
    try { $evts = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $tousFournisseurs; StartTime = $depuis } -ErrorAction SilentlyContinue) } catch {}
    foreach ($r in $regles) {
        $sel = @($evts | Where-Object { ($r.p -contains $_.ProviderName) -and ($(if ($r.ids) { $r.ids -contains $_.Id } else { $_.Level -le 3 })) })
        if ($sel.Count -eq 0) { continue }
        $exemple = ($sel[0].Message -split "`n")[0].Trim()
        if ($exemple.Length -gt 220) { $exemple = $exemple.Substring(0, 220) + '…' }
        & $ajout $r.niv "$($r.cat) : $($sel.Count) en 30 jours" "$($r.expl) Dernier : $($sel[0].TimeCreated.ToString('dd/MM HH:mm')) - « $exemple »" $r.conseil
        if ($r.niv -ne 'info') {
            foreach ($e in $sel) { if ($e.TimeCreated -ge $debutPeriode.AddMinutes(-10)) { $correl.Add([ordered]@{ t = $e.TimeCreated.ToString('yyyy-MM-ddTHH:mm:ss'); txt = "$($r.cat) ($($e.ProviderName) $($e.Id))" }) } }
        }
    }

    # applications figées / plantées
    try {
        $hangs = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Hang'; Id = 1002; StartTime = $depuis } -ErrorAction SilentlyContinue)
        if ($hangs.Count -gt 0) {
            $g = $hangs | Group-Object { $_.Properties[0].Value } | Sort-Object Count -Descending | Select-Object -First 6
            & $ajout $(if ($hangs.Count -ge 5) { 'attention' } else { 'info' }) "Applications qui ont cessé de répondre : $($hangs.Count) en 30 jours" (($g | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', ') 'Si c''est toujours la même application, mettez-la à jour ou réinstallez-la. Si ce sont des applications très différentes, la cause est plutôt le système (disque, mémoire, pilote).'
            foreach ($e in $hangs) { if ($e.TimeCreated -ge $debutPeriode) { $correl.Add([ordered]@{ t = $e.TimeCreated.ToString('yyyy-MM-ddTHH:mm:ss'); txt = "Application figée : $($e.Properties[0].Value)" }) } }
        }
        $crash = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $depuis } -ErrorAction SilentlyContinue | Where-Object { $_.Properties[0].Value -match '\.exe$' })
        if ($crash.Count -gt 0) {
            $g = $crash | Group-Object { $_.Properties[0].Value } | Sort-Object Count -Descending | Select-Object -First 6
            $det = ($g | ForEach-Object { $mod = ($_.Group | Group-Object { $_.Properties[3].Value } | Sort-Object Count -Descending | Select-Object -First 1).Name; "$($_.Name) ($($_.Count) fois, module $mod)" }) -join ', '
            & $ajout $(if ($crash.Count -ge 20) { 'attention' } else { 'info' }) "Applications plantées : $($crash.Count) en 30 jours" $det 'Un plantage répété dans le même module pointe vers ce module : un module « _unloaded » ou d''un logiciel tiers (overlay, macro souris, enregistreur) qui s''injecte dans le jeu est souvent en cause. Désactivez les overlays et logiciels d''injection, ou réinstallez l''application.'
        }
    } catch {}

    # rapports noyau (blocages GPU, USB, verrous) : on compte les rapports distincts, pas les renvois
    $codes = @{
        '141' = 'Carte graphique bloquée puis réinitialisée par Windows'; '117' = 'Pilote graphique bloqué (délai dépassé)'; '116' = 'Pilote graphique bloqué puis relancé'
        '193' = 'Erreur du noyau graphique'; '144' = 'Contrôleur USB 3 en erreur'; '1cc' = 'Verrou système tenu trop longtemps (blocage noyau)'; '1d4' = 'Verrou système tenu trop longtemps'
        '15f' = 'Problème d''alimentation de bus PCIe'; '13a' = 'Corruption mémoire du noyau'
    }
    $rapports = @()
    foreach ($d in 'C:\ProgramData\Microsoft\Windows\WER\ReportQueue', 'C:\ProgramData\Microsoft\Windows\WER\ReportArchive') {
        $rapports += @(Get-ChildItem $d -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^Kernel_([0-9a-f]+)_' -and $Matches[1] -ne '0' } | ForEach-Object { $null = $_.Name -match '^Kernel_([0-9a-f]+)_'; [pscustomobject]@{ Code = $Matches[1]; T = $_.CreationTime } })
    }
    foreach ($g in ($rapports | Group-Object Code)) {
        $lib = if ($codes[$g.Name]) { $codes[$g.Name] } else { "Rapport noyau 0x$($g.Name)" }
        $tri = $g.Group | Sort-Object T
        $dernier = $tri[-1].T
        $recents = @($tri | Where-Object { $_.T -ge $depuis }).Count
        $plage = if ($tri[0].T.Date -eq $dernier.Date) { "le $($dernier.ToString('dd/MM/yyyy'))" } else { "entre le $($tri[0].T.ToString('dd/MM/yyyy')) et le $($dernier.ToString('dd/MM/yyyy'))" }
        $gpu = $g.Name -in '141', '117', '116', '193'
        $conseil = if ($gpu) { 'Le GPU a cessé de répondre (l''image se fige quelques secondes). Réinstallez le pilote graphique avec DDU, vérifiez la température de la carte et ses câbles d''alimentation, désactivez un éventuel overclocking du GPU.' }
                   elseif ($g.Name -eq '144') { 'Débranchez les périphériques USB 3 / hubs un par un pour trouver le fautif, et mettez à jour le pilote chipset.' }
                   else { 'Mettez à jour le pilote chipset, le BIOS et les pilotes de périphériques récents.' }
        if ($recents -gt 0) {
            & $ajout 'critique' "$lib : $recents fois en 30 jours" "$($g.Count) rapports au total $plage." $conseil
        } else {
            & $ajout 'info' "Historique : $lib ($($g.Count) fois)" "Uniquement $plage, plus rien depuis. Windows renvoie ces vieux rapports en boucle dans le journal (d'où des milliers d'événements « LiveKernelEvent »), ce n'est pas un problème actuel." "Rien à faire si les freezes actuels n'ont pas la même cause. Vous pouvez vider ces rapports dans Panneau de configuration > Sécurité et maintenance > Maintenance > Afficher l'historique de fiabilité."
        }
        foreach ($x in $tri) { if ($x.T -ge $debutPeriode.AddMinutes(-10)) { $correl.Add([ordered]@{ t = $x.T.ToString('yyyy-MM-ddTHH:mm:ss'); txt = $lib }) } }
    }

    $infos.Add(@('Température', 'Non mesurable par Windows sans logiciel dédié : utilisez HWiNFO (gratuit) pour vérifier processeur et carte graphique sous charge.'))
    $ordre = @{ critique = 0; attention = 1; info = 2 }
    $tri = @($constats | Sort-Object { $ordre[$_.niveau] })
    return @{ infos = $infos; constats = $tri; correl = $correl; disques = $carte }
}

# ---------------------------------------------------------------- rapport

function New-Rapport {
    $fin = Get-Date
    $debut = $fin.AddHours(-$Heures)
    $debutStr = $debut.ToString('yyyy-MM-ddTHH:mm:ss')
    Write-Host "Préparation du rapport ($Heures dernières heures)..." -ForegroundColor Cyan

    $lignes = New-Object System.Collections.Generic.List[string]
    Get-ChildItem $Dossier -Filter 'echantillons_*.jsonl' | Sort-Object Name | Where-Object { $_.BaseName.Substring(13) -ge $debut.ToString('yyyy-MM-dd') } | ForEach-Object {
        foreach ($l in (Read-Lignes $_.FullName)) { if ($l.Length -gt 26 -and $l.Substring(6, 19) -ge $debutStr -and $l.EndsWith('}')) { $lignes.Add($l) } }
    }
    $episodes = @()
    foreach ($l in (Read-Lignes $FichierEpisodes)) {
        try { $e = $l | ConvertFrom-Json; if ($e.debut -ge $debutStr) { $episodes += $e } } catch {}
    }
    Write-Host "  $($lignes.Count) mesures, $($episodes.Count) épisodes. Analyse des journaux Windows..." -ForegroundColor Gray
    $etat = Get-EtatSysteme $debut

    # événements Windows proches de chaque épisode
    foreach ($e in $episodes) {
        $a = ([datetime]$e.debut).AddMinutes(-2).ToString('yyyy-MM-ddTHH:mm:ss')
        $b = ([datetime]$e.fin).AddMinutes(1).ToString('yyyy-MM-ddTHH:mm:ss')
        $proches = @($etat.correl | Where-Object { $_.t -ge $a -and $_.t -le $b } | ForEach-Object { "$($_.t.Substring(11)) $($_.txt)" } | Sort-Object -Unique)
        $e | Add-Member -NotePropertyName evts -NotePropertyValue $proches -Force
    }

    # verdict : causes classées par fréquence (les freezes comptent double)
    $score = @{}; $niv = @{}; $cons = @{}; $nb = @{}
    foreach ($e in $episodes) {
        if ($e.type -eq 'Interruption') { continue }
        foreach ($d in @($e.diag)) {
            if ($d.niveau -eq 'info') { continue }
            $k = $d.cause
            $poids = if ($e.type -eq 'Freeze') { 2 } else { 1 }
            $score[$k] = [int]$score[$k] + $poids; $nb[$k] = [int]$nb[$k] + 1; $niv[$k] = $d.niveau; $cons[$k] = $d.conseil
        }
    }
    $verdict = @()
    foreach ($kv in ($score.GetEnumerator() | Sort-Object Value -Descending)) {
        $verdict += [ordered]@{ cause = $kv.Key; n = $nb[$kv.Key]; niveau = $niv[$kv.Key]; conseil = $cons[$kv.Key] }
    }
    $nbFreeze = @($episodes | Where-Object type -eq 'Freeze').Count
    $nbSurcharge = @($episodes | Where-Object type -eq 'Surcharge').Count

    $info = [ordered]@{
        genere = $fin.ToString('dd/MM/yyyy HH:mm'); debut = $debutStr; fin = $fin.ToString('yyyy-MM-ddTHH:mm:ss'); heures = $Heures
        intervalle = $Intervalle; mesures = $lignes.Count; nbFreeze = $nbFreeze; nbSurcharge = $nbSurcharge
        surveillance = (Test-SurveillanceActive)
        machine = $etat.infos; disques = $etat.disques; constats = $etat.constats; verdict = $verdict
    }
    $modele = [IO.File]::ReadAllText((Join-Path $Racine 'rapport-modele.html'), $Utf8)
    $jsonEp = if ($episodes.Count -gt 0) { ConvertTo-Json -InputObject @($episodes) -Compress -Depth 10 } else { '[]' }
    $html = $modele.Replace('__INFO__', ($info | ConvertTo-Json -Compress -Depth 8)).Replace('__EPISODES__', $jsonEp).Replace('__MESURES__', '[' + ($lignes -join ',') + ']')
    $sortie = Join-Path $Racine "Rapport_PerfWatch_$($fin.ToString('yyyy-MM-dd_HH-mm')).html"
    [IO.File]::WriteAllText($sortie, $html, $Utf8)
    Get-ChildItem $Racine -Filter 'Rapport_PerfWatch_*.html' | Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -ErrorAction SilentlyContinue

    Write-Host ''
    Write-Host "Rapport : $sortie" -ForegroundColor Green
    if ($verdict.Count -gt 0) {
        Write-Host 'Causes les plus probables :' -ForegroundColor Yellow
        $verdict | Select-Object -First 3 | ForEach-Object { Write-Host "  - $($_.cause) ($($_.n) épisode(s))" }
    } elseif ($lignes.Count -eq 0) {
        Write-Host 'Aucune mesure pour l''instant : lancez la surveillance et laissez-la tourner pendant que les freezes se produisent.' -ForegroundColor Yellow
    }
    $crit = @($etat.constats | Where-Object niveau -eq 'critique')
    if ($crit.Count -gt 0) { Write-Host "Points critiques détectés dans Windows : $($crit.Count)" -ForegroundColor Red; $crit | ForEach-Object { Write-Host "  - $($_.titre)" } }
    if (-not $SansOuvrir) { Start-Process $sortie }
}

# ---------------------------------------------------------------- démarrage automatique

function Install-Demarrage {
    $sh = New-Object -ComObject WScript.Shell
    $lnk = $sh.CreateShortcut($Raccourci)
    $lnk.TargetPath = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
    $lnk.Arguments = "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Mode Surveiller -Silencieux"
    $lnk.WorkingDirectory = $Racine
    $lnk.WindowStyle = 7
    $lnk.Description = 'PerfWatch - surveillance des freezes'
    $lnk.Save()
    Write-Host "La surveillance se lancera en arrière-plan à chaque ouverture de session." -ForegroundColor Green
    Write-Host "(Ne déplacez pas le dossier $Racine, ou relancez cette option après l'avoir déplacé.)" -ForegroundColor Gray
    if (-not (Test-SurveillanceActive)) {
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Mode Surveiller -Silencieux"
        Write-Host 'Surveillance démarrée en arrière-plan.' -ForegroundColor Green
    }
}

function Uninstall-Demarrage {
    if (Test-Path $Raccourci) { Remove-Item $Raccourci; Write-Host 'Lancement automatique retiré.' -ForegroundColor Green }
    else { Write-Host 'Le lancement automatique n''était pas installé.' -ForegroundColor Gray }
}

function Stop-Arriereplan {
    if (Test-SurveillanceActive) {
        New-Item -ItemType File -Force -Path $FichierArret | Out-Null
        Write-Host 'Arrêt demandé, la surveillance s''arrête dans quelques secondes.' -ForegroundColor Green
    } else { Write-Host 'Aucune surveillance en cours.' -ForegroundColor Gray }
}

function Show-Menu {
    while ($true) {
        Clear-Host
        $actif = Test-SurveillanceActive
        $auto = Test-Path $Raccourci
        Write-Host ''
        Write-Host '  PerfWatch - surveillance des performances et des freezes' -ForegroundColor Cyan
        Write-Host '  ---------------------------------------------------------'
        Write-Host ("  Surveillance : {0}    Lancement automatique : {1}" -f $(if ($actif) { 'EN COURS' } else { 'arrêtée' }), $(if ($auto) { 'oui' } else { 'non' })) -ForegroundColor $(if ($actif) { 'Green' } else { 'Yellow' })
        Write-Host ''
        Write-Host '  1. Surveiller maintenant dans cette fenêtre'
        Write-Host '  2. Générer le rapport des dernières 24 h'
        Write-Host '  3. Générer le rapport des 7 derniers jours'
        Write-Host '  4. Surveiller en permanence en arrière-plan, avec icône près de l''horloge'
        Write-Host '  5. Ne plus lancer automatiquement'
        Write-Host '  6. Arrêter la surveillance en arrière-plan'
        Write-Host '  Q. Quitter'
        Write-Host ''
        Write-Host '  Astuce : après un freeze, double-cliquez sur « Signaler-un-freeze.cmd » (ou touche F' -ForegroundColor Gray
        Write-Host '  dans la fenêtre de surveillance) pour que l''épisode soit analysé en priorité.' -ForegroundColor Gray
        Write-Host ''
        $choix = Read-Host '  Votre choix'
        switch ($choix.Trim().ToUpper()) {
            '1' { Start-Surveillance; Clear-Host }
            '2' { $script:Heures = 24; New-Rapport; Read-Host '  Entrée pour revenir au menu' | Out-Null }
            '3' { $script:Heures = 168; New-Rapport; Read-Host '  Entrée pour revenir au menu' | Out-Null }
            '4' { Install-Demarrage; Read-Host '  Entrée pour revenir au menu' | Out-Null }
            '5' { Uninstall-Demarrage; Read-Host '  Entrée pour revenir au menu' | Out-Null }
            '6' { Stop-Arriereplan; Read-Host '  Entrée pour revenir au menu' | Out-Null }
            'Q' { return }
        }
    }
}

switch ($Mode) {
    'Menu' { Show-Menu }
    'Surveiller' { Start-Surveillance }
    'Rapport' { New-Rapport }
    'Installer' { Install-Demarrage }
    'Desinstaller' { Uninstall-Demarrage }
    'Arreter' { Stop-Arriereplan }
}
