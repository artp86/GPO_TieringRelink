# GPO_TieringRelink

Script PowerShell pour gérer les liens de GPO lors du déploiement d'un **modèle de tiering Active Directory**. Ils répliquent les liens GPO existants sous les nouvelles OU de tiering en routant chaque GPO du bon côté (Utilisateur / Ordinateur), et nettoient d'éventuels liens posés du mauvais côté.

> ⚠️ **Mode simulation par défaut.** Aucun script ne modifie l'AD tant que `-Execute` n'est pas passé. Chaque exécution génère un rapport CSV à relire avant application.

## Scripts

| Script | Rôle |
|--------|------|
| `Add-TieringGpoLinks.ps1` | Ajoute les liens GPO sur les OU de tiering, du bon côté uniquement |
| `Remove-WrongTieringGpoLinks.ps1` | Retire les liens posés du mauvais côté (nettoyage) |

## Prérequis

- Windows PowerShell **4.0+** (aucune syntaxe `::new()`, compatible Windows Server 2012 R2)
- Modules **ActiveDirectory** et **GroupPolicy** (RSAT / outils GPMC)
- Machine jointe au domaine, compte disposant des droits de gestion des liens GPO sur les OU cibles

## Modèle de tiering attendu

La chaîne d'OU de l'emplacement actuel d'une GPO est **greffée** sous une racine de tiering :

```
Source : OU=AE,OU=Departements-Directions,DC=mdl,DC=lab
Cible  : OU=AE,OU=Departements-Directions,OU=Users,OU=T2,DC=mdl,DC=lab
                                           └──── racine ────┘
```

Racines par défaut : `OU=Users,OU=T2`, `OU=Workstations,OU=T2`, `OU=Servers,OU=T1`.
Le **côté** de chaque racine (User / Computer) est déduit de son premier composant `OU=` :
`Users` → côté Utilisateur, `Workstations`/`Servers` → côté Ordinateur.

> Adaptez `-TierRoots` et `-TierOuNames` au nom réel de vos OU (ex. `T2` ou `T2L`).

## Détermination du côté d'une GPO

Une GPO est routée d'après ce qu'elle **applique réellement**, en croisant :

- **Contenu** : présence de nœuds `<ExtensionData>` User / Computer dans le rapport XML
- **Statut** : `GpoStatus` (un côté désactivé n'applique pas)

```
AppliesUser     = a des paramètres User     ET côté User non désactivé
AppliesComputer = a des paramètres Computer ET côté Computer non désactivé
```

Une GPO Ordinateur n'est liée qu'aux OU `Workstations`/`Servers`, une GPO Utilisateur qu'aux OU `Users`, une GPO mixte aux deux. Utilisez `-ContentOnly` pour ignorer le statut et ne raisonner que sur le contenu.

## Utilisation

```powershell
# Ajouter les liens de tiering (bon côté uniquement)
.\Add-TieringGpoLinks.ps1            # simulation, génère le CSV
.\Add-TieringGpoLinks.ps1 -Execute   # application

# Nettoyer les liens posés du mauvais côté
.\Remove-WrongTieringGpoLinks.ps1            # simulation
.\Remove-WrongTieringGpoLinks.ps1 -Execute   # application
```

## Paramètres principaux

| Paramètre | Scripts | Description |
|-----------|---------|-------------|
| `-Execute` | les deux | Applique réellement (sinon simulation) |
| `-TierRoots` | Add | Racines de tiering à cibler (DN, enfant en premier) |
| `-UserOuNames` / `-ComputerOuNames` | les deux | Noms d'OU classés côté User / Computer |
| `-TierOuNames` | les deux | Noms d'OU de tier (détection anti-boucle) |
| `-ExcludePrefix` | les deux | Préfixe de nom de GPO à exclure (défaut `ZZZ`) |
| `-ContentOnly` | les deux | Ignore `GpoStatus`, décision sur le contenu seul |
| `-Aggressive` | Remove | Retire aussi les liens des GPO inactives des deux côtés |
| `-ReportPath` | les deux | Chemin du rapport CSV |

## Garde-fous

- Les **liens existants ne sont jamais modifiés** ; `Add` n'ajoute que des liens.
- **Aucune GPO n'est supprimée** : seuls les liens sont gérés (`New-GPLink` / `Remove-GPLink`).
- Les liens **hors structure de tiering** ne sont jamais retirés.
- Une OU source déjà située dans le tiering est ignorée → scripts **ré-exécutables** sans empilement.
- GPO préfixées `ZZZ` et GPO liées à la racine du domaine exclues par défaut.

## Rapport CSV

Chaque ligne décrit un lien évalué : GPO, OU source, OU cible, côté, `AppliesUser`, `AppliesComputer`, `GpoStatus` et l'action (`A créer` / `Lien créé` / `A retirer` / `Ignoré – …`). À relire systématiquement avant tout `-Execute`.
