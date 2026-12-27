# Omnitest pour les agents

Ce guide s'applique aux projets nouveaux et existants. Utiliser les consignes du
dépôt cible pour choisir les tests, les ressources et les destinations autorisées.
Depuis la version 0.5.1, `omnitest --guide` affiche cette procédure hors ligne.
`omnitest --guide --json` fournit les champs `version` et `guide`. Remplacer
`atlas` par l'alias enregistré et `ID` par l'identifiant d'exécution.

## Commencer par identifier le projet

1. Lire les consignes locales, les tests, la CI, les éventuelles fiches et le
   manifeste `.omnitest.json`. Vérifier le chemin, la branche, le commit et les
   modifications locales avec `git status -sb` et `git rev-parse HEAD` si Git est présent.
2. Vérifier `omnitest --version`, `omnitest list --json`, `omnitest ps --json` et
   `omnitest status --json`. Utiliser le même état local (`OMNITEST_HOME` ou
   `--state`) que la campagne existante. Ne pas copier cet état dans le dépôt.
3. Si le projet est enregistré, examiner `omnitest config atlas`. Relever les erreurs,
   les numéros terminés, les fenêtres, les recettes, les plans et les exécutions en cours.
   Cette commande consulte les références déjà présentes sur la machine.

### Agent cloud sans installation ou sans état historique

Un espace cloud neuf peut ne disposer ni de la commande, ni de l'historique de
l'opérateur. Lire les fiches du dépôt et, si l'accès est disponible, vérifier la
branche de fiches avec `git ls-remote --heads origin omnicards` ou via GitHub.
Un registre local vide ne prouve pas qu'un test n'a jamais été lancé ailleurs.

Si la mission consiste à fournir une fiche, la rédiger et vérifier sa syntaxe et
les commandes locales sans frais. Indiquer ce qui devra être lancé sur la machine
enregistrée. Ne pas créer de nouvel état pour contourner une reprise, un plafond
ou une autorisation. Ne pas demander de clé en clair dans la conversation.

## Choisir le parcours

| Situation | Action |
|---|---|
| Projet inexistant | `omnitest init atlas` crée et enregistre un dossier. Ajouter les sources et un test avant le premier lancement. |
| Dépôt distant à cloner | `omnitest init URL --parent /chemin/projets` crée le conteneur et clone le dépôt. `--dest CHEMIN` fixe le chemin exact. |
| Projet déjà présent | `omnitest discover --offline` recherche les projets locaux. Si nécessaire, `omnitest register /chemin/atlas --name atlas` enregistre le dossier existant. |
| Projet déjà enregistré | Réutiliser son alias, son profil et ses réglages. Vérifier `omnitest config atlas` avant tout changement. |
| Exécution interrompue | Examiner `omnitest status ID --json` et `omnitest view ID`. Si la reprise est autorisée et compatible, utiliser `omnitest resume ID --wait`. |
| Plan préparé mais jamais autorisé | Examiner `omnitest config atlas`, puis laisser l'opérateur choisir `omnitest resume atlas NUMERO --approve` ou `--cancel`. Un ancien verrou orphelin se diagnostique avec `omnitest unlock atlas NUMERO` ; seule une confirmation explicite du PID par l'opérateur permet de l'arrêter. Ne pas supprimer les verrous ni simuler l'accord financier. |
| Abandon définitif d’une interruption ordinaire | `omnitest abandon ID` après arrêt confirmé. Aucun nouvel appel, aucune suppression de preuve ; le plan ne peut plus être repris. Les campagnes natives exigent leur contrat d’adaptateur. |
| Manifeste existant | `omnitest plan atlas` permet d'examiner le plan. `omnitest atlas` sélectionne le manifeste. Conserver les identifiants et les preuves des campagnes natives. |

Le dossier de référence initial est le parent d'Omnitest. Le suffixe de création
`work` est configurable. Respecter les chemins et suffixes existants. Ne pas
réinitialiser un dépôt enregistré, déplacer un opérateur historique ou effacer son registre.

## Plusieurs branches d’un projet

Depuis la version 0.6.0, conserver une inscription par dépôt. Utiliser
`omnitest projects --all` pour diagnostiquer les anciens chemins, les copies et les
worktrees. Vérifier le dossier actif avec `omnitest config atlas`. Les champs
`project_id`, `path`, `profile` et `secrets_section` distinguent l'identifiant
historique, le chemin du checkout, le profil local et la rubrique des clés.
Pour corriger le chemin d'une inscription existante, utiliser
`omnitest config atlas path /chemin/AtlasWork/Atlas` (le checkout lui-même, pas
son conteneur). Cette opération ne déplace ni ne clone de fichier, ne renomme
pas l'identifiant et ne migre pas l'historique. Elle refuse un autre dépôt,
un checkout déjà inscrit, un worktree de test et une campagne à reprendre.
Un dépôt Git sans origine doit conserver son identité physique ; un projet
local non-Git peut être relocalisé après disparition de son ancien dossier.
La création automatique des dossiers par `init` reste inchangée.
Pour lier explicitement un ancien identifiant à sa rubrique de clés locale,
utiliser `omnitest config atlas secrets_section atlas` ; `unset` revient à
l'identifiant enregistré. Le réglage est local et exact, non fourni par une
fiche distante. Les recettes approuvées continuent à lire elles-mêmes leurs
clés via le chemin du fichier, sans injection par Omnitest.

Un nom court peut
désigner un ancien alias doublé, visible dans `registered_as` avec `list --json`.

Depuis 0.7.0, sans `branch` ni `version`, Omnitest teste `main`, puis la branche
par défaut du dépôt si `main` est absente. La décision de cibler une autre
révision appartient au projet. Suivre ses consignes pour rédiger la fiche.
Sans emplacement explicite, Omnitest récupère les sources et prépare les tests
dans `Omnitest/projects/<projet>/`, y compris pour les recettes. Une branche de
développement modifiée ou divergente peut rester en place. Ne pas nettoyer ce
dossier pour permettre un test distant.

Pour tester une branche, ajouter par exemple `"branch": "feature/essai"` à une
fiche et choisir un numéro libre dans tout le projet. Ne pas cumuler `branch` et
`version`. Laisser `test_dir` vide pour tester dans une copie détachée. Vérifier
`test_branch` et `source_sha` dans les résultats. Le réglage `card_branch` désigne
la branche qui contient les fiches et `results_branch` la destination des rapports.
Éviter de créer un projet, un worktree ou une branche supplémentaire pour un essai.

## Mettre à jour sans lancer de tests

- `omnitest update --check` vérifie la version d'Omnitest. `omnitest update` met à
  jour son exécutable sans réinstallation.
- `omnitest update atlas --check` consulte les références distantes.
  `omnitest update atlas` avance la branche enregistrée si Git le permet.
- `omnitest update --all` traite les projets enregistrés. Réserver cette commande
  aux demandes portant sur tout l'espace. `omnitest discover` recherche aussi de
  nouveaux projets et actualise les dépôts classiques compatibles.
- Préserver les changements locaux et signaler toute divergence. Identifier
  les copies liées à une campagne native avant de les actualiser. Certains
  historiques externes ne sont connus qu'après configuration des références locales.

## Rédiger une fiche

Choisir un numéro libre dans le projet en tenant compte des branches, des fiches
locales et de l'historique. Une information distinctive suffit. Exemple minimal
pour la détection Nim ou Python dans `omnicard-7.json` si le numéro 7 est libre.

```json
{"number": 7}
```

Une version, une commande ou le numéro du fichier peut aussi identifier la fiche.
Le numéro implicite reste 1. Pour conserver l'index d'une ancienne fiche `{}` sans
numéro, y inscrire `{"number": 1}`. Choisir un numéro différent pour un nouveau test.
Réserver `redo: true` à une répétition ordinaire expressément souhaitée.

Ajouter seulement les champs utiles. Exemple pour deux contrôles indépendants
d'un projet qui fournit ces scripts.

```json
{
  "number": 8,
  "commands": [["python3", "tests/check_data.py"], ["python3", "tests/check_io.py"]],
  "stop_on_error": false
}
```

Utiliser des tableaux d'arguments sans syntaxe shell. Par défaut, la copie Git
testée contient les fichiers du commit. `test_dir: true` utilise le dossier enregistré
avec ses changements locaux. Les tests ont les droits de l'utilisateur. Examiner
les scripts, les dépendances, les accès réseau et les effets avant exécution.

Pour partager une fiche, publier le fichier à la racine d'une branche de fiches
comme `omnicards` si cette publication est autorisée. Préserver les autres fiches
et la branche de développement. Pour un choix local, utiliser
`omnitest config atlas card /chemin/prive/omnicard-7.json`. Retirer ce réglage
avec `omnitest config atlas card unset`. Une fiche locale prime sur celle de
même numéro publiée dans Git. Contrôler le résultat avec `omnitest config atlas`.

## Traiter les campagnes payantes

Utiliser une recette avec préparation locale, plafond explicite et confirmation.
Une commande ordinaire peut contacter un service sans afficher de confirmation.
Le programme du projet doit appliquer le budget, vérifier ses reçus et protéger
ses clés. Ne placer aucune valeur secrète dans une fiche, un argument, un journal
ou un rapport. Utiliser la configuration locale du projet pour le chemin des clés.

La [fiche 501 de NimAgentLibrary](https://github.com/ThomasValbret/NimAgentLibrary/blob/omnicards/omnicard-501.json)
illustre le format. La recette C05g exige les scripts de NimAgentLibrary.

```json
{"number": 501, "recipe": "c05g", "budget_usd": 3}
```

`omnitest run nimagent` récupère la fiche sur `omnicards` et prépare le plan
sur une copie isolée de `origin/main` par défaut. Présenter à l'opérateur
la révision Git, l'empreinte SHA-256, les modèles, le nombre d'essais, le maximum
de requêtes et le plafond. **Laisser l'opérateur décider dans son terminal.**
Entrée ou `non` conserve le plan sans lancement. Un budget inscrit dans une fiche
ne vaut jamais autorisation. Ne pas simuler une réponse ni utiliser
`--approve-plan` pour contourner le consentement. La commande `omnitest nimagent`
désigne le manifeste historique et peut reprendre une campagne distincte.

## Profondeur de preuve

Le niveau 1, par défaut, conserve les rapports existants. L'opérateur peut
choisir localement `omnitest config atlas proof_depth 2` ou `3` (maximum),
ou revenir à 1 avec `unset`. Vérifier `evidence/manifest.json` lorsqu'une
campagne détaillée se termine, notamment en échec : l'état de collecte est
distinct du résultat du test. Le projet dépose uniquement des preuves
publiables dans les répertoires dédiés ; voir [le contrat](docs/PROOF_DEPTH.md).

## Exécuter et rendre compte

- Pour une fiche ordinaire vérifiée, `omnitest run atlas --wait --no-publish`
  garde les rapports en local. Vérifier toutes les fiches éligibles du projet.
  `--latest` sélectionne le plus grand numéro éligible. Sans fiche, un manifeste
  peut être sélectionné. `--offline` limite Git et ne coupe pas le réseau des tests.
- `omnitest view ID --follow` suit les sorties. `omnitest report ID` indique le
  dossier des rapports. Examiner `report.json`, les échecs et `errorcard.json`
  si présent. Une publication en attente se reprend par `omnitest publish ID`
  après vérification de la destination et de l'autorisation de publier.
- Avec `--wait`, 0 indique une exécution réussie, 1 un échec et 2 un blocage,
  un refus ou une publication inachevée. Sans attente, distinguer la soumission
  de la fin des tests. Pour les modèles, séparer qualification du banc et qualité
  mesurée. Ne jamais présenter une préparation ou une simulation comme un résultat réel.
- Rendre le projet, la révision, le numéro, l'identifiant, les contrôles réellement
  exécutés, les échecs, les éléments bloqués, le coût connu et le lien ou chemin
  du rapport. Si un coût est inconnu, le préciser.

Consulter le [guide des fiches et recettes](https://github.com/ThomasValbret/Omnitest/blob/main/docs/FICHES.md)
et le [guide des campagnes natives](https://github.com/ThomasValbret/Omnitest/blob/main/docs/NATIVE_CAMPAIGNS.md).

## Capacité d'exécution locale

Après la fin des campagnes des anciens exécutables, définir séparément
`omnitest set max_parallelism 4` (tests ordinaires) et
`omnitest set max_model_parallelism 10` (travailleurs modèles).
`omnitest config nimagent model_parallelism 10` autorise localement le
grant des recettes modèles, qui ne réservent qu'un créneau de test.
`omnitest config nimml parallelism 1` fixe la largeur d'un run ordinaire.
Les recettes nouvelles déclarent `required_model_parallelism`; les anciennes
recettes avec fournisseurs et `required_parallelism` sont compatibles.
La recette doit respecter le grant exposé par `OMNITEST_PARALLELISM`
(et par `OMNITEST_MODEL_PARALLELISM` pour les nouveaux runners).
Préserver la file par projet, les campagnes actives et les autorisations.
Voir [le contrat](docs/PARALLELISM.md).
