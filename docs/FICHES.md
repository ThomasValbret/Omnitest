# Lancer des tests avec une fiche

Depuis le dépôt Omnitest, exécuter `bash install.sh`. Le dossier qui contient Omnitest
devient la racine de recherche. Son nom est libre. Les fiches nécessitent Linux, Git,
tmux 3.2 ou ultérieur et les outils du projet testé.

Pour [mettre Omnitest à jour](../README.md#mettre-omnitest-à-jour), utiliser
`omnitest update`. La commande `omnitest update --check` permet de vérifier la
disponibilité d’une mise à jour. L’index des fiches déjà exécutées est conservé.

## Essai local

Depuis la racine d’Omnitest, avec les paramètres par défaut et un nom encore disponible, lancer les commandes suivantes.

```bash
export PATH="$HOME/.local/bin:$PATH"
omnitest init exemple
cp examples/omnicard.json ../exemplework/
omnitest config exemple
omnitest run exemple --wait
omnitest view exemple
```

Le [modèle JSON](../examples/omnicard.json) lance deux contrôles Python sans accès à une API.
Les rapports vont dans la branche locale `results` d’Omnitest. Un second lancement
ignore la fiche 1. Pour la rejouer, passer `redo` à `true`. Tant que ce champ reste activé,
chaque nouvelle invocation demande une nouvelle exécution.

**Ne lancer que du code de confiance.** Une fiche peut exécuter des programmes locaux,
installer des dépendances et utiliser les clés du projet. Une copie de travail isole les
fichiers du checkout courant. Les processus conservent les droits du compte Linux.

## Enregistrer et retrouver les projets

| Commande | Effet |
|---|---|
| `omnitest init mesoutils` | Crée et enregistre `<parent>/mesoutilswork/`, même sans code ou dépôt Git. |
| `omnitest init https://github.com/org/Exemple.git` | Clone dans `<parent>/exemplework/Exemple/` et enregistre `exemple`. |
| `omnitest init URL --parent /mnt/projets` | Applique la même organisation sous `/mnt/projets` pour ce clone. |
| `omnitest init URL --dest /mnt/essai` | Utilise directement le chemin indiqué, sans remplacer de fichiers. |
| `omnitest register /chemin/depot --name client` | Enregistre un checkout existant. |
| `omnitest set root /mnt/projets` | Change la racine des prochaines recherches et créations. |
| `omnitest set suffixes lab,work` | Remplace les suffixes et utilise `lab` pour les prochains `init`. |
| `omnitest set add_suffix essais` et `omnitest set remove_suffix work` | Modifient la liste sans renommer les projets existants. |
| `omnitest discover` | Actualise le registre et les références GitHub ou locales. Avance les branches classiques propres par avance rapide quand c’est possible. |
| `omnitest discover --offline` ou `omnitest projects` | Recherche les projets sur disque sans synchronisation réseau. |
| `omnitest list --json` | Affiche le registre sans explorer de nouveau le disque. |

Le suffixe initial est `work`, sans distinction de casse. Un dossier suffixé contenant un
seul dépôt et son checkout désignent normalement un même projet. Les dépôts sans suffixe
sont également reconnus. Une installation, un changement de suffixes ou un déplacement ne
supprime pas l’historique. Relancer `discover` après un changement sur disque.

`omnitest config exemple` affiche le chemin, les paramètres spécifiques, les numéros,
les périodes de validité, les erreurs de lecture et les exécutions déjà indexées.
Définir un paramètre avec `omnitest config exemple card_branch qualification`.
Utiliser `unset` comme valeur pour le retirer. Les paramètres de projet acceptés sont
`card_branch`, `version`, `test_dir`, `results_branch`, `environment`, `command`,
`timeout_seconds`, `stop_on_error`, `providers` et `key_file`. Les champs de la fiche ont
priorité sur les valeurs par défaut. Réserver ces réglages aux valeurs non secrètes.

## Rédiger une fiche

Placer une fiche à la racine du projet, à côté du checkout dans son dossier
`<alias><suffixe>`, ou à la racine d’une branche Git. Les noms `omnicard` et `testcard`
acceptent un numéro et les extensions `.md` ou `.json`. Par exemple,
`omnicard-2.json`, `testcard-10.md` et `.omnicard` sont reconnus.

Par défaut, Omnitest examine le checkout, sa branche actualisée et les branches
`omnicard`, `testcard`, `omnicards`, `testcards`, `omnitest` et `cards`. Pour une autre
branche, utiliser `omnitest set card_branch qa` ou le réglage par projet. Omnitest lit
les objets Git sans basculer le checkout vers la branche des fiches.
Une modification locale de la fiche a priorité sur une version publiée de même numéro.
Entre fiches Git de même numéro, la date du dernier commit qui les a modifiées départage
les versions. Un conflit non résolu est signalé.

Tous les champs sont facultatifs. Un objet JSON vide `{}` demande la détection automatique.
Le [modèle Markdown](../examples/testcard.md) utilise les libellés français et des cases à cocher.
Les lignes acceptent `=` ou `:` comme séparateur.

| Champ JSON | Rôle |
|---|---|
| `project` | Vérifie le nom enregistré, sans distinction de casse. |
| `number` | Entier. Par défaut, numéro du fichier, puis 1 en l’absence de numéro. |
| `version` | Branche, tag ou SHA Git. Par défaut, révision de la branche du projet. |
| `start`, `end` | Fenêtre de lancement inclusive en UTC. Utiliser `2027-03-15` ou `2027-03-15T10:00:00Z`. Une date de fin seule inclut toute la journée. |
| `environment` | `auto`, `system`, `python`, `pytest`, `unittest`, `nimble`, ou un objet de variables texte publiques. |
| `prepare` | Commande préparatoire supplémentaire, exécutée avant les tests. |
| `command` | Une commande, de préférence sous forme de tableau, par exemple `["python3","verify.py"]`. |
| `commands` | Plusieurs commandes indépendantes et ordonnées, par exemple `[["false"],["echo","suite"]]`. Choisir ce champ ou `command`. |
| `timeout_seconds` | Délai par unité, de 1 à 604800 secondes. Les commandes de fiche ont par défaut 600 secondes. |
| `stop_on_error` | Par défaut `false`. Avec `true`, arrête les unités restantes de cette fiche au premier échec. |
| `redo` | Redemande une exécution malgré l’index. Accepte aussi la case Markdown `- [x] À refaire`. |
| `test_dir` | Omis ou `false` pour une copie dans `Omnitest/projects/<projet>/<session>/`. `true` utilise le dossier enregistré. Un chemin choisit un autre dossier. |
| `results_branch` | Omis ou `false` pour Omnitest. `true` crée ou réutilise `omnitest-results` dans le dépôt testé. Un nom explicite désigne sa branche de résultats. |
| `providers` | Fournisseurs à utiliser, par exemple `["ollama","openai"]`. |
| `key_file` | Fichier Markdown, ancien fichier INI de type `.yek`, ou fichier texte avec une seule clé. |
| `api_key` | Une clé directe, associée à un seul fournisseur. Éviter de versionner ce champ. Préférer un fichier privé externe. |

Une version Git explicite exige un commit disponible. Une copie isolée utilise les fichiers
du commit. Pour les modifications non commitées, utiliser `test_dir: true`. Un dossier de test
existant reste en place si sa révision diffère de la version demandée. Omnitest signale
alors le conflit. Les chemins relatifs restent dans le projet. Un chemin absolu se définit
dans une fiche locale ou dans le paramétrage local du projet. Les copies sont conservées.

Omnitest sait installer les dépendances Nimble, lancer `nimble test`, compiler les fichiers
de tests Nim et créer un environnement Python `.venv` avec les fichiers `requirements.txt`
et `requirements-test.txt` présents. Le mode pytest automatique collecte les cas et les
exécute séparément. `unittest` utilise `discover`. Les commandes explicites sont lancées
directement, sans interprétation des redirections, variables ou opérateurs du shell.
Pour piloter les étapes d’un script opaque, les déclarer séparément dans `commands`.
Omnitest ne peut constater que le code de sortie renvoyé par chaque programme.

## Clés de fournisseurs et accès à GitHub

Par défaut, les fiches recherchent `.sec/keys.md`, `keys.md` puis `.sec/.yek` sous la racine.
L’ancien chemin `/home/work/.sec/.yek` reste disponible en dernier recours.
Un chemin explicite est prioritaire. Utiliser par exemple `omnitest set secrets_file "$HOME/.sec/keys.md"`
et réserver sa lecture au propriétaire avec `chmod 600`. La valeur `off` désactive la recherche globale.

```markdown
## atlas :

cle_mistral = valeur-fictive-partagee

ollama_key valeur-fictive-ollama

ATLASweb=
OPENAI_API_KEY: valeur-fictive-web
```

Ici, `atlasweb` utilise sa rubrique exacte. `atlasmobile` peut utiliser les clés de `atlas`.
Sans correspondance exacte, la rubrique dont le nom est la plus longue sous-chaîne du
nom du projet est prioritaire. Les noms et les libellés de fournisseurs ignorent la casse.
Les clés sont fournies sous les noms `MISTRAL_API_KEY`, `OPENAI_API_KEY`, etc. Des clés
supplémentaires du même fournisseur reçoivent les suffixes `_2`, `_3`. Un préfixe distinctif
comme `sk-ant-` peut identifier un fournisseur sans libellé. Un préfixe ambigu comme
`sk-` ne suffit pas.

Sans liste de fournisseurs, les clés reconnues de la rubrique prioritaire sont disponibles.
Si un fournisseur demandé manque, le terminal propose les alternatives, d’abord celles de
la rubrique exacte. Sans terminal, relancer avec `omnitest run exemple --provider mistral`.
Le fournisseur de remplacement conserve son propre nom de variable.

Git utilise les réglages existants, les identifiants Git et l’agent SSH. En HTTPS sur
GitHub, Omnitest peut également utiliser `GH_TOKEN`, `GITHUB_TOKEN` ou `gh`. Une erreur
d’authentification peut déclencher une saisie masquée dans le terminal. Après une erreur
de publication en arrière-plan, lancer `omnitest publish SESSION` depuis un terminal.
Ne placer aucun jeton dans l’URL, la commande de test ou les réglages publics.

## Exécuter, suivre et récupérer les résultats

```bash
omnitest run
omnitest run exemple --latest --wait
omnitest ps
omnitest view exemple --follow
omnitest view all
omnitest status --json
omnitest publish --pending
```

`run` traite les projets enregistrés. Pour chaque projet, les fiches valides sont exécutées
par numéro croissant. `--latest` retient le plus grand numéro encore éligible. Deux projets
peuvent avancer en parallèle. Une fiche future reste disponible pour la prochaine invocation.
L’index SQLite associe le nom enregistré et le numéro aux tests terminés, réussis ou échoués.
Une erreur de préparation conserve la possibilité de retenter la fiche.

Les commandes de test s’exécutent sous tmux privé. `ps` donne le nom de session.
`view SESSION` relit les sorties depuis le début. `-f` ou `--follow` poursuit la lecture
jusqu’à la fin, une touche ou Ctrl+C, sans arrêter la campagne. `view all` rassemble les sorties.
Les valeurs connues des clés sont masquées avant l’écriture des journaux des fiches.

Après un échec, les tests indépendants continuent par défaut. Une étape dont un prérequis a
échoué reste bloquée. `stop_on_error` s’applique à la fiche courante, les suivantes restent
planifiées. Les résultats incluent les échecs et les contrôles non exécutés.

Chaque exécution terminée produit `report.json`, `report.md` et `junit.xml` dans
`$OMNITEST_HOME/runs/<id>/reports/`. Par défaut, l’état se trouve dans
`~/.local/state/omnitest`. Si aucun test ne réussit, **`errorcard.json`** accompagne les
rapports et identifie le projet, le numéro, la révision, l’étape, la cause, le code de sortie
ou le signal lorsqu’ils sont disponibles. Les erreurs avant soumission, par exemple une fiche
illisible, sont signalées immédiatement et les autres fiches restent exécutables.

La branche choisie est créée si nécessaire. Omnitest conserve les rapports précédents
sous `runs/<id>/` et vérifie les fichiers publiés. Les projets sans GitHub utilisent des
destinations locales. Pour un projet sans dépôt Git, omettre `results_branch`. Avec
`--offline`, les opérations Git restent locales. Les outils de dépendances et les
tests eux-mêmes peuvent avoir besoin du réseau. `--no-publish` conserve les rapports
uniquement dans l’état local.

Avec `--wait`, le code 0 indique la réussite, 1 un échec de test et 2 un blocage, une
fiche invalide ou une publication en attente. Sans cette option, le retour confirme
la soumission. Une publication peut être reprise sans rejouer les tests.
