[Read the EN version 🇬🇧](README.md)

# PiwigoPublish-lrc-plugin (fork Gotcha26)

Un plugin Lightroom Classic qui publie vos photos et vidéos vers une galerie [Piwigo](https://fr.piwigo.org/), directement depuis le panneau Services de publication.

---

## À propos de ce fork

Ce projet est un fork indépendant de [Piwigo/PiwigoPublish-lrc-plugin](https://github.com/Piwigo/PiwigoPublish-lrc-plugin), créé par Fiona Boston. Il s'en est séparé en octobre 2026, à partir de la version `20260920.36`. Il a ses propres versions, sa propre numérotation et son propre suivi des problèmes : signalez les soucis rencontrés avec ce fork [ici](https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/issues), et non au projet d'origine.

Il ajoute au plugin d'origine :

- **La publication de vidéos**, avec compression facultative avant envoi (voir [Publier des vidéos](#publier-des-vidéos)).
- **Des changements de format propres** : republiez un PNG en JPEG, le fichier sur le serveur suit (voir [Changer le format d'export](#changer-le-format-dexport-dun-service-publié)).
- **Un journal plus sûr** : votre mot de passe et vos jetons de session y sont masqués.

```mermaid
flowchart LR
    LR["Lightroom Classic<br/>+ ce plugin"] -->|API web de Piwigo| PW["Votre galerie Piwigo"]
    VT["Video Toolkit<br/>(facultatif, local)"] -.->|compresse les vidéos| LR
    LC["Lightroom Companion<br/>(plugin serveur)"] -.->|vidéo, changements de format| PW
```

---

## Installation

1. Téléchargez `piwigoPublish-lrplugin-vX.Y.Z.zip` depuis la [dernière version publiée](https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/releases/latest) et décompressez-le. N'utilisez **pas** les archives « Source code » : ce sont des copies de développement, sans vérification des mises à jour.
2. Quittez Lightroom Classic.
3. **Vous venez du plugin d'origine ou d'une version antérieure ?** Remplacez votre dossier `piwigoPublish.lrplugin` par le nouveau. Vos services de publication sont conservés.
4. **Première installation ?** Lancez Lightroom, ouvrez *Fichier > Gestionnaire de modules externes*, cliquez sur **Ajouter** et sélectionnez le dossier `piwigoPublish.lrplugin`.

Il vous faut une galerie Piwigo et un compte **webmestre** sur celle-ci.

---

## Documentation

Les bases (connexion à la galerie, publication, gestion des albums) sont décrites dans le [wiki du projet d'origine](https://github.com/Piwigo/PiwigoPublish-lrc-plugin/wiki) (en anglais). Il décrit le plugin d'origine : lorsque ce fork se comporte différemment, cette page et les [notes de version](https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/releases) font foi.

### Plugins serveur

Publier des photos ne demande rien de plus sur le serveur. Certaines fonctions, si :

| Fonction | Nécessaire sur votre serveur Piwigo |
| --- | --- |
| Publication de vidéos | [***Lightroom Companion***](https://fr.piwigo.org/ext/index.php?eid=1088) avec une licence **Pro** |
| Renommage du fichier serveur après un changement de format | ***Lightroom Companion*** (l'édition Free suffit) |
| Synchronisation de l'ordre de tri personnalisé | ***Lightroom Companion*** à jour (l'édition Free suffit), ou le plugin serveur ***PiwigoPublish*** du projet d'origine |

### Synchroniser l'ordre des photos

Changer seulement l'ordre des photos ne déclenche aucun envoi vers Piwigo. Après avoir réordonné, marquez au moins une photo de la collection à republier, puis publiez : l'ordre de tout l'album est envoyé.

### Publier des vidéos

1. Installez ***Lightroom Companion*** sur votre serveur et activez sa licence Pro.
2. Dans les réglages du service de publication, utilisez **Server Info > Enable Video Support**.
3. Facultatif : pour compresser les vidéos avant envoi, mettez en place le ***Video Toolkit*** fourni avec le plugin. Il nécessite Python et FFmpeg : voir son [guide d'installation](video-toolkit/INSTALL.md) et son [guide d'utilisation](video-toolkit/VIDEO-TOOLKIT-USER-GUIDE.md) (en anglais).

---

## Changer le format d'export d'un service publié

Republier une photo la remplace sur Piwigo : elle conserve son identifiant Piwigo, ses albums, ses commentaires et ses liens. Piwigo écrit cependant le nouveau contenu dans le fichier **existant** du serveur. Après un changement de format (de PNG vers JPEG, par exemple), le fichier gardait donc son ancienne extension : un fichier `.png` contenant une image JPEG. Les outils qui se fient à l'extension construisent alors des adresses d'images qui n'existent pas.

- **Avec le plugin *Lightroom Companion*** installé et actif sur votre serveur (l'édition Free suffit), le fichier serveur est renommé selon son nouveau format juste après chaque republication, et la photo garde son identifiant Piwigo.
- **Sans lui**, les photos sont mises à jour comme d'habitude, et un message en fin de publication indique combien ont gardé leur ancienne extension.
- **Les photos déjà concernées** se corrigent avec *Library > Plug-in Extras > Piwigo Publisher Extra Options > Check Image Formats on Piwigo* (intitulés de la version anglaise). La commande n'examine que les photos publiées par le service sélectionné, liste celles dont l'extension ne correspond plus au format, puis les aligne après confirmation. Elle nécessite *Lightroom Companion*.

---

## Partager le journal dans un rapport de bogue

Le journal du plugin (`PiwigoPublishPlugin.log`) masque (`****`) votre mot de passe Piwigo, le `pwg_token` et les cookies de session avant d'écrire les requêtes, paramètres, en-têtes ou réponses du serveur.

**Les journaux écrits par des versions antérieures peuvent contenir votre mot de passe en clair** (il était consigné lorsqu'une connexion échouait). Supprimez l'ancien fichier avant de le partager, ou vérifiez-le et retirez toute ligne `password=...`. Son emplacement :

- Windows : `%USERPROFILE%\AppData\Local\Adobe\Lightroom\Logs\LrClassicLogs\PiwigoPublishPlugin.log` (Lightroom Classic 14 et suivants) ou `%USERPROFILE%\Documents\LrClassicLogs\PiwigoPublishPlugin.log` (versions antérieures)
- macOS : `~/Library/Logs/Adobe/Lightroom/LrClassicLogs/PiwigoPublishPlugin.log` (Lightroom Classic 14 et suivants) ou `~/Documents/LrClassicLogs/PiwigoPublishPlugin.log` (versions antérieures)

---

## FAQ

**Faut-il retirer le plugin d'origine ?**
Oui. Les deux partagent le même identifiant de module : remplacez l'un par l'autre plutôt que de les installer côte à côte.

**Lightroom Companion est-il nécessaire pour publier des photos ?**
Non. Il ne sert qu'aux fonctions listées dans [Plugins serveur](#plugins-serveur).

---

## Crédits

PiwigoPublish a été créé par **Fiona Boston**. Ce fork est maintenu par [Julien Moreau (Gotcha)](https://julien-moreau.fr/).

Merci à :

- [L'ensemble des contributeurs de Piwigo](https://fr.piwigo.org/)
- [Jeffrey Friedl pour JSON.lua](http://regex.info/blog/lua/json)
- [Bastian Machek et son plugin Immich](https://github.com/bmachek/lrc-immich-plugin)
- [Min Idzelis et son plugin Immich](https://github.com/midzelis/mi.Immich.Publisher)

---

## Licence

Ce logiciel est distribué sous la [GNU General Public License](license.md), version 3 ou ultérieure, sans aucune garantie. Exception : `JSON.lua` (Copyright 2010-2017 Jeffrey Friedl), sous licence [Creative Commons CC-BY](http://creativecommons.org/licenses/by/3.0/deed.fr).

---

##### Liens rapides :
| Ressource | Lien |
|---|---|
| Projet | https://github.com/Gotcha26/PiwigoPublish-lrc-plugin |
| Versions | https://github.com/Gotcha26/PiwigoPublish-lrc-plugin/releases |
| Projet d'origine | https://github.com/Piwigo/PiwigoPublish-lrc-plugin |
| Lightroom Companion | https://fr.piwigo.org/ext/index.php?eid=1088 |
| Auteur | Gotcha (Julien Moreau) — https://julien-moreau.fr |
