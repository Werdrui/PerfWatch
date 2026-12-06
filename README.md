# PerfWatch

Surveille les performances de Windows, détecte les **freezes** et en diagnostique la cause, sans rien installer : un script PowerShell, aucun droit administrateur requis.

## Ce que ça fait

- **Mesure toutes les 2 secondes** : processeur, temps passé dans les pilotes (DPC/IRQ), bridage de fréquence, RAM, mémoire engagée, pagination, chaque disque (activité, temps de réponse, débit), carte graphique (utilisation, mémoire vidéo), connexions réseau, et les programmes responsables (processeur, disque, pagination, GPU, mémoire).
- **Détecte les freezes** :
  - un fil d'exécution haute priorité se réveille toutes les 50 ms ; s'il se réveille en retard, Windows a gelé ;
  - la fenêtre au premier plan qui ne répond plus est repérée ;
  - vous pouvez signaler un freeze vous-même (la minute précédente est alors analysée).
- **Enregistre chaque épisode anormal** avec une cause probable et des conseils : mémoire vive insuffisante, disque saturé (et par quel programme), pilote qui monopolise le processeur, surchauffe, fuite de connexions réseau, application figée, blocage sans surcharge visible (pilote / matériel)…
- **Génère un rapport HTML** : verdict, graphiques interactifs, liste des épisodes, programmes les plus impliqués, et analyse des journaux Windows (erreurs matérielles WHEA, erreurs disque, pilote graphique, arrêts brutaux, écrans bleus, applications plantées ou figées, rapports noyau…).
- **Icône dans la zone de notification** (près de l'horloge) : verte / orange / rouge selon l'état, notification après chaque freeze, clic droit pour signaler un freeze, générer un rapport ou ouvrir le tableau de bord en direct.

## Utilisation

Prérequis : Windows 10 ou 11, 64 bits (Windows PowerShell 5.1, déjà présent).

1. Téléchargez le dossier (bouton **Code > Download ZIP**) et décompressez-le à un endroit définitif.
2. Double-cliquez sur **`Lancer-PerfWatch.cmd`** :
   - **1** : surveiller dans la fenêtre ;
   - **4** : surveiller en permanence en arrière-plan, avec l'icône près de l'horloge (relancée à chaque ouverture de session) ;
   - **2 / 3** : générer le rapport des dernières 24 h / 7 jours.
3. Juste après un freeze : clic droit sur l'icône > **Signaler un freeze**, ou double-cliquez sur **`Signaler-un-freeze.cmd`**.
4. Après un jour ou deux : **`Generer-rapport.cmd`** (ou clic droit sur l'icône > Générer le rapport).

Windows 11 masque souvent les nouvelles icônes : cliquez sur la flèche **^** près de l'horloge et faites glisser l'icône PerfWatch dans la barre.

En ligne de commande :

```powershell
.\PerfWatch.ps1 -Mode Surveiller            # surveillance dans la console
.\PerfWatch.ps1 -Mode Rapport -Heures 48    # rapport des 48 dernières heures
.\PerfWatch.ps1 -Mode Installer             # lancement automatique + icône
.\PerfWatch.ps1 -Mode Desinstaller          # retire le lancement automatique
.\PerfWatch.ps1 -Mode Arreter               # arrête la surveillance en arrière-plan
```

## Fichiers

| Fichier | Rôle |
|---|---|
| `PerfWatch.ps1` | Script principal (surveillance, diagnostic, rapport, icône, menu) |
| `PerfWatchNative.cs` | Accès bas niveau compilé au lancement : compteurs de performance (noms anglais, indépendants de la langue de Windows), liste des processus, détection des gels |
| `rapport-modele.html` | Modèle du rapport HTML |
| `*.cmd` | Raccourcis à double-cliquer |
| `Donnees/` | Créé au premier lancement : mesures (14 jours conservés), épisodes, journal |

Les données restent sur votre PC : rien n'est envoyé nulle part.

## Limites

- Sans droits administrateur, Windows ne donne ni les températures ni l'état SMART des disques : utilisez [HWiNFO](https://www.hwinfo.com/) et [CrystalDiskInfo](https://crystalmark.info/en/software/crystaldiskinfo/).
- Un gel total (souris figée, PC à redémarrer) ne peut pas être mesuré pendant qu'il se produit ; il apparaît comme une interruption des mesures et un « arrêt brutal » dans les journaux Windows.
- Les seuils de détection sont des valeurs raisonnables par défaut, pas une vérité absolue : le diagnostic donne des pistes, à confirmer.

## Licence

[MIT](LICENSE)
